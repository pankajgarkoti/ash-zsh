#!/usr/bin/env python3
"""One-process Enter route: router query, sink decision, parsed fields.

The ZLE widget used to spawn four Python processes per accepted line: a fresh
``ash_router.py --text`` (which loaded the model every time), ``ash_sink.py``
to record the decision, and two ``python3 -c`` calls to read the JSON and
compare its confidence.  This helper does all four jobs in one process:

  * ask the existing router daemon over its Unix socket, starting it lazily
    via ``ash_router_client`` if it is not already listening;
  * append the redacted ``router_decision`` event through ``ash_sink``;
  * parse the JSON and print plain ``KEY<TAB>value`` lines that zsh can read
    with ``${(@f)...}``, with no further interpreter.

The router-first contract is unchanged: every accepted line is routed at every
level, the decision is recorded before any agent call, and ``?`` / ``!`` are
applied afterwards by the widget.  Only the process count changes.
"""
import argparse
import json
import os
import sys
from pathlib import Path

FORK_ROOT = Path(__file__).resolve().parent.parent
ASH_ROOT = Path(os.environ.get(
    "ASH_ROOT", str(Path.home() / "Desktop/code/ash"))).resolve()
SRC = ASH_ROOT / "src"
if not (SRC / "ash_router_client.py").is_file():
    raise SystemExit("ash_router_client.py not found under ASH_ROOT=%s" % ASH_ROOT)
sys.path.insert(0, str(SRC))

import ash_router_client  # noqa: E402
import ash_sink            # noqa: E402


def route(text, timeout=30.0):
    """Return the daemon's JSON reply dict, starting the daemon if needed."""
    ash_router_client.ensure_daemon()
    sock = ash_router_client.connect()
    try:
        sock.settimeout(timeout)  # a cold daemon may still be loading models
        sock.sendall((json.dumps({"text": text}) + "\n").encode())
        reply = sock.makefile("r").readline()
    except (OSError, TimeoutError) as exc:
        return {"ok": False, "error": str(exc)[:200]}
    finally:
        sock.close()
    try:
        return json.loads(reply.strip())
    except ValueError as exc:
        return {"ok": False, "error": "bad router JSON: %s" % exc}


def emit(key, value):
    print("%s\t%s" % (key, value))


def main(argv=None):
    ap = argparse.ArgumentParser(description="single-process ash Enter route")
    ap.add_argument("--text", required=True)
    ap.add_argument("--session", default=os.environ.get("ASH_SESSION", "ash-default"))
    ap.add_argument("--threshold", type=float, default=0.5)
    args = ap.parse_args(argv)

    result = route(args.text)
    if not result.get("ok"):
        print("ash-enter-helper: router unavailable: %s" %
              result.get("error", "unknown"), file=sys.stderr)
        return 3

    decision = result.get("decision")
    if not decision:
        payload = {k: v for k, v in result.items() if k != "ok"}
        decision = json.dumps(payload, separators=(",", ":"), sort_keys=True)

    # Same sink event the old `ash_sink.py --kind router_decision --decision`
    # call wrote: build_event redacts text and router fields, append locks.
    event = ash_sink.build_event("router_decision", args.session,
                                 text=args.text, decision=decision)
    ash_sink.append(args.session, event)

    label = str(result.get("label", ""))
    try:
        conf = float(result.get("confidence") or 0)
    except (TypeError, ValueError):
        conf = 0.0
    agent = 1 if label == "query" and conf >= args.threshold else 0

    emit("DECISION", decision)
    emit("LABEL", label)
    emit("CONF", conf)
    emit("AGENT", agent)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
