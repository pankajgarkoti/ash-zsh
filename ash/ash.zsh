# ash fork — ZLE integration.
#
# Source this from ~/.zshrc AFTER the fork is installed.  It defines the
# explicit `ash-ask` widget and binds it to Ctrl-X a.  Nothing here reroutes
# typed commands: the widget only runs when that key sequence is pressed.
# With ASH_AGENT_ENABLED=1 and a level of L1+, the agent's proposed command is
# executed by ash's Python path and the command plus its result are shown.
# L0 is deny-all: nothing is executed.
#
#   source /path/to/ash-zsh/ash/ash.zsh
#
# Optional settings (export before sourcing):
#   ASH_ROOT=/path/to/ash               ash policy / agent Python code
#   ASH_ZSH_ROOT=/path/to/ash-zsh       this fork (finds ash_exec_bridge.py)
#   ASH_LEVEL=L1                       intervention level; L0 denies execution
#   ASH_ASK_TIMEOUT=45                 bounded wait, seconds (1..600)
#   ASH_ASK_KEY='^Xa'                  key sequence for the widget
#
# The opt-in gate from ash still applies: ASH_AGENT_ENABLED must be 1/true/yes.

if [[ -n "${ASH_ZLE_LOADED:-}" ]]; then
  return 0
fi
ASH_ZLE_LOADED=1

: "${ASH_ROOT:=$HOME/Desktop/code/ash}"
: "${ASH_ZSH_ROOT:=$HOME/Desktop/code/ash-zsh}"
: "${ASH_LEVEL:=L1}"
: "${ASH_ASK_TIMEOUT:=45}"
: "${ASH_ASK_KEY:='^Xa'}"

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

  ash-ask "$query"
  rc=$?
  (( rc == 0 )) || return "$rc"

  reply="${ASH_REPLY-}"
  exec_status="${ASH_EXEC_STATUS-}"
  exec_code="${ASH_EXEC_EXIT-}"
  exec_cmd="${ASH_EXEC_COMMAND-}"
  exec_out="${ASH_EXEC_OUTPUT-}"
  exec_reason="${ASH_EXEC_REASON-}"
  msg="$reply"

  # Display only.  Never feed agent text back into the editor buffer and
  # never replace or reroute what the owner typed.
  if [[ "$exec_status" == executed ]]; then
    msg+=$'\n'"ash: executed $exec_cmd (exit $exec_code)"
    if [[ -n "$exec_out" ]]; then
      if (( ${#exec_out} > 800 )); then
        exec_out="${exec_out[1,800]}..."
      fi
      msg+=$'\n'"$exec_out"
    fi
  elif [[ "$exec_status" == denied ]]; then
    msg+=$'\n'"ash: denied: $exec_reason"
  fi

  ASH_LAST_REPLY="$msg"
  if [[ -o zle ]]; then
    zle -M "${msg:-ash: no reply}"
  else
    print -r -- "$msg"
  fi
  return 0
}

if [[ -o zle ]]; then
  zle -N ash-ask-widget
  bindkey "$ASH_ASK_KEY" ash-ask-widget
fi
