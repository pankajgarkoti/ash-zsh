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

printf 'ALL_SMOKE_TESTS_PASSED sink=%s\n' "$ASH_TRANSCRIPT_DIR"
