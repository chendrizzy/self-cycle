# self-cycle

[![skills.sh](https://skills.sh/chendrizzy/self-cycle/self-cycle/badge)](https://skills.sh/chendrizzy/self-cycle/self-cycle)

Two Claude Code skills that let a session **cycle itself** and keep working:

- **`/self-compact`** — the session compacts its own context, then re-prompts itself so the work
  continues instead of stalling.
- **`/self-refresh`** — the session restarts its own pane (picking up a new Claude Code build, say),
  resumes the same conversation, and re-prompts itself.

Both are thin wrappers over one engine, `selfcycle.sh`. The engine arms a **detached watchdog** that
outlives your turn, injects the keystrokes, and then *proves* the injection was consumed by reading
the session's own transcript JSONL — rather than guessing from terminal chrome, which changes every
release.

## Requirements

> **Short version: yes, cmux is required — for both skills, with no fallback.**
> Everything below follows from that.

This is not a "works better with cmux" situation. `selfcycle.sh` drives a Claude Code session by
typing into its pane, and the only mechanism it has for that is the `cmux` CLI. There is no tmux,
screen, AppleScript, iTerm, or WezTerm path anywhere in the code.

| # | Requirement | Why, and what happens without it |
|---|---|---|
| 1 | **cmux**, installed and responsive | `resolve_cmux` tries `$SELFCYCLE_CMUX_BIN`, `PATH`, `/opt/homebrew/bin`, `/usr/local/bin`, and both `cmux.app` bundle paths, and accepts one only if `cmux ping` answers `PONG`. This is the **first** check when arming (`cmd_arm`); failure aborts with `SELFCYCLE_ABORT no working cmux binary found`. |
| 2 | **macOS 14 or later** | Transitive: cmux is a macOS app (`brew info --cask cmux` → `Required: macOS >= 14`). The engine is also BSD-userland-shaped throughout — `stat -f`, `/bin/zsh`, Homebrew paths — with no `uname` guard. On a non-macOS host you hit requirement 1 first. |
| 3 | **The session must be running inside a cmux pane** | The engine needs `CMUX_SURFACE_ID` (which cmux sets) to know which pane to type into. Unset → `SELFCYCLE_ABORT no CMUX_SURFACE_ID`. Override with `SELFCYCLE_SURFACE` if you know the id. (`cmd_arm`) |
| 4 | **A terminal pane, not a native agent surface** | cmux also hosts non-terminal agent surfaces (`--type agent-session --renderer react`). Keystrokes cannot reach those, so the engine probes with `read-screen` and refuses up front. (`cmd_arm`) |
| 5 | **cmux's Claude Code hook integration, enabled** | This is the requirement people miss. Installing the cmux *app* is not enough. The engine maps pane → session via `~/.cmuxterm/claude-hook-sessions.json`, which is written by cmux's Claude Code hook handler (`~/.cc-cmux/handler.cjs`, wired into a dozen-odd hook entries in `~/.claude/settings.json`). Nothing in this repo creates that file. Without it: `SELFCYCLE_ABORT cannot resolve session id`. Escape hatch: export `SELFCYCLE_SESSION_ID` yourself. (`REGISTRY`, `resolve_session`) |
| 6 | **`node`** | Not used by this repo directly, but requirement 5's handler is a `.cjs` script — no node, no registry, and the engine cannot resolve a session. |
| 7 | **Transcripts under the Claude projects tree** | `SELFCYCLE_PROJECTS` if set, else `$CLAUDE_CONFIG_DIR/projects`, else `$HOME/.claude/projects`. Searched with `find "$PROJECTS" -maxdepth 2 -name "<sessionId>.jsonl"` (`resolve_transcript`). A relocated Claude config dir is honoured. The abort names the path it searched (`root_exists`, `project_dirs`, `transcripts`). |
| 8 | **`jq`** | Every transcript oracle and the state-file write go through it. `need_jq` runs **before** session lookup on compact/refresh/watch/doctor. A missing `jq` aborts as `SELFCYCLE_ABORT jq not found on PATH` with an install hint — it does not blame the session registry. `status` and `abort` do not need it. |
| 9 | **`bash`** (a real bash, not `/bin/sh`) | `[[ ]]`, `<<<`, `BASH_SOURCE`. Deliberately written for **bash 3.2** — what macOS ships — so it avoids `${var^^}`, `mapfile`, and associative arrays. Newer bash is fine. |
| 10 | **`pkill`, and `ps` supporting `-p` / `-o comm=` / `-o ppid=`** | `pkill` is what makes `abort` actually cancel: it kills the running watchdog rather than merely freeing the lock. Without it `abort` still prints `ABORTED`, and an armed refresh respawns your pane ~8s after it was *armed* regardless. `ps` backs `pid_alive` / `own_claude_pid`. (`cmd_abort`) |
| 11 | **A writable state directory** (`SELFCYCLE_STATE`, default `state/` next to the engine) | Locks, envelopes, prompt files, and the log live there. If it cannot be created or is not writable: `SELFCYCLE_ABORT cannot write state directory`. If a lock mkdir fails and no lock dir is present: `cannot create lock ... state directory is not writable`, not a collision. A real in-window lock still reports `another self-cycle is already armed for this surface`. (`ensure_state`, `take_lock`, `cmd_arm`) |
| 12 | **`cmux` and `jq` on the watchdog's PATH** | Non-obvious: the detached watchdog re-execs under `env -i` with a **hardcoded** `PATH` of `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/bin`. Your interactive PATH does not apply. A `cmux` or `jq` installed anywhere else is invisible to it. The child **does** inherit `SELFCYCLE_STATE` and `SELFCYCLE_PROJECTS` (the resolved paths), so a relocated config dir still works after detach. (`spawn_watchdog`, `cmd_arm`, `cmd_doctor`) |

### `/self-refresh` needs one thing more

`/self-compact` works in any cmux-hosted Claude Code pane. **`/self-refresh` additionally requires
the pane to have a cmux resume binding** — i.e. to have been launched *by* cmux as an agent session.
Sessions started by typing `claude` into a shell inside a cmux pane do not have one.

The engine checks and refuses, because respawning a pane with no tracked resume command drops it
into a bare shell and **destroys the conversation** (`cmd_arm`). Check yours:

```bash
cmux surface resume show --surface "$CMUX_SURFACE_ID"
```

A resume command means you are good; `No resume binding` means `/self-refresh` will refuse.

### cmux subcommands used

`ping`, `send`, `send-key`, `read-screen`, `respawn-pane`, `surface resume show`, `top` (process
inspection), and — for the failure alarm only — `notify` and `trigger-flash`. No version check or
capability probe exists, so an older cmux fails at the call site rather than at arm time. Verified
working against **cmux 0.64.23**.

## Install

```bash
# 1. cmux (macOS 14+) and jq
brew install --cask cmux
brew install jq

# 2a. Agent Skills (engine + wrappers in one package)
npx skills add chendrizzy/self-cycle

# 2b. Slash skills for Claude Code (/self-cycle, /self-compact, /self-refresh)
bash "${SELFCYCLE_HOME:-$HOME/.agents/skills/self-cycle}/install.sh"

# 2c. Or clone, then the same installer
git clone https://github.com/chendrizzy/self-cycle.git ~/src/self-cycle
bash ~/src/self-cycle/install.sh
```

`install.sh` is idempotent. It always links the three names under `~/.claude/skills`. If `~/.agents/skills` or `~/.cursor/skills` already exists, it links there too. A correct link is left alone; an npx dump of this package is reused as the wrapper target so that root stays one version; a foreign file is not overwritten.

Then **enable cmux's Claude Code integration** (requirement 5) from cmux itself — this repo cannot
do it for you. It is what installs `~/.cc-cmux/handler.cjs` and wires it into `~/.claude/settings.json`,
which is what populates the session registry. You can tell it worked when
`~/.cmuxterm/claude-hook-sessions.json` exists and grows as you open Claude Code panes.

`npx skills add` installs the repo as the `self-cycle` skill (engine included). `install.sh` is what
makes `/self-compact` and `/self-refresh` show up in Claude Code. Both `SKILL.md` files invoke the
engine at `~/.claude/skills/self-cycle/selfcycle.sh`, falling back to
`~/.agents/skills/self-cycle/selfcycle.sh`. Override with `SELFCYCLE_HOME`. The engine itself
resolves its own directory, so the clone can live anywhere.

**Verify the install** — from inside a cmux-hosted Claude Code pane:

```bash
cmux ping && command -v jq && test -f ~/.cmuxterm/claude-hook-sessions.json && echo OK
bash "${SELFCYCLE_HOME:-$HOME/.claude/skills/self-cycle}/test.sh"   # then read the RESULT line
```

Note that `selfcycle.sh status` is *not* an install check — it only reports whether a cycle is
currently armed, and prints a clean `IDLE` even with no cmux, no `jq`, and no registry.

## Use

From inside a Claude Code session, ask it to self-compact or self-refresh, or call the engine
directly. The argument is the **continuation prompt** — what future-you wakes up to:

```bash
selfcycle.sh compact "<continuation prompt>"
selfcycle.sh refresh "<continuation prompt>"
```

The prompt is not typed into the pane — it is written to a file, and only a short (~290 char)
pointer is injected — so length and shape do not matter. (One fallback path types it directly: if
the transcript vanishes mid-cycle, the engine submits the prompt blind rather than drop it,
`finish_cycle`.) Be specific: name the task, the next step, and what is already done and
must not be redone.

```bash
selfcycle.sh status   # is a cycle armed? recent log lines
selfcycle.sh abort    # kill the watchdog and retire state (a real cancel)
selfcycle.sh doctor   # finish a cycle whose watchdog died
```

Progress and outcomes land in `state/selfcycle.log`. Every line the **watchdog** writes is prefixed
with the first 8 characters of the surface id; arm-time lines name the surface in full instead.
Every cycle on the machine appends to that one file.

`compact` refuses a session that **self-cycle itself** compacted in the last 5 minutes, since a
second compaction cannot improve on the first and each arming costs another `/compact`. A `/compact`
you typed by hand, or an automatic one, leaves no stamp and is not counted. Override with
`SELFCYCLE_COMPACT_COOLDOWN=0`.

## Tests

```bash
bash test.sh
```

**Read the `RESULT` line**, not a remembered count. The suite never injects
keystrokes into your pane and never respawns it. It does create and then remove a throwaway envelope
and lock under an obviously fake surface id in the live `state/` directory, and rewrites fixtures
under the gitignored `state/testfix/`. Runtime files (`state/`, editor junk, logs) are gitignored.

Source-level checks (missing `jq`, `CLAUDE_CONFIG_DIR` / `SELFCYCLE_PROJECTS`, unwritable `state/`,
`install.sh` under a fake `HOME`) **always run** and the suite **always prints `RESULT`**. Checks
that need a live cmux pane and a real session are skipped when `CMUX_SURFACE_ID` is unset; that skip
is not a silent pass of the whole file.

Individual tests stub cmux with throwaway fake binaries, but the live-pane section still requires a
real cmux pane to start.

## Design notes

Two ideas carry the reliability, both learned the hard way:

- **Never detect readiness from terminal chrome.** Footer text changes between Claude Code releases
  and a missed match strands the session idle forever. The engine injects, then proves consumption
  from the transcript. The one structural exception: it waits for the `❯` input line to *exist*
  before typing (up to 7 minutes, `SELFCYCLE_BOX_WAIT_SECS`), because a pane with no input box
  cannot be typed into at all.
- **Verify in two independent layers.** Keystroke level (the payload must *start* the input box
  after typing, and be gone after Enter) and transcript level (a `user` record carrying a unique
  nonce, then an `assistant` turn positioned after it). Either alone has produced false successes in
  practice — transcript-only once scored an operator's manual rescue as its own win.

Both `SKILL.md` files carry the full rationale, including the specific incidents behind each rule.

## License

MIT — see [LICENSE](LICENSE).
