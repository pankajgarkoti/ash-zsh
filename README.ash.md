# ash zsh fork

This is a fork of upstream zsh with native ash integration. Upstream history is
untouched; every ash change is a separate, labelled commit on top of:

```
fc0197106219e8faf731178c0063bd6d4b5200b1  (upstream master, 2026-11-29)
```

The fork adds these things and nothing else:

1. native `command_start` / `command_end` capture from the C command loop,
2. an `ash-ask` builtin with the ash opt-in gate and a bounded wait,
3. an `ash-ask` ZLE widget bound to **Ctrl-X a** (`^Xa`),
4. an `ash-accept-line` ZLE widget bound to **Enter** that routes accepted
   natural-language lines to the agent,
5. a thin Python execution bridge that calls the ash agent path with the
   router's JSON decision and executes what it proposes at L1 and above.

The only keybindings changed are the two documented below. The fork does not
capture keystrokes or terminal bytes: the Enter widget sees the completed
buffer when zsh accepts the line, not individual key presses.

## Danger: full autonomous execution

**At L1, L2 and L3 the agent executes the command it proposes, with no
confirmation. This includes destructive and outward commands.** The owner
accepted this risk on 1 December 2026. Ash's policy code is the source of
truth: `deny` blocks execution, while both `allow` and `confirm` execute at
L1+. `L0` stays deny-all for the agent: a routed query is denied and no
proposed command runs. If you need
observability only, leave `ASH_AGENT_ENABLED` unset and do not bind the Enter
route. The bridge uses a bounded wait (45 seconds by default) and ash's
own redactor for everything shown on screen or written to a transcript.

**Enter now routes English to that same full-authority agent.** Router-first
is the default at every level, including L0: every accepted line is routed and
recorded before any override. With the opt-in gate on, typing a query at the
prompt and pressing Enter can make the agent run a command immediately. This
is the same danger as above, reached without pressing `Ctrl-X a`. With the
gate off, a routed query is denied and no agent process starts; routing and
the sink record still happen.

## Build and install

The generated `configure` and `config.h.in` are committed so a fresh clone
builds without autoconf. If you change `configure.ac`, regenerate them with
`autoconf && autoheader` (autoconf 2.72 was used here).

```sh
git clone https://github.com/pankajgarkoti/ash-zsh.git
cd ash-zsh
./configure
make
./Src/zsh --version          # verify the binary runs
sudo make install            # optional; or use ./Src/zsh directly
```

Only gcc, make and ncurses development headers are needed. No system package
was installed to build this fork.

Then, in `~/.zshrc`:

```sh
export ASH_ROOT="$HOME/Desktop/code/ash"   # the ash agent loop / policy / sink repo
export ASH_ZSH_ROOT="$HOME/Desktop/code/ash-zsh"  # this fork (execution bridge)
export ASH_AGENT_ENABLED=1                 # opt-in gate; omit to stay observability-only
export ASH_LEVEL=L1                        # L0 denies all execution
source "$HOME/Desktop/code/ash-zsh/ash/ash.zsh"
```

`ASH_ROOT` defaults to `$HOME/Desktop/code/ash` and `ASH_ZSH_ROOT` defaults to
`$HOME/Desktop/code/ash-zsh`. If `ASH_ROOT` is missing, the agent call reports
an error rather than falling back to another implementation. Policy is never
reimplemented in C: the bridge imports `ash_policy` from `ASH_ROOT` and uses
the `ash_propose` decision that the ash agent emitted.

## Keybinding

| Key | Widget | Behaviour |
|-----|--------|-----------|
| `Ctrl-X a` | `ash-ask-widget` | minibuffer prompt `ash> `, one bounded agent turn, then the executed command and its result shown in the minibuffer (or the denial at L0) |
| `Enter` (`^M`, `^J`) | `ash-accept-line` | router first, then agent for natural language or normal zsh for commands |

The Enter binding is installed unconditionally under ZLE, at every level and
whether or not the agent gate is on. Router-first is the default, not a mode.
Override the explicit key with `ASH_ASK_KEY` before sourcing, for example
`export ASH_ASK_KEY='^X^A'`.
`bindkey '^Xa'` and `bindkey '^M'` show both bindings in an interactive shell.

### What Enter does

1. The raw buffer is passed once to `python3 "$ASH_ROOT/src/ash_router.py"
   --text "$BUFFER"`. This happens for every accepted line, including lines
   that start with `?` or `!`. Apostrophes stay inside one quoted argv element,
   so the shell parser never sees them. A failed or missing router result means
   no agent call and normal zsh accept-line.
2. The router JSON is recorded in the sink as a `router_decision` event before
   any invocation. `clean_and_redact` and locking are owned by
   `ash/src/ash_sink.py`.
3. `?` forces query and `!` forces shell, but only after routing. Forced shell
   drops the `!` sigil and calls `zle .accept-line`. Forced query calls the
   agent with the router decision plus a labelled `force-query` override.
4. A router `query` with confidence at least 0.5 is routed to the agent. The
   buffer is cleared and the reply, or the executed command, exit code and
   result, is shown in the minibuffer. The raw English line is never executed
   by zsh and never executed twice. With `ASH_AGENT_ENABLED` off, the query is
   denied after routing and no agent process starts.
5. A router `command`, a low-confidence decision, or an explicit `!` passes
   through to `zle .accept-line` unchanged.
6. At `L0` routing and the decision record still happen; the routed query is
   denied with no agent proposal and no execution.

Neither widget inserts agent text into the command line. The reply is
available as `$ASH_REPLY`, the execution details as `$ASH_EXEC_STATUS`,
`$ASH_EXEC_EXIT`, `$ASH_EXEC_COMMAND`, `$ASH_EXEC_OUTPUT` or
`$ASH_EXEC_REASON`, and the full displayed text as `$ASH_LAST_REPLY`.

Non-interactive/scripted callers can pass the query directly:

```sh
./Src/zsh -fc 'source ./ash/ash.zsh; ash-ask-widget "? Reply with exactly: reply: OK"'
```

## Differences from upstream zsh

- `Src/ash_native.c` is compiled into the main binary (`Src/zsh.mdd`). It
  calls `ash_sink.py` at the C level from `loop()` (`Src/init.c`) and from
  `execstring()` (`Src/exec.c`), so interactive shells and `zsh -c` both emit
  a `command_start` / `command_end` pair with no `preexec` / `precmd` function
  installed. Router decisions are computed only by
  `ash/src/ash_router.py` from the ZLE widget; the event schema, session name,
  locking and redaction come from `ash/src/ash_sink.py`. The native child
  gets `/dev/null` on stdin so a provider that sees a TTY cannot switch to
  interactive output and skip the `ash_*` tags.
- `Src/builtin.c` registers `ash-ask` (alias `ash_ask`). It checks
  `ASH_AGENT_ENABLED`, waits at most `ASH_ASK_TIMEOUT` seconds (default 45,
  max 600), and sets `ASH_REPLY` plus the `ASH_EXEC_*` parameters from the
  bridge's canonical `ash_reply` and `ash_exec` lines. It accepts the routed
  decision through `ASH_ROUTER_DECISION` / `ASH_ROUTE_FORCE` and passes both to
  the bridge. It never inserts a command into the editor buffer. Its decoders
  handle both `'\''` and the `'"'"'` form emitted by Python `shlex.quote`, so
  apostrophes in replies and commands are not truncated.
- `ash/ash_exec_bridge.py` makes one ash agent turn via `ash_shell.py`. For a
  routed line it passes `--decision` to `shell.ask()`, which is what makes
  `should_invoke()` admit natural language instead of relying on the sigil
  shortcut. It reads the `ash_propose` decision produced by `ash_policy.py`,
  and executes the exact proposed command at L1+ when the decision is `allow`
  or `confirm`. `deny` and L0 block execution. The command is read from the
  agent's 0600 pending side-car, and all displayed or logged text is redacted
  by ash's own redactor. Execution events are appended through `ash_sink.py`.
  It does not relay the agent's raw `ash_exec` line, so the C builtin always
  parses one canonical summary. When the agent loop already ran a proposal,
  the bridge reuses that event's exit code and output rather than running it
  again.
- `Src/init.c` sets the shell parameter `ASH_SESSION` to the same name the
  sink uses (`ASH_SESSION` env or `ash-YYYYMMDD-pid`), so a prompt can show it.
- `ash/ash.zsh` defines and binds both ZLE widgets. Set
  `ASH_NATIVE_DISABLED=1` to suppress native command events without disabling
  the builtin.

Everything else, including the normal `preexec` / `precmd` hooks, is upstream
zsh behaviour. Do not also source the stock `ash/zsh/ash.zsh` from the separate
ash repo in this fork, or you will get duplicate command events. If you want
the stock shell hooks instead, set `ASH_NATIVE_DISABLED=1`.

## Environment

| Variable | Default | Used by |
|----------|---------|---------|
| `ASH_ROOT` | `$HOME/Desktop/code/ash` | sink / policy / agent Python paths |
| `ASH_ZSH_ROOT` | `$HOME/Desktop/code/ash-zsh` | fork bridge path |
| `ASH_SESSION` | `ash-YYYYMMDD-pid` | sink filename and event `session` |
| `ASH_TRANSCRIPT_DIR` | `~/.local/state/ash/sessions` | ash sink (unchanged) |
| `ASH_AGENT_ENABLED` | unset/off | opt-in gate for the agent call |
| `ASH_LEVEL` | `L1` | ash policy level passed to the agent loop |
| `ASH_AGENT_MODEL` | ash default | provider model; set to your paid model if needed |
| `ASH_ASK_TIMEOUT` | `45` | bounded widget/builtin wait |
| `ASH_ASK_KEY` | `^Xa` | ZLE key sequence for the explicit widget |
| `ASH_ROUTER_DECISION` | unset | internal: router JSON passed from widget to builtin |
| `ASH_ROUTE_FORCE` | unset | internal: post-router `query` / `shell` force |
| `ASH_NATIVE_DISABLED` | unset | suppress native command events |

## Safety rules

- The router sees every accepted line before anything else, including `?`
  and `!` lines. No agent call is made without a router result, and the
  decision is recorded in the sink first. Router `command` lines and `!`
  lines go to normal zsh; only a query (or `?`) reaches the agent.
- The gate `ASH_AGENT_ENABLED=1` is checked before any provider process is
  started. With it off, Enter still routes and records the decision but denies
  the query; `ash-ask` exits 2 with no agent event.
- Quotes and apostrophes in natural language are passed as one quoted argv
  element to the router and to the bridge; they never reach the shell parser.
- A reply-only route clears the line and shows the reply. An executed route
  clears the line and shows the command, exit code and result once. The raw
  English is never run as a shell command.
- Redaction is owned by `ash/src/redact.py` via `ash_sink.py`; the fork does
  not duplicate it. The fork does not capture keystrokes or terminal bytes.
- **Full execution authority at L1+.** The agent executes its own proposals
  with no confirmation step, including destructive and outward commands. This
  is deliberate and the owner accepted the risk. `L0` is deny-all. The only
  human gate is `ASH_AGENT_ENABLED=1`; turning it off restores pure
  observability.
- Both widgets only display the command and result. They never insert agent
  text into the command line and never silently re-execute a command.
- No owner browser tabs, credentials, personal messages or system package
  installation are used by the fork or its tests. Smoke tests write only to a
  temporary directory under `/tmp/opencode/`.

## Smoke tests

```sh
./ash/smoke-test.sh /path/to/ash-zsh/Src/zsh
```

The script uses a temporary `ASH_TRANSCRIPT_DIR`, checks the native event pair
and redaction, invokes the widget with a real provider reply (paid Go is
honoured via `ASH_AGENT_MODEL`), checks that the gate-off path makes no agent
call, then checks a benign L1 execution and an L0 deny using scratch files
under the temporary directory.

`ash/enter-route-fixture.zsh` drives `ash-accept-line` non-interactively with
a stub `zle`, so the Enter cases run offline. They cover the apostrophe input,
an apostrophe in the reply, `?` force query, a proposal executed once with the
command and exit shown, `hi` / `ls` / `git status` passthrough, `!` force
shell, and L0 denial. Every case asserts that a `router_decision` was written
before `agent_query`, and that passthrough calls `zle .accept-line` while
routed calls do not. Set `ASH_SMOKE_FAKE_REPLY` to run the agent assertions
offline too. All tests write only under `/tmp/opencode/`.

**Current status:** green. `ASH_SMOKE_FAKE_REPLY=SMOKE-BASELINE
./ash/smoke-test.sh ./Src/zsh` exits 0 and ends with
`ALL_SMOKE_TESTS_PASSED`. This branch is still not the fork default.

## Upgrade / rebase

```sh
git remote add upstream https://github.com/zsh-users/zsh.git   # once
git fetch upstream
git rebase upstream/master
```

Resolve conflicts in the labelled ash commits (`build: vendored configure`,
`native hooks and ash-ask builtin`, `ZLE widget`, `docs and smoke tests`,
`build: no autoconf from make`, `ash: full autonomous execution at L1+`,
`smoke: L1 execution and L0 deny cases`,
`docs: execution authority and danger note`) in order, then re-run:

```sh
./configure && make && ./ash/smoke-test.sh ./Src/zsh
```

If upstream changed `configure.ac`, regenerate `configure` and `config.h.in`
with autoconf 2.72 and commit that as its own labelled build commit.
