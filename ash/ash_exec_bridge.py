#!/usr/bin/env python3
"""Execution bridge between the ash zsh fork and the ash agent path.

The C ``ash-ask`` builtin calls this script instead of calling
``ash_shell.py`` directly.  The bridge makes exactly one normal ash agent turn
and then, at L1+, executes the command the agent proposed.  L0 never executes.
Policy is not reimplemented here: the decision comes from the agent's tagged
``ash_propose`` line, which ``ash/src/ash_policy.py`` produced, and the exact
command comes from that agent's own 0600 pending side-car.

For an accepted Enter line the ZLE widget calls the local router first, records
its JSON decision in the sink, and passes that JSON here as ``--decision``.
``shell.ask(..., decision=...)`` then admits natural language via the router.
Without a router decision the bridge never calls the agent, so natural-language
lines cannot silently fall through to the old sigil-only path.  ``--force query``
is applied only on top of a real router decision; ``--force shell`` is handled
by the widget, which passes the line to zsh unchanged.

Tagged stdout (one line each):

  ash_exec 'status' 'exit' 'command' 'detail'
      status is ``executed`` or ``denied``; for a denial the detail is the
      reason and the other fields are empty.  Fields are shell-escaped and
      newlines are encoded as literal ``\\n`` so the C side can decode them
      with the same helper it already uses for ``ash_reply``.
  ash_reply '<text>'
      one composed line: the agent reply plus the execution summary.

Every visible string passes through the ash repo's redactor.  Execution events
are appended to the agent's own transcript with its locked writer, beside the
agent's other tagged events.  No policy rules are duplicated in this file.
"""
import argparse
import contextlib
import io
import json
import os
import shlex
import subprocess
import sys
from pathlib import Path

MAX_OUTPUT = 4000          # bound before redaction, as in ash_ni.py
MAX_EXEC_SECONDS = 20      # leave room in the 45-second builtin budget


def load_ash(root):
    """Import the ash repo modules from ASH_ROOT (the only policy source)."""
    src = Path(root).resolve() / "src"
    if not (src / "ash_shell.py").is_file():
        raise SystemExit("ash_shell.py not found under ASH_ROOT=%s" % root)
    sys.path.insert(0, str(src))
    import ash_agent       # noqa: E402
    import ash_policy      # noqa: E402
    import ash_shell       # noqa: E402
    from redact import clean_and_redact  # noqa: E402
    return ash_agent, ash_policy, ash_shell, clean_and_redact


def one_line(text):
    """Encode a string for one tagged line, matching ash_agent.format_ash_reply."""
    return (str(text if text is not None else "").replace("\\", "\\\\")
            .replace("\r\n", "\n").replace("\r", "\n").replace("\n", "\\n"))


def unline(text):
    """Inverse of one_line(); used only for values we are about to run/show."""
    out = []
    i = 0
    text = str(text or "")
    while i < len(text):
        if text[i] == "\\" and i + 1 < len(text):
            if text[i + 1] == "n":
                out.append("\n")
                i += 2
                continue
            if text[i + 1] == "\\":
                out.append("\\")
                i += 2
                continue
        out.append(text[i])
        i += 1
    return "".join(out)


def emit(name, *fields):
    """Print one tagged line.  All fields go through the same line encoder."""
    print(name + " " + " ".join(shlex.quote(one_line(f)) for f in fields),
          flush=True)


def tagged(output, prefix):
    return [line for line in (output or "").splitlines()
            if line.startswith(prefix + " ")]


def fields_of(line):
    """Parse ``ash_propose id=.. decision=.. command='..'`` with shlex."""
    fields = {}
    try:
        tokens = shlex.split(line)
    except ValueError:
        return fields
    for token in tokens[1:]:
        if "=" in token:
            key, value = token.split("=", 1)
            fields[key] = value
    return fields


def routed_decision(raw, force):
    """Apply a post-router force to the router's own JSON decision.

    The router always runs first and its JSON is passed here verbatim.  A '?'
    line forces query and a '!' line forces shell, but only after routing; the
    shell force is applied by the ZLE widget, so this helper only handles the
    query force.  The router fields are preserved and the override is labelled,
    so the sink and the agent can still see what the router actually said.
    """
    try:
        decision = json.loads(raw) if raw else {}
    except ValueError:
        decision = {}
    if not isinstance(decision, dict):
        decision = {}
    if force != "query":
        return raw, decision
    forced = dict(decision)
    forced["label"] = "query"
    try:
        forced["confidence"] = max(1.0, float(decision.get("confidence") or 0))
    except (TypeError, ValueError):
        forced["confidence"] = 1.0
    forced["via"] = "%s+force-query" % (decision.get("via") or "router")
    forced["router_label"] = decision.get("label", "")
    forced["forced"] = "query"
    return json.dumps(forced), forced


def exact_command(agent, session, fields):
    """Prefer the exact, unredacted command in the agent's 0600 side-car."""
    pid = fields.get("id", "")
    if pid:
        try:
            record = agent.load_pending(session).get(pid, {})
            raw = record.get("raw_command") or record.get("command")
            if raw:
                return raw
        except (OSError, ValueError, TypeError):
            pass
    return unline(fields.get("command", ""))


def append_exec(agent, session, event):
    """Append to the agent's own transcript, beside its other tagged events."""
    agent.append_event(session, event)


def main(argv=None):
    ap = argparse.ArgumentParser(description="ash fork agent/execution bridge")
    ap.add_argument("--line", required=True)
    ap.add_argument("--session", default=os.environ.get("ASH_SESSION", "ash-default"))
    ap.add_argument("--decision", default="",
                    help="router JSON for an accepted line; required to invoke the agent")
    ap.add_argument("--force", default="", choices=("", "query", "shell"),
                    help="post-router override: '?' -> query, '!' -> shell")
    ap.add_argument("--level", default=None)
    ap.add_argument("--timeout", type=int, default=45)
    args = ap.parse_args(argv)

    agent, policy, shell, redact = load_ash(
        os.environ.get("ASH_ROOT", str(Path.home() / "Desktop/code/ash")))
    level = policy.normalize_level(args.level or os.environ.get("ASH_LEVEL", "L1"))

    gate = os.environ.get("ASH_AGENT_ENABLED", "").lower()
    fake = os.environ.get("ASH_FAKE_REPLY") or None
    if gate not in ("1", "true", "yes") and not fake:
        print("ash agent path is disabled; set ASH_AGENT_ENABLED=1",
              file=sys.stderr)
        return 2

    # Router-first contract: the ZLE widget ran the router once and recorded
    # its decision in the sink before this process started.  Routed lines carry
    # that JSON decision, so should_invoke takes the 'nl' path instead of the
    # old sigil shortcut.  Strip a leading sigil from the agent's copy of the
    # text; the router saw the raw line including the sigil.
    routed = bool(args.decision)
    decision_for_agent = ""
    line_for_agent = args.line
    if routed:
        line_for_agent = args.line.lstrip()
        if line_for_agent[:1] in ("?", "!"):
            line_for_agent = line_for_agent[1:]
        decision_for_agent, forced = routed_decision(args.decision, args.force)
        if forced:
            print("ash: routed via router decision (force=%s)" %
                  (forced.get("forced") or args.force or "none"),
                  file=sys.stderr, flush=True)
    elif args.force == "query":
        # Never call the agent without a router result, even for an explicit
        # force.  The widget always supplies --decision before --force.
        print("ash: --force query requires a router --decision", file=sys.stderr)
        return 2

    # Exactly one agent turn, through the ash shell path.  Capture its tagged
    # stdout so we can both relay it and read the proposal it emitted.
    provider = shell.FakeProvider(fake) if fake else None
    capture = io.StringIO()
    with contextlib.redirect_stdout(capture):
        shell.ask(line_for_agent, args.session, decision=decision_for_agent,
                  level=level, provider=provider)
    agent_out = capture.getvalue()

    # Relay the agent's own tagged events except ash_reply and ash_exec: those
    # two are replaced below with one canonical reply and one canonical exec
    # summary.  Relaying the agent's `ash_exec id=...` line made the C builtin
    # parse that event instead of the bridge summary, so ASH_EXEC_STATUS ended
    # up as "id=..." for commands the agent had already run.
    for line in agent_out.splitlines():
        if not line.startswith(("ash_reply ", "ash_exec ")):
            print(line, flush=True)

    replies = tagged(agent_out, "ash_reply")
    reply = unline(shlex.split(replies[0])[1]) if replies else ""
    proposals = tagged(agent_out, "ash_propose")

    already_ran = bool(tagged(agent_out, "ash_exec")) or any(
        ev.get("kind") == "agent_exec" and ev.get("acted") is True
        for ev in agent.read_events(args.session))

    status, code, detail, command, decision, reason, risk = (
        "", "", "", "", "", "", "")
    # At L0 the ash shell path never even calls the agent, so there is no
    # proposal line.  Still emit an explicit denial for the widget and the
    # transcript; this is the deny-all guarantee of L0.
    if proposals or level == "L0":
        fields = fields_of(proposals[0]) if proposals else {}
        command = exact_command(agent, args.session, fields) if proposals else ""
        decision = fields.get("decision", "")
        reason = unline(fields.get("reason", ""))
        risk = fields.get("risk", "") or policy.classify_risk(command)
        if not decision:
            decision = policy.decide(command, level=level,
                                     trigger="sigil").decision
        shown = redact(command)[:400]
        if already_ran:
            # The ash agent loop already ran this proposal.  Reuse its real
            # exit code and output so the widget shows the result, not just a
            # note that execution happened.  Never run the command again.
            status = "executed"
            code = "0"
            detail = "agent path already executed this proposal"
            prior = [ev for ev in agent.read_events(args.session)
                     if ev.get("kind") == "agent_exec" and ev.get("acted") is True]
            if prior:
                code = prior[-1].get("exit_code", 0)
                output = redact(str(prior[-1].get("output") or ""))[:MAX_OUTPUT]
                if output:
                    detail = output
        elif level == "L0" or decision == "deny":
            status = "denied"
            reason = reason or "L0 is shell-only; no execution"
            detail = reason
            append_exec(agent, args.session, {
                "kind": "agent_exec", "action": "execute", "acted": False,
                "decision": "deny", "reason": reason, "risk": risk,
                "level": level, "command": shown, "text": shown,
                "session": args.session,
            })
        else:
            # Full authority at L1+: the ash policy's allow AND confirm both
            # lead to execution; only deny (and L0) block.
            secs = max(1, min(args.timeout, MAX_EXEC_SECONDS))
            try:
                result = subprocess.run(
                    command, shell=True, executable="/bin/sh",
                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, errors="replace", timeout=secs, check=False)
                raw_out = result.stdout or ""
                code = result.returncode
            except (OSError, subprocess.TimeoutExpired) as exc:
                raw_out = "ash: execution failed: %s" % exc
                code = 127
            detail = redact(raw_out[:MAX_OUTPUT])[:MAX_OUTPUT]
            status = "executed"
            append_exec(agent, args.session, {
                "kind": "agent_exec", "action": "execute", "acted": True,
                "decision": decision, "reason": reason, "risk": risk,
                "level": level, "command": shown, "text": shown,
                "exit_code": code, "output": detail,
                "session": args.session,
            })
        emit("ash_exec", status, code, shown, detail)

    if status == "executed":
        summary = "[ash executed] %s\nexit=%s" % (command, code)
        if detail:
            summary += "\n" + detail
    elif status == "denied":
        summary = "[ash denied] %s" % detail
    else:
        summary = ""
    final_reply = reply + ("\n" if reply and summary else "") + summary
    emit("ash_reply", final_reply)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
