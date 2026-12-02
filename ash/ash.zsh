# ash fork — ZLE integration.
#
# Source this from ~/.zshrc AFTER the fork is installed.  It defines two
# widgets: the explicit `ash-ask` widget on Ctrl-X a, and `ash-accept-line` on
# Enter.  The Enter widget runs the local router FIRST for every accepted line,
# records its JSON decision in the sink, then either routes natural language
# through the agent or passes a command to zsh unchanged.  '?' forces query and
# '!' forces shell, but only after routing; neither skips the router.
# With ASH_AGENT_ENABLED=1 and a level of L1+, the agent's proposed command is
# executed by ash's Python path and the command plus its result are shown.
# L0 is deny-all for the agent: a routed query may be denied, but no proposed
# command runs.
#
#   source /path/to/ash-zsh/ash/ash.zsh
#
# Optional settings (export before sourcing):
#   ASH_ROOT=/path/to/ash               ash policy / agent Python code
#   ASH_ZSH_ROOT=/path/to/ash-zsh       this fork (finds ash_exec_bridge.py)
#   ASH_LEVEL=L1                       intervention level; L0 denies execution
#   ASH_ASK_TIMEOUT=45                 bounded wait, seconds (1..600)
#   ASH_ASK_KEY='^Xa'                  key sequence for the explicit widget
#
# Router-first is the default for every accepted line at every level.  The
# ASH_AGENT_ENABLED opt-in gate controls whether a routed query may call the
# agent; it does not control routing or the sink decision record.

if [[ -n "${ASH_ZLE_LOADED:-}" ]]; then
  return 0
fi
ASH_ZLE_LOADED=1

: "${ASH_ROOT:=$HOME/Desktop/code/ash}"
: "${ASH_ZSH_ROOT:=$HOME/Desktop/code/ash-zsh}"
: "${ASH_LEVEL:=L1}"
: "${ASH_ASK_TIMEOUT:=45}"
: "${ASH_ASK_KEY:='^Xa'}"

# Per-process session id from the native init: the single source of truth for
# every fork-side writer.  An rc export of ASH_SESSION can never pin two shells
# to one transcript file; the native init namespaces an env-pinned name per pid
# unless ASH_SESSION_SHARED=1 opts in.  Shell code never passes $ASH_SESSION to
# a writer.
typeset -g ASH_NATIVE_SESSION
ASH_NATIVE_SESSION=$(ash-session 2>/dev/null) || ASH_NATIVE_SESSION=''
[[ -n "$ASH_NATIVE_SESSION" ]] || ASH_NATIVE_SESSION="${ASH_SESSION:-ash-default}"

# Busy indicator for a blocking agent turn.  ZLE cannot run widget code while
# the ash-ask builtin blocks, so the reliable part is a static status message
# painted BEFORE the call; that message survives until the reply is displayed.
# On a real terminal a small background spinner redraws one fixed-width line
# on /dev/tty: every frame starts with \r\033[K so no residue from a longer
# previous frame can pile up into a wall of frames, and ash-busy-off erases the
# line the same way before the result prints.  Frames are plain ASCII like the
# rest of zsh's own terminal output; no glyphs that render as boxes.  The
# accepted ask is already visible as the echoed command line, so the spinner
# carries no query text.  The smoke fixture sets ASH_SMOKE_ZLE and stubs zle,
# so it gets the static message only.
typeset -ga ash_busy_pids
ash-busy-frame() {
  # $1 spinner frame, $2 elapsed seconds.  One fixed-width busy line.
  printf '\r\033[K%s ash: working on it... %ds' "$1" "$2"
}
ash-busy-on() {
  emulate -L zsh
  local msg='ash: working on it...' frame
  [[ -o zle ]] || return 0
  if [[ -e /dev/tty && -z "${ASH_SMOKE_ZLE:-}" ]]; then
    # Primary indicator: the tty spinner.  A zle -M status message is NOT used
    # here: it paints one row below the accepted line and zle -R later wipes
    # that row, leaving a blank line between the ask and the result block.
    (
      local tick=0
      while :; do
        for frame in '|' '/' '-' '\'; do
          (( tick++ ))
          ash-busy-frame "$frame" "$(( tick / 10 ))" >/dev/tty
          sleep 0.1
        done
      done
    ) >/dev/null 2>&1 &!
    ash_busy_pids+=($!)
  else
    # Fallback only when the tty spinner is impossible.
    zle -M "$msg"
  fi
}
ash-busy-off() {
  emulate -L zsh
  local pid
  for pid in "${ash_busy_pids[@]}"; do
    kill "$pid" 2>/dev/null || :
  done
  ash_busy_pids=()
  if [[ -o zle && -e /dev/tty && -z "${ASH_SMOKE_ZLE:-}" ]]; then
    # Clear the spinner row only.  No zle -R here: ZLE's model row is not the
    # row we printed on, and its redraw is what opened a blank line between
    # the accepted ask and the result block.
    printf '\r\033[K' >/dev/tty
  fi
}

# One Enter produces one persistent output block above the prompt.  zle -M is
# a status-line message and vanishes on the next redraw, so it is never the
# display for a result.  zle -I tells ZLE its screen model is stale; print then
# writes the block to the terminal, and ZLE redraws only its prompt below it.
# Styling is restrained and zsh-native: user and command output stay verbatim;
# only ash's own label lines are dimmed, and not at all when NO_COLOR is set,
# so a plain terminal looks exactly like zsh's own messages.
ash-show-output() {
  emulate -L zsh
  local msg="${1-}" line
  [[ -n "$msg" ]] || return 0
  if [[ -n "${NO_COLOR:-}" ]]; then
    print -r -- "$msg"
  else
    local -a styled
    styled=()
    for line in "${(@f)msg}"; do
      case "$line" in
        'ash: executed '*|'exit: '*|'ash: denied: '*|'ash: no reply'*|'> '*|'[ash done] '*)
          styled+=$'\033[2m'"$line"$'\033[22m' ;;
        *)
          styled+="$line" ;;
      esac
    done
    print -r -- "${(F)styled}"
  fi
  if [[ -o zle ]]; then
    # Resync ZLE below the printed block: its model still points at the row
    # the accepted ask was typed on.  reset-prompt redraws the (now empty)
    # prompt at the current row and adopts it, so no blank row is inserted
    # between the ask and the result, and the next repaint is clean.
    zle .reset-prompt 2>/dev/null || zle -I
  fi
  return 0
}

# Reproduce what zsh would have shown for an accepted command: one prompt+ask
# line in scrollback.  The live line is cleared first so the ask appears once,
# then BUFFER is emptied by the caller and ZLE redraws a clean empty prompt.
ash-echo-accepted() {
  emulate -L zsh
  local line="$1"
  [[ -o zle ]] || return 0
  # Raw echo of the accepted line.  No zle -I here: invalidating makes ZLE
  # repaint its stale model (still holding the ask) wherever the cursor sits,
  # which duplicated the ask or opened a blank row.  ZLE resyncs once, below
  # the whole printed block, via zle .reset-prompt in ash-show-output.
  # Expand only the prompt; the accepted line is printed as raw text so a
  # literal '%' typed by the owner is never treated as a prompt escape.
  local rendered
  rendered=$(print -rP -- "$PROMPT")
  printf '\r\033[K%s%s\n' "$rendered" "$line" >/dev/tty
}

# Normal display is minimal: each executed command as "> command" and one
# short final reply.  Debug mode (ASH_DEBUG=1, or `ash_debug on` in .ashrc)
# shows the full detail instead: per-command output, exit codes, the turn
# count, the done reason and [ash done].  The bridge reads the same env var.
ash_debug() {
  emulate -L zsh
  if (( $# )); then
    case "$1" in
      on) export ASH_DEBUG=1 ;;
      off) export ASH_DEBUG=0 ;;
      *) print -ru2 -- 'usage: ash_debug [on|off]'; return 1 ;;
    esac
  fi
  print -r -- "ASH_DEBUG=${ASH_DEBUG:-0} (0 = normal display; 1 = full detail)"
}

# The prompt is the user's, always.  ash never sets PROMPT or RPROMPT; the
# rc file defines the prompt and an ash turn must leave it exactly as it was.
# (ash-echo-accepted only READS $PROMPT to echo the accepted ask once.)

# Bound the blocking wait.  The bridge gives the provider a shorter slice of
# this budget and reports the real exception, so a slow model never consumes
# the old 45 s outer timeout and then pretends no reply ever happened.
ash-call-agent() {
  emulate -L zsh
  # The wait is sourced, not guessed: ASH_AGENT_TIMEOUT is ash's own provider
  # budget.  When it is unset use a 60 s default that lets the paid model
  # finish.  The bridge derives its provider bound from this same value.
  local bound="${ASH_AGENT_TIMEOUT:-60}"
  [[ "$bound" == <1-600> ]] || bound=60
  local -x ASH_ASK_TIMEOUT=$bound
  ash-ask "$1"
}

# Explicit, opt-in agent turn.  With no query argument and a live ZLE, prompt
# in the minibuffer with vared.  Non-interactive callers pass the query as $1
# (used by the smoke tests); no minibuffer is attempted there.
ash-ask-widget() {
  emulate -L zsh
  local query="${1-}" reply rc
  local exec_status exec_code exec_cmd exec_out exec_reason msg

  if [[ -z "$query" ]]; then
    if [[ -o zle ]]; then
      query=''
      vared -p 'ash> ' query || return 1
    else
      print -ru2 -- 'ash-ask: no query (non-interactive callers pass one)'
      return 1
    fi
  fi
  [[ -z "$query" ]] && return 1

  ash-busy-on
  ash-call-agent "$query"
  rc=$?
  ash-busy-off
  if (( rc != 0 )); then
    # A failed turn is not a lost reply: say why instead of a bare message.
    ash-show-output "ash: no reply (agent turn failed, exit $rc)"
    return "$rc"
  fi
  if [[ -z "${ASH_REPLY-}" ]]; then
    ash-show-output 'ash: no reply (provider returned no text)'
    return 1
  fi

  # The bridge already composed the one display block in ASH_REPLY: reply text
  # plus, when relevant, the executed command and its output.  Never append a
  # second summary here, and never feed agent text into the editor buffer.
  reply="${ASH_REPLY-}"
  msg="$reply"
  ASH_LAST_REPLY="$msg"
  ash-show-output "$msg"
  return 0
}

# Accepted-Enter routing.  The router runs first for every line, including
# lines beginning with '?' or '!'.  Its JSON is recorded in the sink before any
# agent call, then handed to ash-ask -> ash_exec_bridge.py -> ash_shell.ask().
# That decision is what makes should_invoke admit natural language; the old
# sigil shortcut is not used for routed lines.
ash-accept-line() {
  emulate -L zsh
  local line="$BUFFER" decision='' label='' conf=0 force='' route_agent=0 rc
  local clean msg exec_status exec_code exec_cmd exec_out exec_reason
  local route_out route_line key val router_agent=0

  [[ -n "$line" ]] || { zle .accept-line; return; }

  # Router first, on the raw buffer, against the daemon socket.  One helper
  # process now does the socket query, the redacted sink write and the JSON
  # parse; zsh reads plain KEY<TAB>value lines, so no python3 -c is spawned.
  route_out=$(python3 -B "$ASH_ZSH_ROOT/ash/ash_enter_helper.py" \
    --text "$line" --session "$ASH_NATIVE_SESSION" 2>/dev/null)
  rc=$?
  if (( rc != 0 )) || [[ -z "$route_out" ]]; then
    # No router result means no agent call.  Keep normal zsh behaviour.
    zle .accept-line
    return
  fi
  for route_line in "${(@f)route_out}"; do
    [[ "$route_line" == *$'\t'* ]] || continue
    key=${route_line%%$'\t'*}
    val=${route_line#*$'\t'}
    case "$key" in
      DECISION) decision="$val" ;;
      LABEL) label="$val" ;;
      CONF) conf="$val" ;;
      AGENT) router_agent=$val ;;
    esac
  done
  [[ -n "$decision" ]] || { zle .accept-line; return; }

  case "$line" in
    '?'*) force=query ;;
    '!'*) force=shell ;;
  esac

  # '!' is a shell force applied AFTER routing: drop the sigil, then let zsh
  # accept the remainder so history expansion cannot eat the first word.
  if [[ "$force" == shell ]]; then
    clean=${line#!}
    clean=${clean# }
    BUFFER="$clean"
    zle .accept-line
    return
  fi

  if [[ "$force" == query ]]; then
    route_agent=1
  elif (( router_agent )); then
    route_agent=1
  fi

  # Router said command (or low confidence): normal zsh accept-line, unchanged.
  if (( ! route_agent )); then
    zle .accept-line
    return
  fi

  # The opt-in gate controls the agent call, not routing.  Routing and the sink
  # record above already happened, even with the gate off or at L0.
  ash_enter_gate=0
  case "${ASH_AGENT_ENABLED:-}" in
    1|true|yes|TRUE|YES|True|Yes) ash_enter_gate=1 ;;
  esac
  if (( ! ash_enter_gate )); then
    ash-echo-accepted "$line"
    BUFFER=''
    ash-show-output 'ash: denied: agent path is disabled (ASH_AGENT_ENABLED)'
    return 0
  fi

  # Routed query: the agent sees the text without the '?' sigil, but the router
  # saw the raw line.  The decision and force travel with the ash-ask call.
  clean="$line"
  if [[ "$force" == query ]]; then
    clean=${clean#?}
    clean=${clean# }
  fi
  export ASH_ROUTER_DECISION="$decision" ASH_ROUTE_FORCE="$force"
  # Echo the accepted ask once as a normal command line, then empty the input
  # so the final prompt is clean.  The spinner now runs on that empty line.
  ash-echo-accepted "$line"
  BUFFER=''
  ash-busy-on
  ash-call-agent "$clean"
  rc=$?
  ash-busy-off
  unset ASH_ROUTER_DECISION ASH_ROUTE_FORCE

  if (( rc != 0 )); then
    ash-show-output "ash: no reply (agent turn failed, exit $rc)"
    return 0
  fi
  if [[ -z "${ASH_REPLY-}" ]]; then
    ash-show-output 'ash: no reply (provider returned no text)'
    return 0
  fi

  # One block, composed by the bridge: reply text plus the executed command
  # and its output where applicable.  Do not append a second summary here.
  msg="${ASH_REPLY-}"
  ASH_LAST_REPLY="$msg"
  ash-show-output "$msg"
  return 0
}

if [[ -o zle ]]; then
  zle -N ash-ask-widget
  bindkey "$ASH_ASK_KEY" ash-ask-widget
  # Router-first is bound unconditionally: every level, gate on or off.
  zle -N ash-accept-line
  bindkey '^M' ash-accept-line
  bindkey '^J' ash-accept-line
fi
