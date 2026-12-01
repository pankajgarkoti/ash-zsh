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

# Accepted-Enter routing.  The router runs first for every line, including
# lines beginning with '?' or '!'.  Its JSON is recorded in the sink before any
# agent call, then handed to ash-ask -> ash_exec_bridge.py -> ash_shell.ask().
# That decision is what makes should_invoke admit natural language; the old
# sigil shortcut is not used for routed lines.
ash-accept-line() {
  emulate -L zsh
  local line="$BUFFER" decision meta label conf force='' route_agent=0 rc
  local clean msg exec_status exec_code exec_cmd exec_out exec_reason

  [[ -n "$line" ]] || { zle .accept-line; return; }

  # Router first, on the raw buffer.  Apostrophes stay inside a quoted argv
  # element, so the shell parser never sees them.
  decision=$(python3 "$ASH_ROOT/src/ash_router.py" --text "$line" 2>/dev/null)
  rc=$?
  if (( rc != 0 )) || [[ -z "$decision" ]]; then
    # No router result means no agent call.  Keep normal zsh behaviour.
    zle .accept-line
    return
  fi

  # Record the router decision before invocation.  ash_sink.py owns redaction,
  # locking and the JSONL format; the 'router' field comes from --decision.
  python3 "$ASH_ROOT/src/ash_sink.py" \
    --session "${ASH_SESSION:-ash-default}" --kind router_decision \
    --text "$line" --decision "$decision" >/dev/null 2>&1

  meta=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("label",""), d.get("confidence",0))' \
    "$decision" 2>/dev/null)
  label=${meta%% *}
  conf=${meta#* }
  [[ "$label" == "$conf" ]] && conf=0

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
  elif [[ "$label" == query ]] && \
       python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= 0.5 else 1)' \
         "$conf" 2>/dev/null; then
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
    BUFFER=''
    zle -M 'ash: denied: agent path is disabled (ASH_AGENT_ENABLED)'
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
  ash-ask "$clean"
  rc=$?
  unset ASH_ROUTER_DECISION ASH_ROUTE_FORCE

  # Consume the accepted English line.  It is never executed by zsh.
  BUFFER=''
  if (( rc != 0 )); then
    zle -M "ash: route failed (exit $rc)"
    return 0
  fi

  msg="${ASH_REPLY-}"
  exec_status="${ASH_EXEC_STATUS-}"
  exec_code="${ASH_EXEC_EXIT-}"
  exec_cmd="${ASH_EXEC_COMMAND-}"
  exec_out="${ASH_EXEC_OUTPUT-}"
  exec_reason="${ASH_EXEC_REASON-}"
  if [[ "$exec_status" == executed ]]; then
    msg+=$'\n'"ash: executed $exec_cmd (exit $exec_code)"
    if [[ -n "$exec_out" ]]; then
      if (( ${#exec_out} > 800 )); then exec_out="${exec_out[1,800]}..."; fi
      msg+=$'\n'"$exec_out"
    fi
  elif [[ "$exec_status" == denied ]]; then
    msg+=$'\n'"ash: denied: $exec_reason"
  fi
  ASH_LAST_REPLY="$msg"
  zle -M "${msg:-ash: no reply}"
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
