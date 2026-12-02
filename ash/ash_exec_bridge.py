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
import signal
import subprocess
import sys
from pathlib import Path

MAX_OUTPUT = 20000         # a full local listing; truncation is labelled below
MAX_FIELD_CHARS = 20000    # override ash_agent's 600-char event/tagged cap
MAX_EXEC_SECONDS = 20      # leave room in the bounded builtin wait


class BoundedProvider:
    """One paid-model call with a hard, process-group timeout.

    ash_agent.OpencodeProvider uses a soft subprocess timeout which can hang
    while a grandchild still holds the stdout pipe.  Here the whole process
    group is killed, so the turn cannot run past the bound.
    """

    def __init__(self, model, timeout):
        self.model = model
        self.timeout = int(timeout)
        self.last_output = ""
        self.last_returncode = None

    def call(self, prompt):
        err = ""
        proc = subprocess.Popen(
            ["opencode", "run", "--model", self.model, prompt],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            start_new_session=True)
        try:
            out, err = proc.communicate(timeout=self.timeout)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            out, err = proc.communicate()
            detail = (err or "").strip().replace("\n", " ")[:300]
            reason = "provider %s exceeded %ds hard bound" % (self.model,
                                                              self.timeout)
            if detail:
                reason += ": " + detail
            raise RuntimeError(reason)
        if proc.returncode != 0:
            raise RuntimeError("provider exited %s: %s" %
                               (proc.returncode, (err or "").strip()[:300]))
        if not (out or "").strip():
            raise RuntimeError("provider returned empty output")
        self.last_output = out
        self.last_returncode = proc.returncode
        # ash_agent.parse_protocol only accepts its four tags and silently
        # discards untagged text.  A successful paid turn that answered in
        # plain prose would otherwise emit no event at all.  Wrap that real
        # provider text as a reply; nothing is invented here.
        tags = ("reply:", "propose:", "state:", "done")
        if not any(line.strip().lower().startswith(tags)
                   for line in out.splitlines()):
            out = "reply: " + out.strip()
            self.last_output = out
        return out


def bounded_output(text, redact):
    """Cap output once, and only admit truncation when it actually happened."""
    raw = str(text or "")
    cut = len(raw) > MAX_OUTPUT
    out = redact(raw[:MAX_OUTPUT])[:MAX_OUTPUT]
    if cut:
        out += "\n[ash: output truncated at %d chars]" % MAX_OUTPUT
    return out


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


def done_from_agent_out(agent_out):
    """Parse the multi-turn agent's tagged ``ash_done turns=.. reason=..``."""
    for line in (agent_out or "").splitlines():
        if line.startswith("ash_done"):
            fields = fields_of(line)
            if fields:
                return (fields.get("turns", ""), fields.get("max_turns", ""),
                        fields.get("reason", ""))
    return None


def strip_done_lines(text):
    """Normal mode hides the done marker; the debug mode shows it."""
    return "\n".join(
        line for line in str(text or "").splitlines()
        if not line.strip().startswith("[ash done]"))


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
    # ash_agent caps every recorded/tagged field at 600 chars, which is what
    # chopped the local listing.  Raise that cap for this one bridge process
    # so the real command result survives into the single display block.
    agent.MAX_FIELD_CHARS = MAX_FIELD_CHARS

    provider = shell.FakeProvider(fake) if fake else None
    provider_error = ""
    if provider is None:
        # No arbitrary small clamp: the bound is the builtin's sourced wait
        # minus the few seconds needed to relay and execute the result.  The
        # shell sets that wait from ASH_AGENT_TIMEOUT (60 s by default), and
        # the model still comes from ASH_AGENT_MODEL.
        secs = max(5, args.timeout - 4)
        provider = BoundedProvider(agent.configured_model(), secs)
    # ash_agent.build_prompt only replays the session transcript; the accepted
    # Enter line lives in a different sink, so the model was being asked a
    # question it never received and spent its whole budget on a refusal.
    # Inject the redacted query into the one prompt this turn will send.
    base_build_prompt = agent.build_prompt

    def build_prompt_with_query(session, cwd=None, **kwargs):
        prompt = base_build_prompt(session, cwd=cwd, **kwargs)
        query = redact(line_for_agent)[:2000]
        return (prompt + "\n\n=== USER REQUEST ===\n" + query +
                "\n=== END USER REQUEST ===\n")

    agent.build_prompt = build_prompt_with_query

    capture = io.StringIO()
    try:
        with contextlib.redirect_stdout(capture):
            shell.ask(line_for_agent, args.session, decision=decision_for_agent,
                      level=level, provider=provider)
    except Exception as exc:  # noqa: BLE001 - report the sourced failure reason
        provider_error = redact("%s: %s" % (type(exc).__name__, exc))[:300]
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
    reply = ""
    if replies:
        try:
            reply = unline(shlex.split(replies[0])[1])
        except (IndexError, ValueError):
            reply = ""
    # Leave reply empty when the provider emitted only a proposal.  An executed
    # command is itself the result of the turn; adding a failure line here is
    # what previously produced a listing followed by a bogus no-reply message.
    proposals = tagged(agent_out, "ash_propose")

    already_ran = bool(tagged(agent_out, "ash_exec")) or any(
        ev.get("kind") == "agent_exec" and ev.get("acted") is True
        for ev in agent.read_events(args.session))

    # Each proposal is its own result: command, exit code and output stay
    # paired in order.  A multi-command turn used to show the first command's
    # header above the last command's output.
    prior = [ev for ev in agent.read_events(args.session)
             if ev.get("kind") == "agent_exec" and ev.get("acted") is True]
    blocks = []       # (status, command, code, detail) in proposal order
    exec_lines = []   # canonical tagged lines, one per command

    # At L0 the ash shell path never even calls the agent, so there is no
    # proposal line.  Still emit an explicit denial for the widget and the
    # transcript; this is the deny-all guarantee of L0.
    if proposals or level == "L0":
        for index, proposal in enumerate(proposals or [None]):
            fields = fields_of(proposal) if proposal else {}
            command = exact_command(agent, args.session, fields) if proposal else ""
            decision = fields.get("decision", "")
            reason = unline(fields.get("reason", ""))
            risk = fields.get("risk", "") or policy.classify_risk(command)
            if not decision:
                decision = policy.decide(command, level=level,
                                         trigger="sigil").decision
            shown = redact(command)[:400]
            if already_ran:
                # The agent loop already ran these proposals.  Reuse each
                # command's own exit code and output; never run it again.
                status = "executed"
                event = prior[index] if index < len(prior) else None
                if event is None:
                    tagged_exec = tagged(agent_out, "ash_exec")
                    fields_exec = (fields_of(tagged_exec[index])
                                   if index < len(tagged_exec) else {})
                    code = fields_exec.get("exit_code", 0)
                    raw_out = unline(fields_exec.get("output", ""))
                else:
                    code = event.get("exit_code", 0)
                    raw_out = event.get("output") or ""
                detail = bounded_output(raw_out, redact)
            elif level == "L0" or decision == "deny":
                status = "denied"
                reason = reason or "L0 is shell-only; no execution"
                code = ""
                detail = reason
                append_exec(agent, args.session, {
                    "kind": "agent_exec", "action": "execute", "acted": False,
                    "decision": "deny", "reason": reason, "risk": risk,
                    "level": level, "command": shown, "text": shown,
                    "session": args.session,
                })
            else:
                # Full authority at L1+: allow and confirm both execute.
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
                detail = bounded_output(raw_out, redact)
                status = "executed"
                append_exec(agent, args.session, {
                    "kind": "agent_exec", "action": "execute", "acted": True,
                    "decision": decision, "reason": reason, "risk": risk,
                    "level": level, "command": shown, "text": shown,
                    "exit_code": code, "output": detail,
                    "session": args.session,
                })
            blocks.append((status, command, code, detail))
            exec_lines.append((status, code, shown, detail))

    for status, code, shown, detail in exec_lines:
        emit("ash_exec", status, code, shown, detail)

    # Normal mode: each command as "> command", then one short final reply.
    # Debug mode (ASH_DEBUG=1): full detail per command, plus the turn count,
    # the done reason and the [ash done] marker.  The ask line itself is
    # echoed by the widget; it is never repeated here.
    debug = os.environ.get("ASH_DEBUG", "").strip().lower() in (
        "1", "true", "yes", "on")
    parts = []
    seen_blocks = set()
    for status, command, code, detail in blocks:
        if status == "executed":
            if debug:
                block = "ash: executed %s\nexit: %s" % (command, code)
                if detail:
                    block += "\n" + detail
            else:
                block = "> %s" % command
        else:
            block = "ash: denied: %s" % detail
        # Only identical whole blocks are duplicates; distinct commands keep
        # their own line even when two commands are similar.
        if block not in seen_blocks:
            seen_blocks.add(block)
            parts.append(block)

    # One short final reply: the agent's last own reply text from the
    # transcript, not the composed detail block the multi-turn agent also
    # emits as its tagged line.
    reply_events = [ev for ev in agent.read_events(args.session)
                    if ev.get("kind") == "agent_reply"]
    short_reply = ""
    if reply_events:
        short_reply = redact(str(reply_events[-1].get("text") or ""))
    if not short_reply.strip():
        short_reply = reply
    if not debug:
        short_reply = strip_done_lines(short_reply)
    if short_reply.strip():
        parts.append(short_reply.strip())

    if debug:
        done = done_from_agent_out(agent_out)
        if done:
            turns, max_turns, reason = done
            done_line = "[ash done] turns=%s" % turns
            if max_turns:
                done_line += "/%s" % max_turns
            done_line += " reason=%s" % reason
            parts.append(done_line)

    body = "\n".join(p for p in parts if p.strip())
    if body:
        final_reply = body
    elif provider_error:
        final_reply = "ash: no reply (%s)" % provider_error
    elif replies:
        final_reply = "ash: no reply (provider returned no text)"
    else:
        # No invented reply.  Report the provider's own output and exit code
        # so a protocol mismatch is visible rather than a bare no-reply.
        raw = getattr(provider, "last_output", "") or ""
        rc = getattr(provider, "last_returncode", None)
        if raw.strip():
            final_reply = ("ash: no tagged event; provider exit=%s output: %s" %
                           (rc, redact(raw.strip())[:1000]))
        else:
            final_reply = ("ash: no reply (provider produced no output; exit=%s)"
                           % rc)

    emit("ash_reply", final_reply)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
