#!/usr/bin/env zsh
# Offline harness for ash-accept-line.  Invoked by ash/smoke-test.sh with the
# accepted line as $1.  Non-interactive, so `zle` is stubbed to record calls;
# the real widget is bound only under ZLE.  No provider call is made when the
# caller sets ASH_FAKE_REPLY.
emulate -L zsh
ROOT=${ASH_ZSH_ROOT:?ASH_ZSH_ROOT is required}
source "$ROOT/ash/ash.zsh"

zle() {
  print -r -- "$*" >> "$ASH_SMOKE_ZLE"
}
: > "$ASH_SMOKE_ZLE"

BUFFER="$1"
ash-accept-line

{
  print -r -- "BUFFER=$BUFFER"
  print -r -- "REPLY=${ASH_REPLY-}"
  print -r -- "STATUS=${ASH_EXEC_STATUS-}"
  print -r -- "COMMAND=${ASH_EXEC_COMMAND-}"
  print -r -- "OUTPUT=${ASH_EXEC_OUTPUT-}"
  print -r -- "REASON=${ASH_EXEC_REASON-}"
} > "$ASH_SMOKE_REPORT"
