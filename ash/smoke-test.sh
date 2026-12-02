#!/bin/sh
# ash fork smoke tests.  Executed, not just written.
#
#   ./ash/smoke-test.sh [path-to-fork-zsh]
#
# Uses a temporary ASH_TRANSCRIPT_DIR and a temporary session per test, so it
# never touches a real ash transcript.  Set ASH_SMOKE_FAKE_REPLY to run the
# agent assertions offline; by default a real provider call is made using
# ASH_AGENT_MODEL (paid Go is honoured when configured).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ZSH=${1:-$ROOT/Src/zsh}
ASH_ZSH_FILE="$ROOT/ash/ash.zsh"
ASH_REPO=${ASH_REPO:-$HOME/Desktop/code/ash}

if [ ! -x "$ZSH" ]; then
  printf 'smoke: fork zsh not executable: %s\n' "$ZSH" >&2
  exit 1
fi
if [ ! -f "$ASH_REPO/src/ash_sink.py" ]; then
  printf 'smoke: ash sink not found under ASH_REPO=%s\n' "$ASH_REPO" >&2
  exit 1
fi

TMP=$(mktemp -d /tmp/opencode/ash-zsh-smoke.XXXXXX)
trap 'rm -rf "$TMP"' EXIT INT TERM
export ASH_ROOT="$ASH_REPO"
export ASH_ZSH_ROOT="$ROOT"
export ASH_TRANSCRIPT_DIR="$TMP/sink"
export ASH_SESSIONS_DIR="$TMP/sessions"
mkdir -p "$ASH_TRANSCRIPT_DIR" "$ASH_SESSIONS_DIR"

pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. Native command_start / command_end pair, session and redaction.
# ---------------------------------------------------------------------------
export ASH_SESSION=ash-smoke-native
unset ASH_AGENT_ENABLED
"$ZSH" -fc 'print smoke-ok password=swordfish' >"$TMP/native.out" 2>"$TMP/native.err"
grep -q 'smoke-ok' "$TMP/native.out" || fail 'native command output'
python3 - "$ASH_TRANSCRIPT_DIR/$ASH_SESSION.jsonl" <<'PY' || fail 'native event pair / redaction'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
starts = [r for r in rows if r.get("kind") == "command_start"]
ends = [r for r in rows if r.get("kind") == "command_end"]
assert starts and ends, (starts, ends)
assert all(r.get("session") == "ash-smoke-native" for r in starts + ends)
assert all("password=[REDACTED]" in r.get("text", "") for r in starts + ends)
assert all("swordfish" not in json.dumps(r) for r in rows)
assert isinstance(ends[0].get("exit_code"), int)
assert isinstance(ends[0].get("duration_ms"), int)
print("  native events:", len(starts), "start /", len(ends), "end;",
      "text:", starts[0]["text"])
PY
pass 'native command_start/command_end with session and redaction'

# ---------------------------------------------------------------------------
# 2. ash-ask widget: real reply, via non-interactive widget invocation.
# ---------------------------------------------------------------------------
if [ -n "${ASH_SMOKE_FAKE_REPLY:-}" ]; then
  EXPECT=$ASH_SMOKE_FAKE_REPLY
  ASH_FAKE_REPLY="reply: $ASH_SMOKE_FAKE_REPLY"
  export ASH_FAKE_REPLY
else
  EXPECT=ASH-WIDGET-OK
fi
export ASH_AGENT_ENABLED=1
export ASH_ASK_TIMEOUT=${ASH_ASK_TIMEOUT:-90}
: "${ASH_AGENT_MODEL:=opencode-go/hy4-flash#high}"
export ASH_AGENT_MODEL
export ASH_SESSION=ash-smoke-widget

"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-ask-widget 'Reply with exactly: reply: $EXPECT and nothing else'" \
  >"$TMP/widget.out" 2>"$TMP/widget.err" || {
    cat "$TMP/widget.err" >&2
    fail 'ash-ask widget exited non-zero'
  }
grep -q "$EXPECT" "$TMP/widget.out" || {
  cat "$TMP/widget.out" "$TMP/widget.err" >&2
  fail 'ash-ask widget reply'
}
python3 - "$ASH_TRANSCRIPT_DIR/$ASH_SESSION.jsonl" \
  "$ASH_SESSIONS_DIR/$ASH_SESSION/transcript.jsonl" "$EXPECT" <<'PY' || fail 'agent turn events'
import json, os, sys
def load(path):
    if not os.path.exists(path):
        return []
    return [json.loads(l) for l in open(path, encoding="utf-8") if l.strip()]
sink, transcript = load(sys.argv[1]), load(sys.argv[2])
kinds = {r.get("kind") for r in sink + transcript}
assert "agent_query" in kinds, kinds
assert "agent_reply" in kinds, kinds
assert any(sys.argv[3] in r.get("text", "") for r in transcript), transcript
print("  widget reply:", [r["text"] for r in transcript
                          if r.get("kind") == "agent_reply"][-1])
PY
pass 'ash-ask ZLE widget returned a real reply'

# ---------------------------------------------------------------------------
# 3. Gate off: no agent call at all.
# ---------------------------------------------------------------------------
export ASH_SESSION=ash-smoke-gated
export ASH_AGENT_ENABLED=0
set +e
"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-ask-widget '? Reply with exactly: reply: GATE-SHOULD-NOT-RUN'" \
  >"$TMP/gated.out" 2>"$TMP/gated.err"
rc=$?
set -e
[ "$rc" -eq 2 ] || {
  printf '  gate-off exit=%s out=%s err=%s\n' "$rc" \
    "$(cat "$TMP/gated.out")" "$(cat "$TMP/gated.err")" >&2
  fail 'gate-off exit status'
}
python3 - "$ASH_TRANSCRIPT_DIR/$ASH_SESSION.jsonl" \
  "$ASH_SESSIONS_DIR/$ASH_SESSION/transcript.jsonl" <<'PY' || fail 'gate-off left an agent event'
import json, os, sys
def load(path):
    if not os.path.exists(path):
        return []
    return [json.loads(l) for l in open(path, encoding="utf-8") if l.strip()]
rows = load(sys.argv[1]) + load(sys.argv[2])
kinds = {r.get("kind") for r in rows}
assert "agent_query" not in kinds, kinds
assert "agent_reply" not in kinds, kinds
assert not any(r.get("kind", "").startswith("agent_") for r in rows), rows
print("  gate-off events:", sorted(kinds))
PY
pass 'ASH_AGENT_ENABLED=0 made no agent call'

# ---------------------------------------------------------------------------
# 4. L1 execution: the agent's benign proposal is actually executed.
# ---------------------------------------------------------------------------
export ASH_AGENT_ENABLED=1
export ASH_LEVEL=L1
EXEC_MARKER="$TMP/executed.txt"
rm -f "$EXEC_MARKER"
ASH_FAKE_REPLY=$(printf 'reply: exec-ok\npropose: printf EXECUTED-BENIGN > %s' "$EXEC_MARKER")
export ASH_FAKE_REPLY
export ASH_SESSION=ash-smoke-exec

"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-ask-widget '? create a benign scratch file'" \
  >"$TMP/exec.out" 2>"$TMP/exec.err" || {
    cat "$TMP/exec.err" >&2
    fail 'L1 execution widget exited non-zero'
  }
[ -f "$EXEC_MARKER" ] || {
  cat "$TMP/exec.out" "$TMP/exec.err" >&2
  fail 'L1 proposal was not executed'
}
grep -q 'EXECUTED-BENIGN' "$EXEC_MARKER" || fail 'L1 executed command output'
grep -Eq 'ash(:| )executed' "$TMP/exec.out" || {
  cat "$TMP/exec.out" >&2
  fail 'L1 widget did not display the executed command'
}
python3 - "$ASH_SESSIONS_DIR/$ASH_SESSION/transcript.jsonl" <<'PY' || fail 'L1 acted=true execution event'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
acts = [r for r in rows if r.get("kind") == "agent_exec"]
assert acts and any(r.get("acted") is True for r in acts), acts
assert any(r.get("decision") in ("allow", "confirm") for r in acts), acts
assert all("swordfish" not in json.dumps(r) for r in acts)
print("  L1 execution events:", [(r.get("decision"), r.get("acted"),
                                  r.get("exit_code")) for r in acts])
PY
pass 'L1 ash-ask executed the agent proposal'

# ---------------------------------------------------------------------------
# 5. L0 deny: no execution at all, even with the same benign proposal.
# ---------------------------------------------------------------------------
export ASH_LEVEL=L0
DENY_MARKER="$TMP/never-executed.txt"
rm -f "$DENY_MARKER"
ASH_FAKE_REPLY=$(printf 'reply: l0-ok\npropose: printf SHOULD-NOT-RUN > %s' "$DENY_MARKER")
export ASH_FAKE_REPLY
export ASH_SESSION=ash-smoke-l0

"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-ask-widget '? create a scratch file at L0'" \
  >"$TMP/l0.out" 2>"$TMP/l0.err" || {
    cat "$TMP/l0.err" >&2
    fail 'L0 widget exited non-zero'
  }
[ ! -e "$DENY_MARKER" ] || fail 'L0 executed a proposal'
grep -q 'ash: denied' "$TMP/l0.out" || {
  cat "$TMP/l0.out" >&2
  fail 'L0 widget did not display the denial'
}
python3 - "$ASH_SESSIONS_DIR/$ASH_SESSION/transcript.jsonl" <<'PY' || fail 'L0 execution event'
import json, os, sys
path = sys.argv[1]
rows = ([json.loads(l) for l in open(path, encoding="utf-8") if l.strip()]
        if os.path.exists(path) else [])
assert not any(r.get("kind") == "agent_exec" and r.get("acted") is True
               for r in rows), rows
assert not any(r.get("kind") == "agent_query" for r in rows), rows
print("  L0 events:", sorted({r.get("kind", "") for r in rows}))
PY
pass 'ASH_LEVEL=L0 denied execution'

# ---------------------------------------------------------------------------
# 6-11. Accepted-Enter route, offline fake replies.  The router runs first for
# every line; its decision is recorded in the sink before any agent call.  The
# non-interactive fixture stubs `zle`, so `.accept-line` in the zlog means the
# line went to normal zsh, while `-M` means the routed reply was displayed.
# ---------------------------------------------------------------------------
FIXTURE="$ROOT/ash/enter-route-fixture.zsh"
[ -f "$FIXTURE" ] || fail 'enter-route fixture missing'

run_enter() {
  # $1 session, $2 accepted line, $3 fake reply, $4 level
  export ASH_SESSION="$1"
  export ASH_FAKE_REPLY="$3"
  export ASH_LEVEL="$4"
  export ASH_AGENT_ENABLED=1
  export ASH_SMOKE_ZLE="$TMP/$1.zle"
  export ASH_SMOKE_REPORT="$TMP/$1.report"
  "$ZSH" -f "$FIXTURE" "$2" >"$TMP/$1.out" 2>"$TMP/$1.err" || {
    cat "$TMP/$1.out" "$TMP/$1.err" >&2
    fail "enter-route invocation: $1"
  }
}

python3 - "$TMP" <<'PY' || fail 'enter-route helpers'
import pathlib, sys
p = pathlib.Path(sys.argv[1]) / "enter-route-assert.py"
p.write_text(r'''
import json, sys
sink, report, zlog, label, outfile = sys.argv[1:6]
rows = [json.loads(l) for l in open(sink, encoding="utf-8") if l.strip()]
rep = dict(l.split("=", 1) for l in open(report, encoding="utf-8") if "=" in l)
calls = [l.rstrip("\n") for l in open(zlog, encoding="utf-8")]
shown = open(outfile, encoding="utf-8").read().strip()
route = [r for r in rows if r.get("kind") == "router_decision"]
query = [r for r in rows if r.get("kind") == "agent_query"]
starts = [r for r in rows if r.get("kind") == "command_start"]

def check(cond, why):
    assert cond, "%s: %s" % (label, why)

check(len(route) == 1, "expected exactly one router_decision, got %d" % len(route))
kinds = [r.get("kind") for r in rows]
check(kinds.index("router_decision") < kinds.index("agent_query")
      if "agent_query" in kinds else True,
      "router_decision must precede agent_query")
check(all(r.get("router", {}).get("label") in ("query", "command") for r in route),
      "router decision missing label: %s" % route)
if label.startswith(("query", "forced", "exec", "l0")):
    check(route[0]["router"]["label"] == "query",
          "expected router query, got %s" % route[0]["router"])
    check(float(route[0]["router"]["confidence"]) >= 0.5, "low confidence")
    check(not any(c == ".accept-line" for c in calls),
          "routed line was accepted by the shell: %s" % calls)
    check(any("-I" in c for c in calls) or not any(c.startswith("-M ") for c in calls),
          "transient zle -M used instead of a persistent output block: %s" % calls)
    check(shown, "routed reply was not printed above the prompt")
    check(not any("what's in this dir" in r.get("text", "") for r in starts),
          "raw English reached command_start")
else:
    check(not query, "passthrough line invoked the agent")
    check(any(c == ".accept-line" for c in calls),
          "passthrough did not call zle .accept-line: %s" % calls)
print("  %-14s router=%s/%s query=%d accept=%d printed=%s" % (
      label, route[0]["router"]["label"], route[0]["router"]["confidence"],
      len(query), sum(c == ".accept-line" for c in calls), bool(shown)))
''', encoding="utf-8")
PY

enter_assert() {
  # $1 session, $2 label prefix
  python3 "$TMP/enter-route-assert.py" \
    "$ASH_TRANSCRIPT_DIR/$1.jsonl" "$TMP/$1.report" "$TMP/$1.zle" "$2" \
    "$TMP/$1.out" || fail "enter-route assertions: $1"
}

APOS_MARKER="$TMP/apos-executed.txt"
run_enter ash-smoke-enter-apostrophe "what's in this dir" \
  'reply: APOSTROPHE-ROUTED' L3
grep -q '^BUFFER=$' "$TMP/ash-smoke-enter-apostrophe.report" || \
  fail 'accepted ask was not consumed after its line was echoed'
grep -q '^REPLY=APOSTROPHE-ROUTED$' "$TMP/ash-smoke-enter-apostrophe.report" || \
  fail 'apostrophe reply missing'
python3 - "$ASH_TRANSCRIPT_DIR/ash-smoke-enter-apostrophe.jsonl" <<'PY' || fail 'apostrophe sink text'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
r = [x for x in rows if x.get("kind") == "router_decision"][0]
assert r["text"] == "what's in this dir", r
assert r["router"]["label"] == "query", r
q = [x for x in rows if x.get("kind") == "agent_query"]
assert q and q[0].get("trigger") == "nl", q
print("  apostrophe sink text:", repr(r["text"]), "trigger:", q[0]["trigger"])
PY
enter_assert ash-smoke-enter-apostrophe query-apostrophe
pass 'Enter route: apostrophe natural language'

# The reply field is shell-quoted by Python shlex.quote; the C decoder used to
# stop at the first quote and lose everything after an apostrophe.
run_enter ash-smoke-enter-reply-quotes "what's in this dir" \
  "reply: I can't show it, don't worry" L3
python3 - "$TMP/ash-smoke-enter-reply-quotes.report" <<'PY' || fail 'apostrophe in agent reply'
import sys
rep = dict((k, v.rstrip("\n")) for k, v in
           (l.split("=", 1) for l in open(sys.argv[1], encoding="utf-8")
            if "=" in l))
assert rep["REPLY"] == "I can't show it, don't worry", rep
print("  decoded reply:", repr(rep["REPLY"]))
PY
pass 'Enter route: apostrophes in reply decoded intact'

run_enter ash-smoke-enter-forced "?what's in this dir" \
  'reply: FORCE-QUERY-OK' L3
grep -q '^REPLY=FORCE-QUERY-OK$' "$TMP/ash-smoke-enter-forced.report" || \
  fail '? force query reply missing'
python3 - "$ASH_TRANSCRIPT_DIR/ash-smoke-enter-forced.jsonl" <<'PY' || fail '? force routing evidence'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
r = [x for x in rows if x.get("kind") == "router_decision"][0]
assert r["text"] == "?what's in this dir", r
assert r["router"]["label"] == "query", r
assert [x for x in rows if x.get("kind") == "agent_query"], rows
print("  ? force sink text:", repr(r["text"]), "router:", r["router"]["label"])
PY
enter_assert ash-smoke-enter-forced forced-query
pass 'Enter route: ? forces query after routing'

rm -f "$APOS_MARKER"
run_enter ash-smoke-enter-exec "what's in this dir" \
  "$(printf 'reply: exec-via-enter\npropose: printf ENTER-EXEC > %s' "$APOS_MARKER")" L3
[ -f "$APOS_MARKER" ] || fail 'Enter route did not execute the proposal'
[ "$(cat "$APOS_MARKER")" = 'ENTER-EXEC' ] || fail 'Enter route command ran twice or wrong'
grep -q '^STATUS=executed$' "$TMP/ash-smoke-enter-exec.report" || fail 'Enter route status'
grep -q '^COMMAND=printf ENTER-EXEC' "$TMP/ash-smoke-enter-exec.report" || \
  fail 'Enter route executed command not displayed'
python3 - "$ASH_SESSIONS_DIR/ash-smoke-enter-exec/transcript.jsonl" <<'PY' || fail 'Enter route exec event'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
acts = [r for r in rows if r.get("kind") == "agent_exec" and r.get("acted") is True]
assert acts and acts[0].get("exit_code") == 0, acts
assert any("ENTER-EXEC" in (r.get("text", "") + r.get("command", ""))
           for r in acts), acts
print("  Enter exec:", [(r.get("decision"), r.get("exit_code")) for r in acts])
PY
enter_assert ash-smoke-enter-exec exec-command
pass 'Enter route: executed command shown, raw English not run'

for spec in 'hi' 'ls' 'git status'; do
  sess="ash-smoke-enter-cmd-$(printf '%s' "$spec" | tr -cd 'a-zA-Z')"
  run_enter "$sess" "$spec" 'reply: SHOULD-NOT-RUN' L3
  grep -q '^\.accept-line$' "$TMP/$sess.zle" || fail "command passthrough: $spec"
  enter_assert "$sess" "command-$spec"
done
pass 'Enter route: hi / ls / git status pass through to zsh'

run_enter ash-smoke-enter-bang '!ls' 'reply: SHOULD-NOT-RUN' L3
grep -q '^\.accept-line$' "$TMP/ash-smoke-enter-bang.zle" || fail '! passthrough'
grep -q '^BUFFER=ls$' "$TMP/ash-smoke-enter-bang.report" || fail '! sigil not stripped'
enter_assert ash-smoke-enter-bang command-bang
pass 'Enter route: ! forces shell after routing'

DENY_MARKER="$TMP/enter-l0-never.txt"
rm -f "$DENY_MARKER"
run_enter ash-smoke-enter-l0 "what's in this dir" \
  "$(printf 'reply: l0-enter\npropose: printf SHOULD-NOT-RUN > %s' "$DENY_MARKER")" L0
[ ! -e "$DENY_MARKER" ] || fail 'L0 Enter route executed a proposal'
grep -q '^STATUS=denied$' "$TMP/ash-smoke-enter-l0.report" || fail 'L0 Enter route status'
grep -q '^REASON=L0 is shell-only; no execution$' "$TMP/ash-smoke-enter-l0.report" || \
  fail 'L0 Enter route reason'
enter_assert ash-smoke-enter-l0 l0-denied
pass 'Enter route: L0 denies execution'

# Routing is the default even with the agent gate off: the decision is still
# recorded, no agent call is made, and the raw English is not executed.
export ASH_SESSION=ash-smoke-enter-gated
export ASH_LEVEL=L3
export ASH_AGENT_ENABLED=0
export ASH_FAKE_REPLY='reply: GATE-SHOULD-NOT-RUN'
export ASH_SMOKE_ZLE="$TMP/ash-smoke-enter-gated.zle"
export ASH_SMOKE_REPORT="$TMP/ash-smoke-enter-gated.report"
"$ZSH" -f "$FIXTURE" "what's in this dir" \
  >"$TMP/ash-smoke-enter-gated.out" 2>"$TMP/ash-smoke-enter-gated.err" || \
  fail 'gate-off Enter route invocation'
grep -q 'agent path is disabled' "$TMP/ash-smoke-enter-gated.out" || \
  fail 'gate-off Enter route did not deny'
python3 - "$ASH_TRANSCRIPT_DIR/ash-smoke-enter-gated.jsonl" \
  "$TMP/ash-smoke-enter-gated.zle" <<'PY' || fail 'gate-off Enter route routing evidence'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
calls = [l.rstrip("\n") for l in open(sys.argv[2], encoding="utf-8")]
route = [r for r in rows if r.get("kind") == "router_decision"]
assert len(route) == 1 and route[0]["router"]["label"] == "query", route
assert not any(r.get("kind") == "agent_query" for r in rows), rows
assert not any(r.get("kind", "").startswith("agent_") for r in rows), rows
assert not any(c == ".accept-line" for c in calls), calls
print("  gate-off router:", route[0]["router"], "agent events: 0")
PY
pass 'Enter route: gate off still routes and records, no agent call'

# ---------------------------------------------------------------------------
# 14. Spinner cleanup: one fixed-width busy line, cleared before the result.
# ---------------------------------------------------------------------------
busy_out=$("$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-busy-frame '⠋' 4" \
  2>/dev/null) || fail 'ash-busy-frame exited non-zero'
printf '%s' "$busy_out" | python3 -c '
import sys
d = sys.stdin.buffer.read()
assert d.startswith(b"\r\x1b[K \xe2\xa0\x8b ash: working on it... 4s"), d
assert b"\n" not in d, d
assert b"query" not in d and b"what" not in d, d
print("  busy frame bytes:", d)
' || fail 'busy frame is not one cleared fixed-width line'
if grep -q 'working on it... \[' "$ASH_ZSH_FILE"; then
  fail 'spinner still carries the bracketed query text'
fi
grep -qF "printf '\\r\\033[K' >/dev/tty" "$ASH_ZSH_FILE" || \
  fail 'ash-busy-off does not erase the busy line before the result'
"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-busy-off" >/dev/null 2>&1 || \
  fail 'ash-busy-off failed outside ZLE'
pass 'spinner: one cleared fixed-width busy line, no bracketed query'

export ASH_AGENT_ENABLED=1
printf 'ALL_SMOKE_TESTS_PASSED sink=%s\n' "$ASH_TRANSCRIPT_DIR"
