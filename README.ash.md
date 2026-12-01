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
4. a thin Python execution bridge that calls the ash agent path and executes
   what it proposes at L1 and above.

It does **not** reroute typed commands, capture keystrokes, or change upstream
keybindings other than the one documented below.

## Danger: full autonomous execution

**At L1, L2 and L3 the agent executes the command it proposes, with no
confirmation. This includes destructive and outward commands.** The owner
accepted this risk on 1 December 2026. Ash's policy code is the source of
truth: `deny` blocks execution, while both `allow` and `confirm` execute at
L1+. `L0` stays deny-all: no agent call and no execution. If you need
observability only, leave `ASH_AGENT_ENABLED` unset and do not set `ASH_LEVEL`
above `L0`. The bridge uses a bounded wait (45 seconds by default) and ash's
own redactor for everything shown on screen or written to a transcript.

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

Override with `ASH_ASK_KEY` before sourcing, for example
`export ASH_ASK_KEY='^X^A'`. `bindkey '^Xa'` shows the binding in an
interactive shell. The widget never inserts agent text into the command line
and never reroutes typed input; the reply is available as `$ASH_REPLY`, the
execution details as `$ASH_EXEC_STATUS`, `$ASH_EXEC_EXIT`,
`$ASH_EXEC_COMMAND`, `$ASH_EXEC_OUTPUT` or `$ASH_EXEC_REASON`, and the full
displayed text as `$ASH_LAST_REPLY`.

Non-interactive/scripted callers can pass the query directly:

```sh
./Src/zsh -fc 'source ./ash/ash.zsh; ash-ask-widget "? Reply with exactly: reply: OK"'
```

## Differences from upstream zsh

- `Src/ash_native.c` is compiled into the main binary (`Src/zsh.mdd`). It
  calls `ash_sink.py` at the C level from `loop()` (`Src/init.c`) and from
  `execstring()` (`Src/exec.c`), so interactive shells and `zsh -c` both emit
  a `command_start` / `command_end` pair with no `preexec` / `precmd` function
  installed. Router decisions are not computed by the fork; the event schema,
  session name, locking and redaction come from `ash/src/ash_sink.py`.
- `Src/builtin.c` registers `ash-ask` (alias `ash_ask`). It checks
  `ASH_AGENT_ENABLED`, waits at most `ASH_ASK_TIMEOUT` seconds (default 45,
  max 600), and sets `ASH_REPLY` plus the `ASH_EXEC_*` parameters from the
  bridge's tagged `ash_reply` and `ash_exec` lines. It never inserts a command
  into the editor buffer.
- `ash/ash_exec_bridge.py` makes one ash agent turn via `ash_shell.py`, reads
  the `ash_propose` decision produced by `ash_policy.py`, and executes the
  exact proposed command at L1+ when the decision is `allow` or `confirm`.
  `deny` and L0 block execution. The command is read from the agent's 0600
  pending side-car, and all displayed or logged text is redacted by ash's own
  redactor. Execution events are appended through `ash_sink.py`.
- `Src/init.c` sets the shell parameter `ASH_SESSION` to the same name the
  sink uses (`ASH_SESSION` env or `ash-YYYYMMDD-pid`), so a prompt can show it.
- `ash/ash.zsh` defines and binds the ZLE widget. Set `ASH_NATIVE_DISABLED=1`
  to suppress native command events without disabling the builtin.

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
| `ASH_ASK_KEY` | `^Xa` | ZLE key sequence |
| `ASH_NATIVE_DISABLED` | unset | suppress native command events |

## Safety rules

- Shell is the default. A command is never rerouted to the agent. The only
  agent entry points are the explicit `ash-ask` builtin and the `^Xa` widget.
- The gate `ASH_AGENT_ENABLED=1` is checked before any provider process is
  started. With it off, `ash-ask` exits 2 and writes no agent event.
- Redaction is owned by `ash/src/redact.py` via `ash_sink.py`; the fork does
  not duplicate it. The fork does not capture keystrokes or terminal bytes.
- **Full execution authority at L1+.** The agent executes its own proposals
  with no confirmation step, including destructive and outward commands. This
  is deliberate and the owner accepted the risk. `L0` is deny-all. The only
  human gate is `ASH_AGENT_ENABLED=1`; turning it off restores pure
  observability.
- The widget only displays the command and result. It never inserts agent text
  into the command line, never reroutes typed input and never silently
  re-executes a command.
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
under the temporary directory. Both execution cases use an offline fake
provider reply, so no provider call or host mutation is involved. Set
`ASH_SMOKE_FAKE_REPLY` to run the agent assertions offline too.

**Current status:** the native event pair, redaction, gate-off and L0 denial
checks pass, and the benign L1 scratch marker is created. The L1 display
assertion currently fails with exit 1 (`FAIL L1 widget did not display the
executed command`): the widget prints `[ash executed] ...` while the script
greps for `ash: executed`. Do not claim a fully green smoke run until that
assertion is reconciled. This branch is still not the fork default.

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
