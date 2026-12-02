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
# The suite uses fixed session names for deterministic assertions; that is the
# ASH_SESSION_SHARED=1 opt-in.  Case 19 unsets it to prove two shells with the
# same exported ASH_SESSION get distinct per-pid ids.
export ASH_SESSION_SHARED=1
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
# Full-detail display for this case; normal mode hides exit codes by design.
export ASH_DEBUG=1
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
grep -Eq 'ash: executed|\[ash executed\]' "$TMP/exec.out" || {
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
unset ASH_DEBUG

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
# 14. Spinner and styling: one fixed-width busy line, native zsh-like labels.
# ---------------------------------------------------------------------------
busy_out=$("$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-busy-frame '|' 4" \
  2>/dev/null) || fail 'ash-busy-frame exited non-zero'
printf '%s' "$busy_out" | python3 -c '
import sys
d = sys.stdin.buffer.read()
assert d.startswith(b"\r\x1b[K| ash: working on it... 4s"), d
assert b"\n" not in d, d
assert b"query" not in d and b"what" not in d, d
assert all(c < 128 for c in d), d
print("  busy frame bytes:", d)
' || fail 'busy frame is not one cleared fixed-width ASCII line'
if grep -q 'working on it... \[' "$ASH_ZSH_FILE"; then
  fail 'spinner still carries the bracketed query text'
fi
if grep -q '⠋\|⠙\|⠹\|⠸\|⠼\|⠴\|⠦\|⠧\|⠇\|⠏' "$ASH_ZSH_FILE"; then
  fail 'spinner still uses braille glyphs that can render as boxes'
fi
grep -qF "printf '\\r\\033[K' >/dev/tty" "$ASH_ZSH_FILE" || \
  fail 'ash-busy-off does not erase the busy line before the result'
"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-busy-off" >/dev/null 2>&1 || \
  fail 'ash-busy-off failed outside ZLE'

# Restrained styling: labels dim only when colors are allowed; NO_COLOR wins.
styled_out=$(NO_COLOR= "$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-show-output 'ash: executed ls -la
exit: 0
listing line'" 2>/dev/null) || fail 'styled ash-show-output exited non-zero'
printf '%s' "$styled_out" | python3 -c '
import sys
d = sys.stdin.buffer.read()
assert b"\x1b[2mash: executed ls -la\x1b[22m" in d, d
assert b"\x1b[2mexit: 0\x1b[22m" in d, d
assert b"\x1b[2mlisting line" not in d, d
print("  styled labels:", d)
' || fail 'label lines are not dimmed while output stays verbatim'
plain_out=$(NO_COLOR=1 "$ZSH" -fc "source '$ASH_ZSH_FILE'; ash-show-output 'ash: executed ls -la
exit: 0'" 2>/dev/null) || fail 'NO_COLOR ash-show-output exited non-zero'
printf '%s' "$plain_out" | python3 -c '
import sys
d = sys.stdin.buffer.read()
assert b"\x1b" not in d, d
assert b"ash: executed ls -la" in d and b"exit: 0" in d, d
print("  NO_COLOR labels:", d)
' || fail 'NO_COLOR did not force plain text'
pass 'spinner: native ASCII busy line; labels dim only without NO_COLOR'

# ---------------------------------------------------------------------------
# 15. Normal display: "> command" lines and one short reply, nothing else.
# ---------------------------------------------------------------------------
export ASH_LEVEL=L3
export ASH_AGENT_ENABLED=1
unset ASH_DEBUG
run_enter ash-smoke-enter-normal "clean this up" \
  "$(printf 'reply: all tidy now\npropose: echo NORMOUT')" L3
python3 - "$TMP/ash-smoke-enter-normal.out" <<'PY' || fail 'normal-mode display'
import re, sys
ansi = re.compile(r"\x1b\[[0-9;]*m")
lines = [ansi.sub("", l.rstrip("\n")) for l in open(sys.argv[1], encoding="utf-8")]
assert "> echo NORMOUT" in lines, lines
assert "all tidy now" in lines, lines
assert lines.index("> echo NORMOUT") < lines.index("all tidy now"), lines
assert not any(l.startswith("ash: executed") for l in lines), lines
assert not any(l.startswith("exit:") for l in lines), lines
assert "NORMOUT" not in [l.strip() for l in lines if l != "> echo NORMOUT"], lines
assert not any("[ash done]" in l for l in lines), lines
print("  normal lines:", lines)
PY
enter_assert ash-smoke-enter-normal exec-normal-mode
pass 'normal mode: "> command" then one short reply, no detail'

# ---------------------------------------------------------------------------
# 16. Debug display: per-command output, exit codes, reply, no "> " lines.
# ---------------------------------------------------------------------------
export ASH_DEBUG=1
run_enter ash-smoke-enter-debug "clean this up too" \
  "$(printf 'reply: debug tidy\npropose: echo NORMOUT')" L3
python3 - "$TMP/ash-smoke-enter-debug.out" <<'PY' || fail 'debug-mode display'
import re, sys
ansi = re.compile(r"\x1b\[[0-9;]*m")
lines = [ansi.sub("", l.rstrip("\n")) for l in open(sys.argv[1], encoding="utf-8")]
assert any(l.startswith("ash: executed echo NORMOUT") for l in lines), lines
assert "exit: 0" in lines, lines
assert "NORMOUT" in [l.strip() for l in lines], lines
assert "debug tidy" in lines, lines
assert not any(l.startswith("> ") for l in lines), lines
print("  debug lines:", lines)
PY
enter_assert ash-smoke-enter-debug exec-debug-mode
unset ASH_DEBUG
pass 'debug mode: full per-command detail and reply'

# ---------------------------------------------------------------------------
# 17. ash_debug toggle and done parsing.
# ---------------------------------------------------------------------------
"$ZSH" -fc "source '$ASH_ZSH_FILE'; ash_debug on >/dev/null; \
[[ \$ASH_DEBUG == 1 ]] || exit 1; ash_debug off >/dev/null; \
[[ \$ASH_DEBUG == 0 ]] || exit 1" 2>/dev/null || fail 'ash_debug on/off toggle'
python3 - "$ROOT/ash/ash_exec_bridge.py" <<'PY' || fail 'done parsing / stripping'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("bridge", sys.argv[1])
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)
done = bridge.done_from_agent_out(
    "ash_done turns=3 max_turns=8 reason=done")
assert done == ("3", "8", "done"), done
assert bridge.done_from_agent_out("no done here") is None
stripped = bridge.strip_done_lines("keep\n[ash done] turns=3 reason=done")
assert stripped == "keep", stripped
print("  done:", done)
PY
pass 'ash_debug toggle; ash_done parsing and normal-mode stripping'

# ---------------------------------------------------------------------------
# 18. The prompt is the user's: an ash turn never sets PROMPT or RPROMPT.
# ---------------------------------------------------------------------------
if grep -qE '(^|[^A-Za-z])(R?PROMPT|PS1)=' "$ASH_ZSH_FILE"; then
  fail 'ash.zsh assigns PROMPT or RPROMPT; the rc file owns the prompt'
fi
cat >"$TMP/prompt-preserve.zsh" <<'EOS'
PROMPT='user-prompt'
RPROMPT='user-rprompt'
source "$ASH_ZSH_ROOT/ash/ash.zsh"
ash-ask-widget 'Reply with exactly: reply: PROMPT-KEEP' >/dev/null 2>&1
[[ "$PROMPT" == 'user-prompt' ]] || exit 10
[[ "$RPROMPT" == 'user-rprompt' ]] || exit 11
[[ -n "${ASH_REPLY:-}" ]] || exit 12
EOS
export ASH_SESSION=ash-smoke-prompt-keep
export ASH_FAKE_REPLY='reply: PROMPT-KEEP'
"$ZSH" -f "$TMP/prompt-preserve.zsh" >/dev/null 2>&1 || \
  fail 'an ash turn changed the user PROMPT or RPROMPT'
pass 'ash turn leaves the rc-defined PROMPT and RPROMPT untouched'

# ---------------------------------------------------------------------------
# 19. Session isolation: same exported ASH_SESSION, two shells, two sessions.
# ---------------------------------------------------------------------------
if grep -q 'session "${ASH_SESSION' "$ASH_ZSH_FILE"; then
  fail 'ash.zsh passes the shell ASH_SESSION param to a sink writer'
fi
grep -q 'session "$ASH_NATIVE_SESSION"' "$ASH_ZSH_FILE" || \
  fail 'ash.zsh does not use the native per-process session id'
s1=$(ASH_SESSION=ashrc-leak ASH_SESSION_SHARED= ASH_NATIVE_DISABLED=1 \
  "$ZSH" -fc 'ash-session' 2>/dev/null) || fail 'ash-session builtin failed (shell 1)'
s2=$(ASH_SESSION=ashrc-leak ASH_SESSION_SHARED= ASH_NATIVE_DISABLED=1 \
  "$ZSH" -fc 'ash-session' 2>/dev/null) || fail 'ash-session builtin failed (shell 2)'
[ -n "$s1" ] && [ -n "$s2" ] || fail 'ash-session printed nothing'
[ "$s1" != "$s2" ] || fail "two shells shared one session id: $s1"
case "$s1" in
  ashrc-leak-*) : ;;
  *) fail "session id not pid-namespaced: $s1" ;;
esac
case "$s2" in
  ashrc-leak-*) : ;;
  *) fail "session id not pid-namespaced: $s2" ;;
esac
s3=$(ASH_SESSION=ashrc-leak ASH_SESSION_SHARED=1 ASH_NATIVE_DISABLED=1 \
  "$ZSH" -fc 'ash-session' 2>/dev/null) || fail 'ash-session builtin failed (shared 1)'
s4=$(ASH_SESSION=ashrc-leak ASH_SESSION_SHARED=1 ASH_NATIVE_DISABLED=1 \
  "$ZSH" -fc 'ash-session' 2>/dev/null) || fail 'ash-session builtin failed (shared 2)'
[ "$s3" = "ashrc-leak" ] && [ "$s4" = "ashrc-leak" ] || \
  fail "ASH_SESSION_SHARED=1 did not pin one name: $s3 / $s4"

# End to end: two fixture shells, one exported name, two sink files.
unset ASH_SESSION_SHARED
export ASH_SESSION=ashrc-leak
export ASH_LEVEL=L3
export ASH_AGENT_ENABLED=1
export ASH_FAKE_REPLY='reply: LEAK-OK'
for tag in a b; do
  export ASH_SMOKE_ZLE="$TMP/leak-$tag.zle"
  export ASH_SMOKE_REPORT="$TMP/leak-$tag.report"
  "$ZSH" -f "$FIXTURE" "what's in this dir" >"$TMP/leak-$tag.out" 2>&1 || \
    fail "session-isolation invocation: $tag"
done
leak_files=$(find "$ASH_TRANSCRIPT_DIR" -maxdepth 1 -name 'ashrc-leak-*.jsonl' | wc -l)
[ "$leak_files" = 2 ] || \
  fail "expected two pid-namespaced sink files, found $leak_files"
for f in "$ASH_TRANSCRIPT_DIR"/ashrc-leak-*.jsonl; do
  python3 - "$f" <<'PY' || fail 'namespaced sink file missing its router event'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
route = [r for r in rows if r.get("kind") == "router_decision"]
assert len(route) == 1 and route[0]["router"]["label"] == "query", rows
print("  isolated sink:", sys.argv[1].rsplit("/", 1)[-1], "router=query")
PY
done
export ASH_SESSION_SHARED=1
pass 'session isolation: same exported ASH_SESSION yields per-pid sessions'

export ASH_AGENT_ENABLED=1
printf 'ALL_SMOKE_TESTS_PASSED sink=%s\n' "$ASH_TRANSCRIPT_DIR"
