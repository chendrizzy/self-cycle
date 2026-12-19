#!/usr/bin/env bash
# selfcycle.sh — shared engine for /self-compact and /self-refresh.
#
# A Claude Code session drives its OWN compaction or restart by injecting keystrokes into its own
# cmux surface, then guarantees it resumes outstanding work afterwards.
#
# CORE DESIGN RULE — why this is reliable where screen-scraping watchdogs are not:
#   We never try to detect "is the TUI ready for input?" from terminal chrome. Chrome changes every
#   Claude Code release and any missed match strands the session idle forever. Instead we INJECT and
#   then PROVE the injection was consumed by looking for it in the session's own transcript JSONL.
#   Not proven yet => inject again. This closed loop is correct regardless of how long startup takes,
#   what the footer says, or whether the session was mid-turn.
#
# NOTE ON `set -e`: deliberately NOT enabled. This script's whole job is to keep going when a step
# fails. A stray non-zero (a grep with no match, a transient socket error) must never abort the
# watchdog, because aborting is exactly the failure mode we exist to prevent.
set -uo pipefail

SELF="${BASH_SOURCE[0]}"
DIR="$(cd "$(dirname "$SELF")" && pwd)"
STATE="${SELFCYCLE_STATE:-$DIR/state}"
REGISTRY="$HOME/.cmuxterm/claude-hook-sessions.json"
# Claude Code relocates its tree with CLAUDE_CONFIG_DIR; an explicit override wins.
PROJECTS="${SELFCYCLE_PROJECTS:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects}"

# ---- tunables (env-overridable) ---------------------------------------------------------------
PROCESS_WAIT_SECS="${SELFCYCLE_PROCESS_WAIT_SECS:-600}"  # wait for a PROVEN-submitted message to run
PROCESS_NOTE_SECS="${SELFCYCLE_PROCESS_NOTE_SECS:-60}"   # how often to log that we are still waiting
SENDNOW_AFTER_SECS="${SELFCYCLE_SENDNOW_AFTER_SECS:-60}" # a /compact queued this long gets force-sent
SENDNOW_MAX="${SELFCYCLE_SENDNOW_MAX:-4}"                # send-now presses before just waiting it out
SENDNOW_IDLE_SECS="${SELFCYCLE_SENDNOW_IDLE_SECS:-8}"    # no send-now press within this long of operator input
DRAFT_WAIT_SECS="${SELFCYCLE_DRAFT_WAIT_SECS:-90}"      # wait this long for an operator draft to leave the box
SEND_ATTEMPTS="${SELFCYCLE_SEND_ATTEMPTS:-8}"          # re-injections before giving up on a prompt
COMPACT_COOLDOWN="${SELFCYCLE_COMPACT_COOLDOWN:-300}"  # refuse to compact a session that just did
COMPACT_TIMEOUT="${SELFCYCLE_COMPACT_TIMEOUT:-900}"    # wait for compaction to finish
RESTART_TIMEOUT="${SELFCYCLE_RESTART_TIMEOUT:-240}"    # wait for a respawned session to register
MOVED_TIMEOUT="${SELFCYCLE_MOVED_TIMEOUT:-180}"        # wait for the session to actually start working
DEADLINE_SECS="${SELFCYCLE_DEADLINE_SECS:-1800}"       # absolute cap; watchdog always exits by this
ARM_DELAY="${SELFCYCLE_ARM_DELAY:-8}"                  # let the caller finish its turn first
BOX_LINES="${SELFCYCLE_BOX_LINES:-300}"   # read-screen depth; the box grows with its text
# Backspaces per clearing round. 0 or a non-number would make clear_input a no-op that still
# reports success, and on bash 3.2 a non-number aborts the shell outright inside (( )).
CLEAR_BATCH="${SELFCYCLE_CLEAR_BATCH:-200}"
[[ "$CLEAR_BATCH" =~ ^[1-9][0-9]*$ ]] || CLEAR_BATCH=200
BOX_WAIT_SECS="${SELFCYCLE_BOX_WAIT_SECS:-420}"   # wait for a respawned pane to render its input box
SEND_CHUNK="${SELFCYCLE_SEND_CHUNK:-350}"          # max chars per cmux send; see send_chunked()
POLL="${SELFCYCLE_POLL:-3}"

DEFAULT_PROMPT='Your session was just cycled by self-cycle (this is an automated continuation prompt, not a new task). Your conversation was preserved. Re-read your most recent context — including any active /goal, todo list, and the last few messages — and CONTINUE the outstanding work exactly where you left off. Do not restart anything from scratch, do not re-run work that already completed, and do not ask the user what to do next; if the prior work is finished, say so briefly and stop.'

# ---- primitives --------------------------------------------------------------------------------
now() { date +%s; }
stamp() { date -u +%FT%TZ; }
LOG="${SELFCYCLE_LOG:-$STATE/selfcycle.log}"
# Every cycle on the machine appends to ONE log, and only ARMED/WATCH lines name their surface. Two
# sessions cycling at once therefore interleave progress lines that are individually unattributable:
# a live run needed timestamp arithmetic against each cycle's elapsed-seconds field to work out whose
# "WARN compact-command not consumed" was whose. A short surface tag makes the log readable without
# reconstructing it. Set once the surface is known; empty (and so absent) before that.
LOG_TAG=""
log() { mkdir -p "$STATE"; printf '%s %s%s\n' "$(stamp)" "${LOG_TAG:+[$LOG_TAG] }" "$*" >> "$LOG"; printf '%s\n' "$*" >&2; }

need_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  echo "SELFCYCLE_ABORT jq not found on PATH — every transcript check goes through it. Install with: brew install jq" >&2
  return 1
}

ensure_state() {
  mkdir -p "$STATE" 2>/dev/null
  if [[ ! -d "$STATE" || ! -w "$STATE" ]]; then
    echo "SELFCYCLE_ABORT cannot write state directory $STATE" >&2
    return 1
  fi
}

# mkdir lock dir. A failed mkdir with no lock present is a write failure, not a collision —
# that used to print "already armed (0s ago)" because stat on a missing path fell back to now.
take_lock() {
  local lock="$1"
  if mkdir "$lock" 2>/dev/null; then return 0; fi
  if [[ ! -d "$lock" ]]; then
    echo "SELFCYCLE_ABORT cannot create lock $lock — state directory is not writable" >&2
    return 1
  fi
  local age; age=$(( $(now) - $(stat -f %m "$lock" 2>/dev/null || now) ))
  if (( age < DEADLINE_SECS )); then
    echo "SELFCYCLE_ABORT another self-cycle is already armed for this surface (${age}s ago)" >&2
    return 1
  fi
  rmdir "$lock" 2>/dev/null
  mkdir "$lock" 2>/dev/null || { echo "SELFCYCLE_ABORT lock contention" >&2; return 1; }
}

# Locate a WORKING cmux binary. Hardcoding a PATH is what broke this: the detached watchdog runs
# under `env -i`, so it loses the environment that made `cmux` resolvable for its parent, and the
# once-valid /usr/local/bin/cmux is now a dangling symlink into a volume path that no longer exists.
# So we resolve a real binary and PROVE it answers (`cmux ping` -> PONG, which needs no arguments and
# no surface), rather than trusting that a path exists.
resolve_cmux() {
  local c
  # cmux 2 installs its supported CLI inside the app bundle.  A Volta shim named
  # `cmux` may still be earlier on PATH and is an unrelated 0.1 program, so never
  # let it win over the active app CLI.
  for c in "${SELFCYCLE_CMUX_BIN:-}" \
           /Applications/cmux.app/Contents/Resources/bin/cmux \
           /opt/homebrew/bin/cmux /usr/local/bin/cmux \
           "$(command -v cmux 2>/dev/null)" \
           "$HOME/Applications/cmux.app/Contents/Resources/bin/cmux"; do
    [[ -n "$c" && -x "$c" ]] || continue
    # Classic printed the literal PONG; Next prints a structured ping table.  The
    # command exit code is the stable contract for both, while an unrelated 0.1
    # cmux shim exits nonzero for this subcommand.
    "$c" ping >/dev/null 2>&1 && { printf '%s' "$c"; return 0; }
  done
  return 1
}

# cmux Next deliberately does not expose Classic's surface/keystroke protocol to
# managed coding-agent terminals.  Its stable supported boundary is an agent-aware
# terminal send addressed by term_… .
cmux_is_next() {
  "$CMUX_BIN" version --json 2>/dev/null | jq -e '.app.classic == false' >/dev/null 2>&1
}

# A Next Claude terminal does not export CMUX_* into its child process.  At arm
# time this script is a descendant of the Claude process, however, and Next exposes
# that process as a direct child of exactly one agent terminal.  Resolve the stable
# terminal id then carry it into the detached watchdog envelope.
# A terminal's `process show` lists its shell pid and only that shell's DIRECT children. Claude is
# often deeper: a resume typed into a nested shell, a wrapper, `zsh -> zsh -> claude` (Finale,
# 2026-12-18: abort "could not map"). So match on the whole ancestor chain of the Claude pid.
pid_ancestors() {                         # <pid> -> JSON array of pid and its ancestors
  local p="$1" out="" depth=0
  while [[ "$p" =~ ^[0-9]+$ && "$p" != "0" && "$p" != "1" && $depth -lt 32 ]]; do
    out="${out:+$out,}$p"
    p="$(${SELFCYCLE_PS:-ps} -p "$p" -o ppid= 2>/dev/null | tr -d ' ')"
    depth=$(( depth + 1 ))
  done
  printf '[%s]' "$out"
}
resolve_next_terminal() {                 # <claude-pid> -> term_…
  local pid="$1" term process anc
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  anc="$(pid_ancestors "$pid")"
  while IFS= read -r term; do
    [[ -z "$term" ]] && continue
    process="$("$CMUX_BIN" terminal "$term" process show --json 2>/dev/null)"
    printf '%s' "$process" | jq -e --argjson anc "$anc" \
      '(.pid as $p | $anc | index($p) != null) or ([(.children // [])[] | . as $c | $anc | index($c) != null] | any)' >/dev/null 2>&1 \
      && { printf '%s' "$term"; return 0; }
  done < <("$CMUX_BIN" --json terminal list --agents 2>/dev/null | jq -r '.[].terminal // empty' 2>/dev/null)
  return 1
}
CMUX_BIN="${SELFCYCLE_CMUX_BIN:-cmux}"
TRANSPORT="classic"
NEXT_TERM=""
# respawn resolves --surface within the DEFAULT workspace, so a surface belonging to another
# workspace is rejected as "Surface not found" even though it plainly exists. Always pass this.
WS_ARG=""
PROMPT_FILE=""

# cmux 2 removed `read-screen`; the Next transport reads a term_… screen with
# `cmux terminal <term> screen read --lines N`. Every screen read goes through here.
screen_read() {                           # <surface> <lines>
  if [[ "$TRANSPORT" == "next" && -n "$NEXT_TERM" ]]; then
    cmuxr terminal "$NEXT_TERM" screen read --lines "$2"
  else
    cmuxr read-screen --surface "$1" --lines "$2"
  fi
}

# Every cmux call is retried: the socket can transiently refuse writes (observed:
# "Failed to write to socket (Broken pipe, errno 32)") while the app is busy respawning a pane.
# A detached process CAN reach the socket (verified: ppid=1, env -i) — transient failures are the
# only real hazard, so retry rather than avoid.
cmuxr() {
  local a out rc
  for a in 1 2 3 4; do
    out="$("$CMUX_BIN" "$@" 2>&1)"; rc=$?
    if [[ $rc -eq 0 ]]; then printf '%s' "$out"; return 0; fi
    [[ $a -lt 4 ]] && sleep $(( a ))
  done
  # Four consecutive failures is not a transient blip, so say so ONCE, here, for every caller.
  # This is how the four-minute mystery run stayed unexplainable: its last two attempts died at
  # `cmuxr send ... >/dev/null 2>&1 || return 1`, which threw the subcommand, the exit code and
  # cmux's own error text (e.g. a broken socket) into /dev/null. The operator saw only the generic
  # "injection did not register" - identical to "the pane holds our text but drops Enter", which
  # needs the OPPOSITE response. Logging inside the wrapper fixes every call site at once.
  # Safe for callers that capture stdout: log() writes only to $LOG and stderr, never stdout.
  # No flood risk: clear_input's backspace loop calls $CMUX_BIN directly, bypassing this wrapper.
  log "WARN cmux $1 failed after 4 tries (rc=$rc): $(printf '%s' "$out" | tr '\n\r' '  ' | cut -c1-200)"
  printf '%s' "$out"; return 1
}

# Wrap a command so it runs under a LOGIN shell.
#
# cmux's tracked resume command executes the agent through a non-interactive /bin/sh, which never
# sources the user profile. A pane respawned that way comes back with a stripped PATH: no
# ~/.local/bin, no /opt/homebrew/bin, no ~/.volta/bin. The conversation survives, but every
# PATH-dependent hook silently breaks -- observed as a flood of
#   Stop hook error: /bin/sh: node: command not found
# because the agent process could no longer find node at all. Verified in an isolated pane:
#   respawn via `sh -c`   -> node NOT FOUND
#   respawn via `zsh -lc` -> ~/.local/bin/node
login_wrap() {
  local cmd="$1" esc
  esc=$(printf '%s' "$cmd" | sed "s/'/'\\\\''/g")   # each ' becomes '\\''
  printf "%s -lc '%s'" "${SELFCYCLE_LOGIN_SHELL:-/bin/zsh}" "$esc"
}

notify_fail() {
  local surf="$1" msg="$2"
  # --workspace defaults to $CMUX_WORKSPACE_ID, which is EMPTY in the detached watchdog because it
  # runs under `env -i`. Both calls then resolve the surface inside the default workspace and fail
  # with "not_found: Surface not found" - a real run logged exactly that for trigger-flash, so the
  # visual alarm never fired on the failure it was there to announce. Same defect already fixed for
  # respawn-pane; WS_ARG is initialised empty, so passing it unset-safe here costs nothing.
  cmuxr notify $WS_ARG --title "self-cycle FAILED" --body "$msg" --surface "$surf" >/dev/null 2>&1
  cmuxr trigger-flash $WS_ARG --surface "$surf" >/dev/null 2>&1
}

# ---- identity resolution -----------------------------------------------------------------------
# Every session id that could be the one this pane's process is writing, one per line. The pane's
# announced id alone is not enough: after a fork, Claude Code announced a NEW id in the pane 5s after
# the original (same pid) but kept appending to the ORIGINAL id's transcript, and no file for the new
# id ever existed (2026-10-01, arming aborted twice). So the candidates are the announced id, every
# registry session on this pane under the same live pid, and -- only for our own pane, never one we
# were pointed at -- the id Claude Code exports to our shell.
session_candidates() {                    # session_candidates <surface> -> ids
  local surf="$1"
  [[ -f "$REGISTRY" ]] && jq -r --arg s "$surf" '
    (.activeSessionsBySurface[$s].sessionId // empty) as $a
    | ($a, ((.sessions // {})[$a].pid // empty) as $p
           | (.sessions // {}) | to_entries[]
           | select(.value.surfaceId == $s and .value.pid == $p) | .key)' "$REGISTRY" 2>/dev/null
  [[ -n "${CLAUDE_CODE_SESSION_ID:-}" && "$surf" == "${CMUX_SURFACE_ID:-}" ]] && echo "$CLAUDE_CODE_SESSION_ID"
  [[ -n "${SELFCYCLE_SESSION_ID:-}" ]] && echo "$SELFCYCLE_SESSION_ID"
  return 0
}

# The candidate whose transcript was written most recently: that is the file the process is actually
# appending to (a fork's phantom id has none; a fresh /clear's file is newer than the old one). A
# manual override wins whenever its transcript exists. With no transcript for any candidate, return
# the announced id so the caller's abort names what the registry claimed.
resolve_session() {                       # resolve_session <surface> -> session id
  local surf="$1" id f m best="" best_m=-1 first=""
  if [[ -n "${SELFCYCLE_SESSION_ID:-}" && -n "$(resolve_transcript "$SELFCYCLE_SESSION_ID")" ]]; then
    printf '%s' "$SELFCYCLE_SESSION_ID"; return
  fi
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    [[ -z "$first" ]] && first="$id"
    f="$(resolve_transcript "$id")"; [[ -z "$f" ]] && continue
    m="$(stat -f %m "$f" 2>/dev/null || echo 0)"
    (( m > best_m )) && { best="$id"; best_m="$m"; }
  done < <(session_candidates "$surf")
  printf '%s' "${best:-$first}"
}

resolve_transcript() {                    # resolve_transcript <session id> -> path
  # Find by exact filename anywhere under $PROJECTS: independent of the session's cwd,
  # which we cannot assume matches the watchdog's cwd.
  find -H "$PROJECTS" -maxdepth 2 -name "$1.jsonl" -type f 2>/dev/null | head -1
}

tx_size() { stat -f %z "$1" 2>/dev/null || echo 0; }

# Emit only transcript records appended after <offset>. If the file shrank (rotation/truncation)
# fall back to the whole file — the nonce is unique, so re-scanning cannot produce a false positive.
tx_new() {
  local f="$1" off="$2" size; size="$(tx_size "$f")"
  (( size < off )) && off=0
  tail -c "+$(( off + 1 ))" "$f" 2>/dev/null
}

# The text of every record that is INPUT the session received, one per record; everything else
# yields nothing. Only two shapes qualify:
#   - a user record that is neither meta nor a compaction summary. The summary is written BY the
#     session and quotes what it remembers, including our nonce, bare, because the arm command
#     printed it. Letting it vote read "nonce present, body missing" as TRUNCATED on every poll, and
#     the engine re-typed the continuation five times into a busy session (2026-09-24).
#   - a queued_command attachment: what a message typed while the session is MID-TURN becomes. It
#     never appears as a user record, so without it a busy session could never confirm.
DELIVERED_JQ='def text: if type=="array" then (map(.text? // "") | join(" ")) else tostring end;
  def delivered:
    if .type=="user" and (.isMeta != true) and (.isCompactSummary != true) then (.message.content // "") | text
    elif .type=="attachment" and .attachment.type=="queued_command" then (.attachment.prompt // "") | text
    else empty end;'

# A delivered record (see DELIVERED_JQ) whose text contains <needle>.
# NOTE: `jq -e` derives its exit status from the LAST value it emitted, not from "any value was
# true". Asking jq for a boolean per record therefore reports the verdict of the final record only —
# which made this return false whenever the nonce was not in the very last message, causing endless
# re-injection. So jq only EXTRACTS text and grep decides, because grep -q is genuinely any-match.
# WHY EVERY grep -q PIPELINE BELOW RUNS IN A `set +o pipefail` SUBSHELL:
# grep -q stops reading at the first match, which closes the pipe and kills the upstream jq with
# SIGPIPE (141). Under `set -o pipefail` the pipeline then reports 141 even though grep exited 0 —
# so a genuine MATCH is reported as NO MATCH. That is the same failure class as the old `jq -e`
# any-match bug: a false negative here makes the watchdog re-inject a prompt that already landed,
# forever. This engine does not set pipefail, but any sourcing caller may, and one did: the test
# suite. Neutralising it locally makes the oracles give the same answer in every shell.
saw_user_text() {
  local f="$1" off="$2" needle="$3"
  ( set +o pipefail
    tx_new "$f" "$off" \
      | jq -r "$DELIVERED_JQ delivered" 2>/dev/null \
      | grep -qF -- "$needle" )
}

saw_compact_summary() {
  tx_new "$1" "$2" | jq -e 'select(.isCompactSummary == true)' >/dev/null 2>&1
}

# /compact can legitimately refuse ("Not enough messages to compact.") and write NO summary record.
# Treating that as failure would hang forever, so it counts as a completed compaction.
# A compaction that ERRORS writes to stderr and produces no summary record. Verified shape:
#   {"type":"system","subtype":"local_command",
#    "content":"<local-command-stderr>Error during compaction: ...</local-command-stderr>"}
# Without this the watchdog waits out the whole COMPACT_TIMEOUT (900s) on an already-dead compaction.
saw_compact_error() {
  ( set +o pipefail
    tx_new "$1" "$2" \
      | jq -r 'select(.type=="system" and .subtype=="local_command") | (.content // "") | tostring' 2>/dev/null \
      | grep -qiE 'Error during compaction|Compaction failed|failed to compact' )
}

saw_compact_declined() {
  # same any-match reasoning as saw_user_text: extract with jq, decide with grep
  ( set +o pipefail
    tx_new "$1" "$2" \
      | jq -r 'select(.type=="system" and .subtype=="local_command") | (.content // "") | tostring' 2>/dev/null \
      | grep -qiE 'Not enough messages to compact|No conversation to compact|Nothing to compact' )
}

# A human interrupting a running compaction is a decision, not a failure. Verified shape:
#   {"type":"system","subtype":"local_command","content":"<local-command-stdout>Compaction canceled.</local-command-stdout>"}
# It matched none of the other outcomes, so the watchdog waited out COMPACT_TIMEOUT and then told the
# session to resume as if nothing had happened (2026-09-23).
saw_compact_canceled() {
  ( set +o pipefail
    tx_new "$1" "$2" \
      | jq -r 'select(.type=="system" and .subtype=="local_command") | (.content // "") | tostring' 2>/dev/null \
      | grep -qiE 'Compaction cancell?ed' )
}

# An active /goal whose condition is unmet re-opens the turn every time it tries to end, so a /compact
# queued behind that turn never runs. Claude Code records each such block in the transcript. Verified
# shape (2.1.284), from a session whose last 4 self-compacts all ended compact-accepted-not-run:
#   {"type":"attachment","attachment":{"type":"goal_status","met":false,"condition":"..."}}
# A transcript record, not the "/goal active" footer: chrome is exactly what this engine never trusts.
saw_goal_blocking() {
  ( set +o pipefail
    tx_new "$1" "$2" \
      | jq -r 'select(.type=="attachment" and .attachment.type=="goal_status" and .attachment.met==false) | "BLOCKED"' 2>/dev/null \
      | grep -q BLOCKED )
}

saw_assistant_after() {                   # ANY assistant record past the cursor
  tx_new "$1" "$2" | jq -e 'select(.type=="assistant")' >/dev/null 2>&1
}

# The session actually started working ON OUR PROMPT: an assistant record POSITIONED AFTER the user
# record that carries our nonce.
#
# WHY THE PLAIN saw_assistant_after IS NOT ENOUGH, and why this was a blocker: finish() gated on
# `saw_assistant_after "$f" "$off"` where $off is the ARM-TIME transcript size. The arming session
# always writes its own closing assistant message a few seconds after the arm command returns, so
# an assistant record sat past $off before the watchdog had injected anything at all. The gate
# could therefore never fail. Proof from five real runs: every TERMINAL line reported
# "session=WORKING (3s)" -- 3s is POLL, the very first poll -- including a cycle whose compaction
# alone took 159s. So the ONE check that separates "the session resumed work" from "the prompt was
# accepted and then the session sat idle on a rate-limit screen" was decorative, and a genuine
# stall would have been logged as WORKING with no notify and no flash.
#
# Anchoring on the nonce also beats the obvious cheap fix (re-read tx_size after submitting): a
# session that was still mid-turn when our prompt queued would emit ITS assistant records after
# such a cursor, which is the same false pass in a smaller window.
saw_assistant_after_text() {
  local f="$1" off="$2" needle="$3"
  ( set +o pipefail
    tx_new "$f" "$off" \
      | jq -r --arg n "$needle" "$DELIVERED_JQ"'
          if .type=="assistant" then "ASSIST"
          elif ([delivered | contains($n)] | any) then "NONCE"
          else empty end' 2>/dev/null \
      | awk '/^NONCE$/{seen=1; next} seen && /^ASSIST$/{found=1; exit} END{exit !found}' )
}

# Ground-truth liveness. The claude_code status pill is NOT a liveness signal: it has two
# independent writers with different vocabularies, and it can drop or go stale while the session is
# perfectly alive — that is exactly what produced the false "pane-lost" at 05:13:17Z, when the pane
# was merely showing a rate-limit dialog. A pid either exists or it does not.
# ponytail: bare pid check, no start-time guard. Pid reuse inside one cycle's ~30min window would
# need the OS to wrap the whole pid space; add a pidStartSeconds comparison if that ever bites.
pid_alive() { [[ -n "$1" ]] && ps -p "$1" >/dev/null 2>&1; }

# The cmux status TAG does not reliably cover every live session (this very session runs fine with no
# tag at all). The hook registry does, and it is keyed by session id rather than surface, so prefer
# it and treat the tag as a secondary source.
session_pid() {
  [[ -f "$REGISTRY" ]] || return 1
  jq -r --arg id "$1" '.sessions[$id].pid // empty' "$REGISTRY" 2>/dev/null
}

# Ground truth for OUR OWN session: arm always runs as a descendant of the claude process it is
# cycling, so walk up the parent chain. Beats both other sources — the cmux tag may be missing
# entirely, and the hook registry keeps the pre-resume pid after a restart (observed: registry said
# 25403, long dead, while the live process was 88368).
own_claude_pid() {
  local p="$PPID" comm depth=0
  while [[ -n "$p" && "$p" != "1" && $depth -lt 12 ]]; do
    comm="$(ps -p "$p" -o comm= 2>/dev/null)"
    case "$comm" in *claude*) printf '%s' "$p"; return 0 ;; esac
    p="$(ps -p "$p" -o ppid= 2>/dev/null | tr -d ' ')"
    depth=$(( depth + 1 ))
  done
  return 1
}

# Pick the first source that yields a pid that is ACTUALLY RUNNING. Storing a stale pid would make
# the liveness guard fire immediately and declare a healthy session dead — the same false-positive
# class we are fixing, just arriving from the other direction.
resolve_armed_pid() {
  local surf="$1" sid="$2" c
  for c in "$( [[ "$surf" == "${CMUX_SURFACE_ID:-}" ]] && own_claude_pid )" \
           "$(session_pid "$sid")" \
           "$(surface_pid "$surf")"; do
    [[ -n "$c" ]] && pid_alive "$c" && { printf '%s' "$c"; return 0; }
  done
  return 1   # no trustworthy pid: caller must skip the liveness guard rather than invent one
}

surface_has_claude() {                    # is this surface still hosting a claude_code session?
  cmuxr top --all --processes --json 2>/dev/null | jq -e --arg s "$1" '
    [.. | objects | select(.kind=="tag" and .key=="claude_code")]
    | map({sid: ([.. | objects | select(has("cmux_surface_id")) | .cmux_surface_id] | map(select(.!=null)) | first)})
    | any(.sid == $s)
  ' >/dev/null 2>&1
}

surface_pid() {
  cmuxr top --all --processes --json 2>/dev/null | jq -r --arg s "$1" '
    [.. | objects | select(.kind=="tag" and .key=="claude_code")]
    | map({pid: .pid, sid: ([.. | objects | select(has("cmux_surface_id")) | .cmux_surface_id] | map(select(.!=null)) | first)})
    | map(select(.sid == $s)) | .[0].pid // empty
  ' 2>/dev/null
}

# ---- input injection ---------------------------------------------------------------------------
# Clear the input box, and report what an EMPTY box looks like on this pane RIGHT NOW.
# VERIFIED: ctrl+u / ctrl+w / escape do NOT clear Claude Code's input box — text accumulates. Only
# backspace works. Stale text would turn "/compact" into "JUNK/compact", so this runs before every
# submit. Backspace on an empty box is a harmless no-op.
#
# It returns a BASELINE rather than a yes/no, because absolute emptiness is NOT observable. Claude
# Code paints placeholder chrome into an empty box, and that chrome changes with state: one live run
# read a lone space back, another read back "Press up to edit queued messages" — the hint shown once
# messages are queued. Judging emptiness by content therefore reads SUCCESS as FAILURE: our Enter
# queues a message, the queue paints the hint, and the hint looks like text we failed to submit.
# That one misreading put 2 duplicate /compacts and 4 duplicate continuation prompts into a single
# cycle, and reported "never consumed" for a compaction that had already succeeded.
#
# So never ask "is it empty". Backspace until the marker line STOPS CHANGING, and hand that stable
# value back. Whatever an empty box paints is inside the baseline, so it cancels out of every
# comparison made against it.
clear_input() {
  local surf="$1" own="${2:-}" round prev cur i batch="$CLEAR_BATCH"
  # Backspace only what is provably ours. An empty box needs none; an operator draft gets none.
  case "$(box_class "$surf" "$own")" in
    EMPTY) box_significant "$surf"; return $? ;;
    OURS)  (( ${#own} + 8 < batch )) && batch=$(( ${#own} + 8 )) ;;
    DRAFT) log "WARN input box holds text this engine did not type; refusing to erase it: [$(box_state "$surf")]"; return 3 ;;
    *)     log "WARN clear_input cannot see the input box (or its bottom border); refusing to report it clear"; return 1 ;;
  esac
  prev="$(box_significant "$surf")" || {
    log "WARN clear_input cannot see the input box; refusing to report it clear"; return 1; }
  for round in 1 2 3 4 5 6; do
    for (( i = 0; i < batch; i++ )); do "$CMUX_BIN" send-key --surface "$surf" backspace >/dev/null 2>&1; done
    sleep 1
    cur="$(box_significant "$surf")" || {
      log "WARN clear_input lost sight of the input box mid-clear"; return 1; }
    if [[ "$cur" == "$prev" ]]; then printf '%s' "$cur"; return 0; fi
    prev="$cur"
  done
  log "WARN input box still changing after $(( 6 * batch )) backspaces; marker line held [$(box_state "$surf")]"
  return 1
}

# Collapse a prompt to ONE line before sending it.
#
# This is the single most important rule for injecting into a Claude Code TUI: `cmux send` delivers
# an embedded newline as an ENTER, so a multi-line prompt SELF-SUBMITS LINE BY LINE. Verified with
# no Enter pressed at all: a 12-line paste arrived as three separate messages while the remaining
# lines sat in the box. That is what truncated a continuation prompt to its first line, and what
# then interleaved fragments of successive retries into one corrupt message.
#
# A shell pane behaves the OPPOSITE way -- there newlines are literal text -- so testing injection
# against a shell proves nothing about a Claude pane. Do not generalise between them.
flatten_prompt() {
  printf '%s' "$1" | tr '\n\r' '  ' | tr -s ' '
}

# Current contents of the input line (empty string when the box is empty).
# One read of the box, answering BOTH questions a caller needs: can I see the box at all, and what
# is on its marker line. Those collapsed into the empty string before, and they need opposite
# responses - "wait" versus "the box is ready and clear".
#
# MEASURED: a 4403-char continuation prompt rendered a box 32 lines tall, which pushed the marker
# clean out of the old 30-line read window. grep found nothing, input_line returned "", and submit()
# reported "typed text never appeared in the input box" for a prompt sitting right there in the box -
# then returned BEFORE pressing Enter, which is exactly how prompts ended up hanging unsent. The same
# blindness made wait_for_input_box declare "no input box after 420s" for a box that existed all
# along. read-screen returns min(requested, available), so asking for more lines costs nothing.
box_raw() {                               # prints the marker line verbatim; rc 1 if not visible
  local raw
  raw="$( ( set +o pipefail
    screen_read "$1" "$BOX_LINES" 2>/dev/null | grep -E '^❯' | tail -1 ) )"
  [[ -z "$raw" ]] && return 1
  printf '%s' "$raw"
  return 0
}
# An "empty" box is NOT reliably an empty string. A live run read a lone space back from an empty
# box, which made box_empty false, made clear_input refuse to proceed, and failed all 8 injection
# attempts with nothing delivered - a stricter check turned a harmless rendering artifact into total
# failure. So emptiness is judged on VISIBLE ASCII only: spaces, cursor cells and non-ASCII padding
# do not count as content. Our own injected text always contains the ASCII nonce, so it is always
# significant. A payload of nothing but non-ASCII would read as empty here; the post-Enter check
# still catches that, and no prompt this engine sends looks like that.
box_significant() {
  local raw
  raw="$(box_raw "$1")" || return 1
  printf '%s' "$raw" | LC_ALL=C tr -cd '\41-\176' | sed 's/^❯*//'
}
box_state() {                             # printable content, for logs
  local raw
  raw="$(box_raw "$1")" || return 1
  printf '%s' "$raw" | LC_ALL=C tr -cd '\11\40-\176' | sed 's/^❯*[[:space:]]*//; s/[[:space:]]*$//'
}
input_line()   { box_state "$1"; }
box_visible()  { box_raw "$1" >/dev/null 2>&1; }
box_empty()    { local c; c="$(box_significant "$1")" || return 1; [[ -z "$c" ]]; }
box_has_text() { local c; c="$(box_significant "$1")" || return 1; [[ -n "$c" ]]; }

# ---- operator drafts ---------------------------------------------------------------------------
# The operator may be typing in the same box. Verified live (2.1.287, scratch pane, 2026-10-01):
# backspace-clearing erases their draft; send-now SUBMITS whatever is in the box before flushing the
# queue; and a draft left alone survives a queued /compact intact. So the engine never erases or
# submits text it did not type, and that needs the WHOLE box, not just the marker line: a wrapped or
# multi-line draft continues on indented rows down to the bottom border (measured).
#
# Text Claude Code paints into an EMPTY box (it gates these on an empty input value). Whole-box exact
# matches only; anything else counts as a draft. A new wording in a future release therefore reads
# as a draft, which fails safe: the engine waits instead of erasing or pressing.
EMPTY_HINT_RE='^(Press up to edit queued messages|Press up to edit queued messages, Enter to send them immediately|Press up to select a queued message to edit, or Enter to send them now|Try ".*")$'

box_text() {                              # whole box on one line; rc 1 unless marker AND border seen
  local region
  region="$(screen_read "$1" "$BOX_LINES" 2>/dev/null | awk '
    /^❯/       { buf = substr($0, length("❯") + 1); on = 1; closed = 0; next }
    on && /^─/ { on = 0; closed = 1; next }
    on         { buf = buf " " $0 }
    END        { if (!closed) exit 1; print buf }')" || return 1
  printf '%s' "$region" | LC_ALL=C sed $'s/\xc2\xa0/ /g' | tr -s ' \t' '  ' | sed 's/^ //; s/ $//'
}

# EMPTY, OURS (a leading part of <own>, i.e. residue of the engine's own typing), DRAFT, or UNKNOWN
# (box not fully visible). Only EMPTY and OURS may ever be cleared, and only EMPTY may be pressed on.
box_class() {
  local t own_v t_v
  t="$(box_text "$1")" || { echo UNKNOWN; return 0; }
  if [[ -z "$t" || "$t" =~ $EMPTY_HINT_RE ]]; then echo EMPTY; return 0; fi
  own_v="$(printf '%s' "${2:-}" | LC_ALL=C tr -cd '\41-\176')"
  t_v="$(printf '%s' "$t" | LC_ALL=C tr -cd '\41-\176')"
  if [[ -n "$own_v" && -n "$t_v" && "$own_v" == "$t_v"* ]]; then echo OURS; return 0; fi
  echo DRAFT
}

# Seconds since the last keyboard/mouse input. /usr/sbin is not on the watchdog's PATH.
hid_idle_secs() { /usr/sbin/ioreg -c IOHIDSystem -d 4 2>/dev/null | awk '/HIDIdleTime/ { print int($NF / 1000000000); exit }'; }
operator_idle() { local s; s="$(hid_idle_secs)"; [[ "$s" =~ ^[0-9]+$ ]] && (( s >= SENDNOW_IDLE_SECS )); }

# Never type into a box holding the operator's draft: our text would merge with theirs, and clearing
# would erase it. Wait for them to send or clear it - bounded, announced, never by erasing.
# rc 0 = box is empty or holds only our own residue; rc 4 = their draft outlasted DRAFT_WAIT_SECS.
wait_box_free() {
  local surf="$1" own="$2" waited=0 cls told=0
  while :; do
    cls="$(box_class "$surf" "$own")"
    [[ "$cls" == EMPTY || "$cls" == OURS ]] && return 0
    if (( told == 0 )); then
      told=1
      log "input box holds text this engine did not type ($cls: [$(box_state "$surf")]); waiting up to ${DRAFT_WAIT_SECS}s for it to be sent or cleared - it will not be erased"
      cmuxr notify $WS_ARG --title "self-cycle is waiting" --surface "$surf" \
        --body "Your draft is in the input box. Send or clear it and self-cycle will continue; it will not erase it." >/dev/null 2>&1
    fi
    (( waited >= DRAFT_WAIT_SECS )) && return 4
    sleep "$POLL"; waited=$(( waited + POLL ))
  done
}

# What the pane actually shows, as ONE short log-safe line.
#
# This exists because of a failure we can no longer diagnose. A refresh logged "typed text never
# appeared in the input box" eight times over four minutes and delivered nothing -- but it recorded
# only its VERDICT, never its OBSERVATION. Whether the pane was mid-restore, showing a dialog, on a
# rate-limit screen, or already dead is now unrecoverable, and those causes call for opposite fixes.
# A failure the log cannot explain is a defect in its own right, so every give-up path now says what
# it saw. Cheap: one read-screen we were about to do anyway, trimmed to a single line.
screen_excerpt() {
  # Strip to printable ASCII BEFORE cutting. `cut -c` counts bytes when the watchdog runs under
  # `env -i` with no locale, so it happily split a ─ (3 bytes) in half and wrote a broken sequence
  # into the log - after which `cat` and every UTF-8 tool refused the whole file with "stream did
  # not contain valid UTF-8". A diagnostic that makes the log unreadable is worse than no
  # diagnostic. Dropping the box-drawing runs also makes the excerpts easier to read.
  screen_read "$1" "${2:-8}" 2>&1 \
    | tr -d '\r' | tr '\n' '|' | tr -s ' |' ' |' | tr -cd '\11\40-\176' | cut -c1-320
}

# Does the pane render an input box AT ALL?
#
# input_line() returns the empty string for two completely different situations: an empty box, and
# no box at all. Anchoring on '^❯' with no leading whitespace keeps this specific to the input
# line -- a dialog's selected option is also marked with ❯, but indented.
input_box_ready() { box_visible "$1"; }

# Wait for that box to exist. Waiting is NOT an injection attempt.
#
# This is the failure this function exists to prevent: a session restoring a ~10 MB transcript
# takes MINUTES to render its input line. submit() typed into that void, could not find its own
# probe, and reported "pane not accepting input" -- spending a real attempt on what was only "not
# ready yet". A live /self-refresh burned its whole 8-attempt budget in four minutes that way and
# never delivered the continuation prompt at all.
#
# Dialogs are cleared while we wait: a trust prompt is exactly the state in which no input box
# exists, and it will not go away on its own.
wait_for_input_box() {
  local surf="$1" waited=0 round=0
  while (( waited < BOX_WAIT_SECS )); do
    if input_box_ready "$surf"; then
      (( waited > 0 )) && log "input box rendered after ${waited}s of waiting (not counted as an attempt)"
      return 0
    fi
    (( round % 10 == 0 )) && handle_dialogs "$surf"
    sleep "$POLL"; waited=$(( waited + POLL )); round=$(( round + 1 ))
  done
  log "WARN no input box after ${waited}s; screen was: $(screen_excerpt "$surf")"
  return 1
}

# Send text in small pieces instead of one big paste.
#
# MEASURED, not guessed: a single `cmux send` of 1622 chars into a Claude Code pane produced a box
# that rendered "M0000 M0020 M0040" ... "M1140" onward, with the middle 1100 chars elided and the
# footer offering "paste again to expand". A live continuation prompt of ~1726 chars was then
# submitted in exactly that shape - its first ~350 chars, a hole, and its last ~135 chars including
# the nonce - so 72% of the instruction was lost. The TUI collapses a large paste, and what gets
# submitted is the collapsed form.
#
# Both verification layers missed it, structurally: submit() checks a 24-char probe (the head) and
# submit_until_seen() checked the nonce (the tail). Head and tail were exactly the two parts that
# survived. read-screen cannot close that gap either, because the elision IS the rendering.
#
# So keep every send small enough that the TUI treats it as ordinary typing. Chunks accumulate in
# the box; only a newline would submit, and flatten_prompt has already removed those.
send_chunked() {
  # Assignments are split across lines on purpose: `local a="$2" n=${#a}` reads $a before the
  # declaration completes and aborts under `set -u`.
  local surf="$1" text="$2"
  local n i piece
  n=${#text}; i=0
  while (( i < n )); do
    piece="${text:$i:$SEND_CHUNK}"
    cmuxr send --surface "$surf" "$piece" >/dev/null 2>&1 || return 1
    i=$(( i + SEND_CHUNK ))
    (( i < n )) && sleep 1
  done
  return 0
}

# Type text and submit, verifying BOTH halves at the keystroke level.
#
# Why this is not just "send then press enter": a session that has just respawned is still
# replaying its restored conversation, and during that window the pane accepts the bracketed paste
# into its buffer but drops the Enter. The text then sits in the box forever. Transcript-level
# verification does eventually notice, but only after a whole wait window, and it cannot
# tell our Enter from a human pressing Enter to rescue us — which is exactly how a real refresh
# reported success for a keypress the operator had to make by hand.
#
# So: after typing, confirm the marker line CHANGED away from the cleared baseline (proves the pane
# is taking input at all); after Enter, confirm it changed away from what we typed (proves the
# submit registered). Both tests are relative, because neither "has text" nor "is empty" can be read
# off a box whose empty state carries placeholder chrome. A dropped Enter is caught in seconds and
# retried without retyping.
submit() {
  local surf="$1" raw="$2" text base typed cur
  text="$(flatten_prompt "$raw")"   # newlines would self-submit line by line
  local attempt

  # Never type into a pane with no input box: that is "not ready", not "not accepting input".
  # rc 2 tells submit_until_seen this is terminal, not worth another attempt.
  wait_for_input_box "$surf" || return 2
  # An operator draft is waited out, never typed over or erased. rc 4 is terminal for the caller.
  wait_box_free "$surf" "$text" || return 4

  # Typing on top of leftover text corrupts the payload, so clear first — and keep the baseline it
  # reports, since that is the only honest reference for "this box went back to empty".
  base="$(clear_input "$surf" "$text")" || {
    log "WARN could not clear the box before typing; marker line held [$(box_state "$surf")]; screen was: $(screen_excerpt "$surf" 4)"
    return 1
  }
  send_chunked "$surf" "$text" || return 1

  # Verify POSITIVELY: the box must START with our payload's opening characters.
  #
  # "It changed from the baseline" is too weak in both directions. Residue that survived clearing
  # sits AHEAD of our text, so the box changed but holds "JUNK/compact" — and clear_input cannot
  # detect that residue, because the marker line is the box's FIRST line while backspace deletes
  # from the TAIL, so deleting from a multi-line box can leave that line byte-identical. Checking a
  # prefix here catches the residue at the only moment that matters: before Enter. It also refuses
  # a chrome repaint that merely differs from the baseline.
  #
  # This is safe ONLY because the pointer design caps what we ever type: "/compact" or a ~290-char
  # fixed-shape pointer. Both fit the box without scrolling, so the opening characters are on the
  # marker line. A payload long enough to scroll the box would move them off it — that is why the
  # engine never types the prompt itself.
  local probe
  probe="$(printf '%s' "$text" | LC_ALL=C tr -cd '\41-\176' | cut -c1-24)"
  [[ -n "$probe" ]] || {
    log "WARN payload has no visible ASCII to verify against; refusing to inject blind"
    return 1
  }
  local settle=$(( ${#text} / 400 + 1 )); (( settle > 6 )) && settle=6
  typed=""
  for attempt in 1 2 3 4 5 6; do
    sleep "$settle"
    # An unreadable box is NOT an empty one. Folding the two together let the gate pass with
    # nothing on screen and then fired five blind Enters — at a tool-permission dialog whose
    # selected option is "1. Yes", which is the one thing this engine must never auto-approve.
    cur="$(box_significant "$surf")" || {
      log "WARN lost sight of the input box while typing; refusing to press Enter blind"
      return 1
    }
    [[ "$cur" == "$probe"* ]] && { typed="$cur"; break; }
    (( attempt == 6 )) && {
      if [[ "$cur" != "$base" ]]; then
        log "WARN box holds something other than our payload (residue ahead of it?); marker line [$(box_state "$surf")]; screen was: $(screen_excerpt "$surf" 4)"
      else
        log "WARN box unchanged after typing ${#text} chars; marker line still [$(box_state "$surf")]; screen was: $(screen_excerpt "$surf" 4)"
      fi
      return 1
    }
  done

  # Press Enter until our payload is GONE from the box. Re-pressing is safe: once the first Enter
  # lands the payload is no longer there and we stop without sending a stray key. The test is the
  # ABSENCE of our own probe, not "is empty" — a submit that queues a message repaints the box with
  # a queued-messages hint, and demanding emptiness scored that as five dropped Enters. Nor is it
  # "changed from what we typed": any unrelated repaint satisfies that, which would report a
  # successful submit for a payload still sitting in the box and then wait out the whole
  # processing budget on it.
  for attempt in 1 2 3 4 5; do
    cmuxr send-key --surface "$surf" enter >/dev/null 2>&1 || return 1
    sleep 2
    cur="$(box_significant "$surf")" || {
      log "WARN lost sight of the input box after Enter; not pressing again"
      return 1
    }
    [[ "$cur" != *"$probe"* ]] && return 0
    log "WARN Enter did not clear the box (attempt $attempt/5); text still in it, re-pressing"
  done
  log "WARN box still holds the typed text after 5 Enter presses; marker line held [$(box_state "$surf")]; screen was: $(screen_excerpt "$surf" 4)"
  return 1
}

# Inject <text> and keep re-injecting until the transcript proves it was consumed.
# This is the heart of the design: no readiness detection, just proof-or-retry.
# <needle> is the cheap tail marker; <whole> (optional) is the ENTIRE flattened payload that must
# be present for delivery to count. Without <whole>, a paste the TUI collapsed to head+tail passes,
# because the nonce rides on the tail - which is exactly how a 72%-truncated prompt was logged as
# "OK continuation-prompt consumed (attempt 1, 3s)".
# The compact phase's real goal is the EFFECT, not our keystrokes. Watching only for the "/compact"
# command record makes the command text a proxy for compaction, and a proxy can fail on its own:
# a Claude Code release that formats the local-command record differently, or marks it isMeta, would
# leave the engine waiting out its whole budget and reporting failure for a compaction that actually
# SUCCEEDED. The effect is directly observable, so observe it.
compact_effect_seen() {
  local f="$1" off="$2"
  saw_compact_summary  "$f" "$off" && return 0
  saw_compact_declined "$f" "$off" && return 0
  saw_compact_error    "$f" "$off" && return 0
  saw_compact_canceled "$f" "$off" && return 0
  return 1
}


# Force the input queue to run NOW. Claude Code queues anything submitted mid-turn until the turn
# ends, and two things keep a turn from ending: long tool/subagent work, and an unmet /goal whose
# stop-hook re-opens the turn every time it tries to end. A /compact queued behind either never runs.
# 2.1.284 binds send-now to BOTH ctrl+enter and the chord ctrl+x ctrl+s ("chat:sendNow"); it sends the
# queue immediately and moves running tools to the background instead of cancelling the turn.
# Nothing is typed, but send-now SUBMITS whatever is in the box first, so the caller presses only on a
# provably EMPTY box with the operator hands-off (see the gate in submit_until_seen).
send_now() {
  local surf="$1"
  # Measured in a scratch pane: cmux sends ctrl+enter as a distinct sequence in both keyboard modes
  # Claude Code may request (kitty \e[13;5u, modifyOtherKeys \e[27;5;13~), but under the kitty
  # protocol it emits NO bytes for ctrl+x / ctrl+s. So the chord is only a fallback for a failed send.
  cmuxr send-key --surface "$surf" ctrl+enter >/dev/null 2>&1 && return 0
  log "WARN cmux could not send ctrl+enter; using the ctrl+x ctrl+s chord instead"
  cmuxr send-key --surface "$surf" ctrl+x >/dev/null 2>&1 \
    && cmuxr send-key --surface "$surf" ctrl+s >/dev/null 2>&1
}

submit_until_seen() {
  local surf="$1" f="$2" off="$3" text="$4" needle="$5" label="$6" whole="${7:-}" alt="${8:-}" force="${9:-}"
  local attempt rc waited resend next_note sent=0 sub_off pressed=0 next_press=0 why gate last_gate=""
  for (( attempt = 1; attempt <= SEND_ATTEMPTS; attempt++ )); do
    handle_dialogs "$surf"
    # If submit() could not even get the text in and submitted, there is nothing to wait for.
    # Retry promptly instead of burning a whole wait window on a keystroke we know never landed —
    # this is what made a dropped Enter cost 45s of dead time on a restarted pane.
    submit "$surf" "$text"; rc=$?
    (( rc == 0 )) && sent=$(( sent + 1 ))
    if (( rc == 2 )); then
      # BOX_WAIT_SECS of polling already proved this pane renders no input box. Further attempts
      # would each re-wait the same budget and hit the hard deadline, which skips the notify path.
      log "FAIL $label cannot be injected: no input box after ${BOX_WAIT_SECS}s"
      return 1
    fi
    if (( rc == 4 )); then
      log "FAIL $label not injected: the operator's draft stayed in the input box for ${DRAFT_WAIT_SECS}s, and it is never typed over or erased"
      return 1
    fi
    if (( rc != 0 )); then
      # submit() judges its OWN keystrokes, and it can be wrong about them. Before retyping — which
      # delivers a SECOND copy — ask the honest oracles whether the payload already landed. A cycle
      # once read the queued-messages placeholder as unsent text and duplicated both the /compact
      # and the continuation prompt this way, while insisting nothing had been delivered.
      if [[ -n "$alt" ]] && "$alt" "$f" "$off"; then
        log "OK $label took effect even though submit reported failure (attempt $attempt); not re-injecting"
        return 0
      fi
      # Only the continuation prompt carries a needle unique to this cycle. The compact phase's is
      # the literal "/compact", which any operator message after the offset could contain — and
      # tx_new rescans the WHOLE file when the transcript shrank. Trusting it here would report
      # "already landed" for a command we never delivered. Whenever an effect oracle exists it is
      # strictly better evidence, so skip the needle entirely in that case. And a TRUNCATED arrival
      # is not an arrival: apply the same whole-payload test the wait loop uses.
      if [[ -z "$alt" ]] && saw_user_text "$f" "$off" "$needle" \
         && { [[ -z "$whole" ]] || saw_user_text "$f" "$off" "$whole"; }; then
        log "OK $label already landed even though submit reported failure (attempt $attempt); not re-injecting"
        return 0
      fi
      log "WARN $label injection did not register on attempt $attempt/$SEND_ATTEMPTS; retrying shortly"
      sleep "$POLL"
      continue
    fi

    # submit() returned 0, which means it SAW our text in the box and then saw the box empty after
    # Enter. That is proof the text left the box, so retyping it now would submit a SECOND copy.
    # An absent transcript record does NOT mean the injection failed; it means "not processed yet",
    # and there are two ordinary reasons for it:
    #   - the session is mid-turn (subagents running), and Claude Code does not write a queued
    #     message to the transcript until the current turn ends;
    #   - a human cleared the box, which is a REFUSAL, not a delivery failure.
    # Retyping on that silence is what put SEVEN /compact commands into one busy session,
    # each one a fresh context-destroying command the operator had to delete by hand. So wait out
    # the whole processing budget instead. Only a TRUNCATED arrival earns a resend, because that is
    # a positive observation that the payload on disk is wrong rather than an absence of evidence.
    waited=0; resend=0; next_note="$PROCESS_NOTE_SECS"
    # Goal evidence counts only from HERE on: a goal_status written before our payload was queued
    # says nothing about whether the payload is stuck.
    sub_off="$(tx_size "$f")"
    while (( waited < PROCESS_WAIT_SECS )); do
      sleep "$POLL"; waited=$(( waited + POLL ))
      # The effect counts as success even if the command record never matched.
      if [[ -n "$alt" ]] && "$alt" "$f" "$off"; then
        log "OK $label took effect (observed directly, attempt $attempt, ${waited}s)"
        return 0
      fi
      # Proven queued (it left the box) and not yet run. Force the queue through instead of waiting
      # out a turn that an unmet /goal may never let end. Presses are spaced SENDNOW_AFTER_SECS apart
      # so each one gets a fair chance to take effect before the next.
      if [[ -n "$force" ]] && (( pressed < SENDNOW_MAX && waited >= next_press )); then
        why=""
        if saw_goal_blocking "$f" "$sub_off"; then why="an unmet /goal re-opened the turn"
        elif (( waited >= SENDNOW_AFTER_SECS )); then why="queued ${waited}s behind a turn that has not ended"; fi
        if [[ -n "$why" ]]; then
          # send-now SUBMITS whatever is in the box, so press only on a provably EMPTY box (our own
          # residue would be a second /compact) with the operator hands-off, re-reading the box last
          # to narrow the read-to-press race. A deferred press is not counted; it is retried next poll.
          gate=""
          [[ "$(box_class "$surf")" == EMPTY ]] || gate="the input box is not provably empty, and send-now would submit what is in it"
          [[ -z "$gate" ]] && ! operator_idle && gate="keyboard or mouse used within the last ${SENDNOW_IDLE_SECS}s"
          [[ -z "$gate" && "$(box_class "$surf")" != EMPTY ]] && gate="the input box changed just before the press"
          if [[ -n "$gate" ]]; then
            [[ "$gate" != "$last_gate" ]] && log "$label is blocked ($why) but send-now is deferred: $gate (not counted as a press)"
            last_gate="$gate"
          else
            last_gate=""
            pressed=$(( pressed + 1 )); next_press=$(( waited + SENDNOW_AFTER_SECS ))
            log "$label is blocked ($why); forcing the queue with send-now (press $pressed/$SENDNOW_MAX)"
            send_now "$surf" || log "WARN send-now press $pressed could not be delivered to the pane"
          fi
        fi
      fi
      if saw_user_text "$f" "$off" "$needle"; then
        # The nonce landed. Did ALL of it land? Any-match over the window, so once a complete copy
        # arrives this passes even though the truncated copy is still on disk ahead of it.
        if [[ -n "$whole" ]] && ! saw_user_text "$f" "$off" "$whole"; then
          log "WARN $label arrived TRUNCATED (nonce present, body incomplete) on attempt $attempt/$SEND_ATTEMPTS; re-injecting"
          resend=1; break
        fi
        log "OK $label consumed (attempt $attempt, ${waited}s)"
        return 0
      fi
      if (( waited >= next_note )); then
        log "$label still not run ${waited}s after it was submitted; total copies sent so far: $sent (no new injection this round). Session is mid-turn or the box was cleared by hand."
        next_note=$(( next_note + PROCESS_NOTE_SECS ))
      fi
      handle_dialogs "$surf"
    done
    (( resend )) && continue
    log "FAIL $label was submitted but never processed within ${PROCESS_WAIT_SECS}s; NOT re-injecting (a second copy would run it twice); screen was: $(screen_excerpt "$surf")"
    return 3
  done
  log "FAIL $label never consumed after $SEND_ATTEMPTS attempts"
  return 1
}

# Next's `terminal send` owns the composer transaction (paste + Enter), so there
# is no valid independent keypress to retry.  A nonzero result is a refusal, while
# a successful send is waited on exactly once; retrying either case can duplicate
# a /compact or continuation.  This is intentionally a different contract from
# Classic's unreliable raw key transport above.
next_submit_once() {
  local term="$1" f="$2" off="$3" text="$4" needle="$5" label="$6" whole="${7:-}" alt="${8:-}"
  local out rc waited=0 next_note="$PROCESS_NOTE_SECS"
  out="$("$CMUX_BIN" terminal "$term" send --text "$text" --wait none 2>&1)"; rc=$?
  if (( rc != 0 )); then
    log "FAIL Next $label was refused (rc=$rc): $(printf '%s' "$out" | tr '\n\r' ' ' | cut -c1-240)"
    return 1
  fi
  while (( waited < PROCESS_WAIT_SECS )); do
    sleep "$POLL"; waited=$(( waited + POLL ))
    if [[ -n "$alt" ]] && "$alt" "$f" "$off"; then
      log "OK Next $label took effect (observed directly, ${waited}s)"
      return 0
    fi
    if [[ -z "$alt" ]] && saw_user_text "$f" "$off" "$needle" \
       && { [[ -z "$whole" ]] || saw_user_text "$f" "$off" "$whole"; }; then
      log "OK Next $label consumed (${waited}s)"
      return 0
    fi
    if (( waited >= next_note )); then
      log "Next $label accepted but not yet processed (${waited}s); waiting without re-sending"
      next_note=$(( next_note + PROCESS_NOTE_SECS ))
    fi
  done
  log "FAIL Next $label was accepted but never processed within ${PROCESS_WAIT_SECS}s; NOT re-sending"
  return 3
}

# Deterministically answer the small set of known, safe blocking dialogs. We do NOT blanket-press
# Enter: a tool-permission prompt must never be auto-approved by a refresh watchdog.
#
# The trust dialog needs special care. Its option ORDER AND DEFAULT VARY between releases — observed
# both "❯ 1. Yes, I trust this folder / 2. No, exit" and "❯ No, exit / Yes, I trust this folder".
# Pressing Enter on whatever happens to be highlighted can therefore EXIT the session. So we move
# the selection onto the affirmative line, confirm it is selected, and only then press Enter. If we
# cannot get it there, we refuse to guess and notify instead.
handle_dialogs() {
  local surf="$1" screen i sel
  screen="$(screen_read "$surf" 40 2>/dev/null)"
  [[ -z "$screen" ]] && return 0

  if grep -qE 'trust this folder|trust the files in this folder' <<<"$screen"; then
    for i in 1 2 3 4; do
      sel="$(screen_read "$surf" 40 2>/dev/null | grep -E '^[[:space:]]*❯' | tail -1)"
      if grep -qiE 'trust this folder|trust the files' <<<"$sel"; then
        log "dialog: trust prompt, affirmative option confirmed selected; accepting"
        cmuxr send-key --surface "$surf" enter >/dev/null 2>&1
        sleep 2
        return 0
      fi
      cmuxr send-key --surface "$surf" down >/dev/null 2>&1
      sleep 1
    done
    log "WARN trust dialog present but could not select the affirmative option; NOT guessing"
    notify_fail "$surf" "self-cycle: a folder-trust dialog is blocking this pane and could not be answered safely. Please answer it."
    return 1
  fi

  # "Resume from summary?" defaults to the recommended option, so Enter is safe here.
  if grep -q 'Resume from summary' <<<"$screen"; then
    log "dialog: answering Resume-from-summary with enter"
    cmuxr send-key --surface "$surf" enter >/dev/null 2>&1
    sleep 2
  fi
}

# ---- phases ------------------------------------------------------------------------------------
do_compact() {
  local surf="$1" f="$2" off="$3" prompt="$4" nonce="$5" armed_pid="${6:-}" outcome="compacted"
  local src
  if [[ "$TRANSPORT" == "next" ]]; then
    next_submit_once "$NEXT_TERM" "$f" "$off" "/compact" "/compact" "compact-command" "" compact_effect_seen; src=$?
  else
    submit_until_seen "$surf" "$f" "$off" "/compact" "/compact" "compact-command" "" compact_effect_seen sendnow; src=$?
  fi
  if (( src != 0 )); then
    if (( src == 3 )); then
      # The box took it and emptied, but it never ran. Either it is queued behind the session's
      # current turn and will compact later on its own, or a human deleted it. Both mean the same
      # thing for us: do not send it again. Name the state so the log does not claim it was never
      # issued -- it was, and it may still fire.
      outcome="compact-accepted-not-run"
      log "WARN /compact was accepted by the input box but never ran; it may still be queued behind the running turn. Not sending it again."
    else
      outcome="compact-not-issued"
    fi
  else
    local waited=0 done=0 misses=0
    while (( waited < COMPACT_TIMEOUT )); do
      sleep "$POLL"; waited=$(( waited + POLL ))
      if saw_compact_summary "$f" "$off"; then
        log "compaction completed (${waited}s)"
        # Stamp it so a second arming a minute later can be refused rather than obeyed. A session
        # driven by a /goal loop will happily ask to compact again the moment it wakes from this
        # one, and each arming types another /compact into the pane.
        : > "$STATE/$(basename "$f" .jsonl).compacted" 2>/dev/null || true
        done=1; break
      fi
      if saw_compact_declined "$f" "$off"; then log "compaction declined by Claude Code (nothing to compact)"; outcome="declined"; done=1; break; fi
      if saw_compact_error "$f" "$off"; then log "compaction FAILED (Claude Code reported an error); continuing anyway"; outcome="compact-error"; done=1; break; fi
      if saw_compact_canceled "$f" "$off"; then log "compaction CANCELED by the operator; telling the session to wait instead of resuming"; outcome="compact-canceled"; done=1; break; fi
      # Compaction never restarts the process, so the pid captured at arm time must still be alive.
      # If we never got a pid (session not registered with cmux), we simply have no liveness signal —
      # skip the check rather than invent one. An unavailable signal must never abort a healthy run.
      if [[ -n "$armed_pid" ]]; then
        if pid_alive "$armed_pid"; then misses=0; else
          misses=$(( misses + 1 ))
          if (( misses >= 3 )); then log "WARN claude process $armed_pid is gone during compaction"; outcome="pane-lost"; done=1; break; fi
        fi
      fi
    done
    (( done == 0 )) && { log "WARN compaction did not finish within ${COMPACT_TIMEOUT}s"; outcome="compact-timeout"; }
  fi
  # G2: the continuation prompt is sent on EVERY path, including failures. A session must never be
  # left sitting idle with no instruction — that is the exact stall this skill exists to prevent.
  finish "$surf" "$f" "$off" "$prompt" "$nonce" "$outcome"
}

do_refresh() {
  local surf="$1" f="$2" off="$3" prompt="$4" nonce="$5" resume="$6"
  local oldpid; oldpid="$(surface_pid "$surf")"
  log "respawning surface $surf (old pid=${oldpid:-unknown})"
  local out rc attempt=1
  while :; do
    out="$("$CMUX_BIN" respawn-pane $WS_ARG --surface "$surf" --command "$(login_wrap "$resume")" 2>&1)"; rc=$?
    if [[ $rc -eq 0 ]]; then break; fi
    if grep -qi 'background agent' <<<"$out"; then
      log "FAIL surface hosts a background agent; respawn is impossible. Not retrying."
      notify_fail "$surf" "self-refresh aborted: this pane hosts a background agent and cannot be respawned."
      finish "$surf" "$f" "$off" "$prompt" "$nonce" "background-agent"
      return 1
    fi
    log "WARN respawn attempt $attempt failed: $out"
    (( attempt >= 3 )) && { notify_fail "$surf" "self-refresh: respawn-pane failed 3x: $out"; finish "$surf" "$f" "$off" "$prompt" "$nonce" "respawn-failed"; return 1; }
    attempt=$(( attempt + 1 )); sleep 5
  done

  # Wait for a NEW claude process on this surface (pid changed). Healing: if the pane fell back to a
  # bare shell, re-issue the respawn rather than waiting out the clock.
  # If cmux exposes no claude_code tag for this surface at all (hook integration absent or stale),
  # pid-change detection is simply unavailable. That must NOT cost us the full restart timeout:
  # injection is verified against the transcript anyway, and keystrokes sent to a not-yet-ready TUI
  # are harmless no-ops that the retry loop absorbs. So shorten the wait and proceed to injection.
  local budget="$RESTART_TIMEOUT"
  [[ -z "$oldpid" ]] && { budget=30; log "no claude_code tag for this surface; pid detection unavailable, using ${budget}s settle wait"; }
  local waited=0 newpid="" respawns=0
  while (( waited < budget )); do
    sleep "$POLL"; waited=$(( waited + POLL ))
    handle_dialogs "$surf"
    newpid="$(surface_pid "$surf")"
    if [[ -n "$newpid" && "$newpid" != "$oldpid" ]]; then log "new session registered pid=$newpid (${waited}s)"; break; fi
    newpid=""
    if [[ -n "$oldpid" ]] && (( waited % 45 == 0 )) && ! surface_has_claude "$surf" && (( respawns < 2 )); then
      respawns=$(( respawns + 1 ))
      log "healing: pane has no claude session at ${waited}s; re-respawning (attempt $respawns/2)"
      cmuxr respawn-pane $WS_ARG --surface "$surf" --command "$(login_wrap "$resume")" >/dev/null 2>&1
    fi
  done
  [[ -z "$newpid" ]] && log "no confirmed new pid within ${budget}s; proceeding to verified injection anyway"
  finish "$surf" "$f" "$off" "$prompt" "$nonce" "$([[ -n "$newpid" ]] && echo restarted || echo restart-unconfirmed)"
}

# Send the continuation prompt, prove it landed, and prove the session actually moved.
# WHY WE NEVER TYPE THE PROMPT ITSELF.
#
# Verification needs the ❯ marker on screen, and the input box grows with what is in it. Once the box
# is taller than the pane the marker is not drawn at all, and no read depth recovers it. The obvious
# response - predict how much text fits and refuse more - does not survive contact with reality: how
# many characters fit depends on the window's width AND height, the terminal font and its size, how
# word-wrap packs each line, and whether any of those changed between arming and injection. A
# threshold computed from a screen measurement is a guess wearing a measurement's clothes, and it is
# wrong in the dangerous direction whenever the pane gets smaller or the font gets bigger.
#
# So do not send a payload whose size can matter. The prompt is written to a FILE at arm time, and
# what gets typed is a short fixed-shape pointer to it - about 290 characters, which fits a one- or
# two-line box on any pane anyone would actually use. The box therefore never grows, the marker is
# always visible, and geometry stops being part of the contract. It also retires, for free, the paste
# collapse over ~1.6 KB, the head+tail truncation that collapse caused, and the need to verify a long
# payload arrived whole.
#
# The pointer stays useful even if the file read fails: it says to continue the outstanding work, so
# the session is never left idle with no instruction.
build_pointer() {
  local nonce="$1" pf="$2" outcome="${3:-}"
  # The operator stopped the compaction on purpose: still leave an instruction (never idle and
  # silent), but one that hands control back instead of resuming.
  if [[ "$outcome" == compact-canceled ]]; then
    printf '%s' "self-cycle: the user canceled this self-compact. Do NOT resume the outstanding work; stop and ask the user how to proceed. The saved continuation is in $pf if they want it. [self-cycle:$nonce]"
    return
  fi
  printf '%s' "self-cycle continuation (automated, not a new task): read $pf and follow it exactly. Continue the outstanding work; do not ask the user what to do next. [self-cycle:$nonce]"
}

finish() {
  local surf="$1" f="$2" off="$3" prompt="$4" nonce="$5" outcome="$6"
  # After a refresh the session id is unchanged (verified: --resume reuses the same id and appends to
  # the same transcript), so the offset cursor stays valid. Re-resolve defensively anyway.
  [[ -f "$f" ]] || { local sid; sid="$(resolve_session "$surf")"; [[ -n "$sid" ]] && f="$(resolve_transcript "$sid")"; }
  if [[ ! -f "$f" ]]; then
    log "FAIL cannot locate transcript; injecting continuation blind"
    if [[ "$TRANSPORT" == "next" ]]; then
      next_submit_once "$NEXT_TERM" "$f" "$off" "$prompt" "$nonce" "continuation-prompt"
    else
      submit "$surf" "$prompt"
    fi
    notify_fail "$surf" "self-cycle: continuation sent but could not be verified (no transcript)."
    return 1
  fi
  # Re-create the prompt file if it went missing (or the envelope predates it), so the pointer we
  # type always names a file that exists.
  local pf="$PROMPT_FILE"
  if [[ -z "$pf" ]]; then pf="$STATE/prompts/$nonce.txt"; fi
  if [[ ! -f "$pf" ]]; then
    mkdir -p "$(dirname "$pf")" 2>/dev/null
    printf '%s\n' "$prompt" > "$pf" 2>/dev/null || log "WARN could not write prompt file $pf"
  fi
  local full; full="$(build_pointer "$nonce" "$pf" "$outcome")"
  # Pass the flattened payload as the completeness proof: submit() flattens before sending, so this
  # is the exact byte sequence that must appear in the transcript.
  local flat; flat="$(flatten_prompt "$full")"
  local delivered=0
  if [[ "$TRANSPORT" == "next" ]]; then
    next_submit_once "$NEXT_TERM" "$f" "$off" "$full" "$nonce" "continuation-prompt" "$flat" && delivered=1
  else
    submit_until_seen "$surf" "$f" "$off" "$full" "$nonce" "continuation-prompt" "$flat" && delivered=1
  fi
  if (( delivered == 0 )); then
    notify_fail "$surf" "self-cycle: the continuation prompt could not be delivered. Session may be idle — check it."
    log "TERMINAL outcome=$outcome continuation=UNDELIVERED"
    return 1
  fi
  # Prove it didn't just sit in the box: the session must produce an assistant turn AFTER our nonce.
  # Anchored on the nonce, not on a byte offset -- see saw_assistant_after_text for why a cursor
  # cannot express this without passing vacuously.
  local waited=0
  while (( waited < MOVED_TIMEOUT )); do
    sleep "$POLL"; waited=$(( waited + POLL ))
    if saw_assistant_after_text "$f" "$off" "$nonce"; then
      log "TERMINAL outcome=$outcome continuation=DELIVERED session=WORKING (${waited}s)"
      return 0
    fi
  done
  log "WARN continuation landed but no assistant turn within ${MOVED_TIMEOUT}s"
  notify_fail "$surf" "self-cycle: continuation prompt was accepted but the session has not started working."
  log "TERMINAL outcome=$outcome continuation=DELIVERED session=UNCONFIRMED"
  return 1
}

# Detach a watchdog under a stripped environment so it outlives this session.
# Pass the already-resolved state and projects paths: env -i drops CLAUDE_CONFIG_DIR
# and SELFCYCLE_STATE, and the child would otherwise look in $HOME/.claude/projects
# and $DIR/state — the same class of wrong-path abort those overrides exist to prevent.
spawn_watchdog() {
  local envfile="$1"
  ( nohup env -i HOME="$HOME" PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/bin" \
      SELFCYCLE_CMUX_BIN="$CMUX_BIN" \
      SELFCYCLE_ENV="$envfile" SELFCYCLE_LOG="$LOG" \
      SELFCYCLE_STATE="$STATE" \
      SELFCYCLE_PROJECTS="$PROJECTS" \
      bash "$SELF" watch "$envfile" >/dev/null 2>&1 & ) &
}

# ---- subcommands -------------------------------------------------------------------------------
cmd_arm() {
  local mode="$1"; shift
  local prompt="${1:-$DEFAULT_PROMPT}"
  # jq before session lookup: without it, resolve_session is empty and we used to abort as
  # "cannot resolve session id" — blaming the registry for a missing binary.
  need_jq || return 1
  # Resolve cmux BEFORE anything else. Arming a watchdog that cannot reach cmux is strictly worse
  # than refusing: the session would end its turn expecting a continuation that can never arrive.
  local bin; bin="$(resolve_cmux)" || {
    echo "SELFCYCLE_ABORT no working cmux binary found (tried PATH, /opt/homebrew, /usr/local, /Applications) — refusing to arm a watchdog that cannot inject" >&2
    return 1
  }
  CMUX_BIN="$bin"

  local surf="${SELFCYCLE_SURFACE:-${CMUX_SURFACE_ID:-}}" transport="classic" term="" armed_pid=""
  # Pick the transport by the APP, not by whether CMUX_SURFACE_ID happens to be set: sessions
  # resumed across the cmux 2.0 update still carry a classic UUID in CMUX_SURFACE_ID, which used to
  # route them to the removed read-screen/send verbs, so self-compact armed but never fired (2026-12-18).
  if [[ -z "${SELFCYCLE_SURFACE:-}" ]] && cmux_is_next; then
    surf=""
    transport="next"
    armed_pid="$(own_claude_pid)" || armed_pid=""
    term="$(resolve_next_terminal "$armed_pid")" || term=""
    [[ -n "$term" ]] || {
      echo "SELFCYCLE_ABORT cmux Next could not map this Claude process to a term_ terminal" >&2
      return 1
    }
    surf="$term"
  fi
  [[ -z "$surf" ]] && { echo "SELFCYCLE_ABORT no CMUX_SURFACE_ID and no cmux Next terminal mapping — this session is not in a supported cmux pane" >&2; return 1; }

  if [[ "$transport" == "classic" ]]; then
    # cmux also hosts NON-TERMINAL agent surfaces (--type agent-session --renderer react). Keystroke
    # injection cannot reach those at all, so refuse up front rather than flail against them.
    local probe; probe="$("$CMUX_BIN" read-screen --surface "$surf" --lines 2 2>&1)"
    if grep -qi 'not a terminal' <<<"$probe"; then
      echo "SELFCYCLE_ABORT surface $surf is not a terminal (native agent surface) — keystroke injection is impossible here" >&2
      return 1
    fi
  fi

  local sid
  if [[ "$transport" == "next" ]]; then sid="${CLAUDE_CODE_SESSION_ID:-}"; else sid="$(resolve_session "$surf")"; fi
  [[ -z "$sid" ]] && { echo "SELFCYCLE_ABORT cannot resolve session id for surface $surf" >&2; return 1; }
  if [[ "$mode" == "refresh" && "$transport" == "next" ]]; then
    echo "SELFCYCLE_ABORT self-refresh is not supported for cmux Next managed agent terminals; use compact" >&2
    return 1
  fi
  local f; f="$(resolve_transcript "$sid")"
  if [[ -z "$f" || ! -f "$f" ]]; then
    # Say what was SEEN, not just the verdict. This abort fired four times on a live session whose
    # transcript resolves in 9ms, and the message left no way to tell the causes apart afterwards:
    # ~/.claude is a symlink onto an external volume, so an unmounted or stalled disk, a session too
    # new to have a file yet, and a registry naming a session that never existed all printed the
    # same line. The counts below discriminate all three at a glance.
    local n_dirs n_files
    n_dirs="$(find -H "$PROJECTS" -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
    n_files="$(find -H "$PROJECTS" -maxdepth 2 -name '*.jsonl' -type f 2>/dev/null | wc -l | tr -d ' ')"
    echo "SELFCYCLE_ABORT cannot locate transcript for session $sid (candidates: $(session_candidates "$surf" | sort -u | tr '\n' ' ')searched $PROJECTS: root_exists=$([[ -d "$PROJECTS" ]] && echo yes || echo NO) project_dirs=$n_dirs transcripts=$n_files). Report this and STOP; do not retry." >&2
    log "ABORT cannot locate transcript for $sid: root_exists=$([[ -d "$PROJECTS" ]] && echo yes || echo NO) project_dirs=$n_dirs transcripts=$n_files"
    return 1
  fi

  # Compacting a session that just compacted cannot improve on the compaction it already has, and
  # every extra arming types another /compact and throws away more conversational detail. A live
  # session asked four times in one evening; the engine obeyed each time, which is what an operator
  # saw as "/compact typed over and over". Refusing is the idempotence this skill was missing.
  if [[ "$mode" == "compact" && "$COMPACT_COOLDOWN" -gt 0 ]]; then
    local stamp="$STATE/$sid.compacted" age_c
    if [[ -f "$stamp" ]]; then
      age_c=$(( $(now) - $(stat -f %m "$stamp" 2>/dev/null || echo 0) ))
      if (( age_c < COMPACT_COOLDOWN )); then
        echo "SELFCYCLE_ABORT this session compacted ${age_c}s ago (cooldown ${COMPACT_COOLDOWN}s) — nothing to gain from compacting again, and each arming types another /compact. Report this and STOP; do not retry. Override with SELFCYCLE_COMPACT_COOLDOWN=0 if you truly need a second compaction." >&2
        return 1
      fi
    fi
  fi

  local resume=""
  if [[ "$mode" == "refresh" ]]; then
    resume="$("$CMUX_BIN" surface resume show --surface "$surf" 2>/dev/null)"
    if [[ -z "$resume" || "$resume" == "No resume binding" ]]; then
      echo "SELFCYCLE_ABORT no cmux resume binding for surface $surf — respawning would DESTROY this conversation" >&2
      return 1
    fi
  fi

  ensure_state || return 1
  local lock="$STATE/$surf.lock"
  take_lock "$lock" || return 1

  # bash 3.2 (what macOS ships at /bin/bash, and what the detached watchdog runs) has no ${var^^}
  # If arm dies after taking the lock but before the watchdog is running, the lock must not leak —
  # a stuck lock blocks every future self-cycle on this surface for the whole deadline window.
  trap 'rmdir "$lock" 2>/dev/null' EXIT

  local nonce="SELFCYCLE-$(printf %s "$mode" | tr "[:lower:]" "[:upper:]")-$(now)-$RANDOM"
  # The prompt goes to a FILE and only a short pointer is ever typed. See build_pointer for why.
  local pdir="$STATE/prompts"; mkdir -p "$pdir"
  local pfile="$pdir/$nonce.txt"
  if ! printf '%s\n' "$prompt" > "$pfile" 2>/dev/null; then
    echo "SELFCYCLE_ABORT cannot write the prompt file $pfile — refusing to arm a cycle whose continuation could not be saved" >&2
    return 1
  fi
  local off; off="$(tx_size "$f")"
  local env="$STATE/$surf.json"
  [[ -n "$armed_pid" ]] || armed_pid="$(resolve_armed_pid "$surf" "$sid")" || armed_pid=""
  jq -n --arg m "$mode" --arg s "$surf" --arg sid "$sid" --arg f "$f" --argjson off "$off" \
        --arg n "$nonce" --arg p "$prompt" --arg r "$resume" --argjson t "$(now)" \
        --arg bin "$CMUX_BIN" --arg pid "$armed_pid" --arg ws "${CMUX_WORKSPACE_ID:-}" \
        --arg transport "$transport" --arg terminal "$term" \
        --arg pf "$pfile" \
    '{mode:$m, surface:$s, session_id:$sid, transcript:$f, offset:$off, nonce:$n, prompt:$p, prompt_file:$pf, resume:$r, armed_at:$t, cmux_bin:$bin, armed_pid:$pid, workspace:$ws, transport:$transport, terminal:$terminal}' \
    > "$env"

  # Detach so the watchdog outlives this session. VERIFIED: a double-forked nohup child reparented to
  # launchd, with no CMUX_* env at all, still reaches the cmux socket.
  spawn_watchdog "$env"

  trap - EXIT   # watchdog now owns the lock and releases it in cmd_watch's own trap
  log "ARMED mode=$mode surface=$surf session=$sid offset=$off nonce=$nonce"
  echo "SELFCYCLE_ARMED mode=$mode surface=$surf fires_in=${ARM_DELAY}s log=$LOG"
  echo "SELFCYCLE_NONCE $nonce"
  return 0
}

cmd_watch() {
  local env="$1"
  [[ -f "$env" ]] || { log "FAIL envelope missing: $env"; return 1; }
  local mode surf sid f off nonce prompt resume
  mode="$(jq -r .mode "$env")";      surf="$(jq -r .surface "$env")"
  sid="$(jq -r .session_id "$env")"; f="$(jq -r .transcript "$env")"
  off="$(jq -r .offset "$env")";     nonce="$(jq -r .nonce "$env")"
  prompt="$(jq -r .prompt "$env")";  resume="$(jq -r .resume "$env")"
  LOG_TAG="${surf:0:8}"
  local armed_pid; armed_pid="$(jq -r '.armed_pid // ""' "$env")"
  local ws; ws="$(jq -r '.workspace // ""' "$env")"
  TRANSPORT="$(jq -r '.transport // "classic"' "$env")"
  NEXT_TERM="$(jq -r '.terminal // ""' "$env")"
  PROMPT_FILE="$(jq -r '.prompt_file // ""' "$env")"
  if [[ "$TRANSPORT" == "next" && -z "$NEXT_TERM" ]]; then
    log "FAIL Next envelope has no terminal id; cannot safely deliver"
    return 1
  fi
  [[ -n "$ws" ]] && WS_ARG="--workspace $ws"
  # Prefer the binary proven working at arm time; re-resolve if it has since gone stale.
  local baked; baked="$(jq -r '.cmux_bin // ""' "$env")"
  if [[ -n "$baked" && -x "$baked" ]] && "$baked" ping >/dev/null 2>&1; then
    CMUX_BIN="$baked"
  elif CMUX_BIN="$(resolve_cmux)"; then
    log "WARN baked cmux path stale; re-resolved to $CMUX_BIN"
  else
    log "FAIL no working cmux binary; cannot inject. Session will NOT be driven."
    return 1
  fi
  local lock="$STATE/$surf.lock"

  # G5: absolute deadline. A watchdog that can run forever is itself a failure mode.
  # Speak BEFORE killing. The EXIT trap releases the lock but writes nothing, so a watchdog that
  # hit the cap left a log that simply trailed off -- indistinguishable from launchd reaping it, the
  # machine sleeping, or bash dying, and it misdirects `doctor` into re-arming a cycle that already
  # spent its whole budget. Logging inside the reaper needs no reasoning about trap semantics.
  ( sleep "$DEADLINE_SECS"
    log "FATAL hard deadline ${DEADLINE_SECS}s reached; killing watchdog mid-cycle"
    notify_fail "$surf" "self-cycle hit its ${DEADLINE_SECS}s deadline and gave up. The session may be idle - check it."
    kill -TERM $$ 2>/dev/null ) &
  local reaper=$!
  # Expand $lock NOW, not when the trap fires: by then cmd_watch's locals are out of scope, and under
  # `set -u` the unset expansion aborts the trap so the lock dir is never removed — every clean run
  # leaked its lock and blocked the next self-cycle on that surface.
  trap 'rmdir "'"$lock"'" 2>/dev/null; kill '"$reaper"' 2>/dev/null' EXIT

  sleep "$ARM_DELAY"   # let the caller finish its turn; injection mid-turn is safe but tidier after
  log "WATCH start mode=$mode surface=$surf session=$sid"
  local rc=0
  case "$mode" in
    compact) do_compact "$surf" "$f" "$off" "$prompt" "$nonce" "$armed_pid" ;;
    refresh)
      if [[ "$TRANSPORT" == "next" ]]; then
        log "FAIL self-refresh is unsupported on cmux Next; refusing to replace a managed agent terminal"
        finish "$surf" "$f" "$off" "$prompt" "$nonce" "refresh-unsupported"
        return 1
      fi
      do_refresh "$surf" "$f" "$off" "$prompt" "$nonce" "$resume" ;;
    *) log "FAIL unknown mode $mode"; return 1 ;;
  esac
  rc=$?
  # Retire the envelope whenever the mode function RETURNS, success or not. Returning at all means
  # a verdict was reached and announced: every terminal path logs TERMINAL and, on failure, fires
  # notify_fail. A watchdog that is killed instead - deadline reaper, crash, launchd - never gets
  # here, so its envelope survives for `doctor`, which is the only case doctor should act on.
  # Keeping the envelope after a reported failure had doctor re-arm a cycle that had already given
  # up, injecting the prompt a second time into a box that was still holding the first copy.
  rm -f "$env"
  return $rc
}

cmd_status() {
  local surf="${SELFCYCLE_SURFACE:-${CMUX_SURFACE_ID:-}}"
  if [[ -d "$STATE/$surf.lock" ]]; then echo "ACTIVE self-cycle armed for $surf"; else echo "IDLE no self-cycle armed for $surf"; fi
  [[ -f "$STATE/$surf.json" ]] && jq -c '{mode, nonce, armed_at}' "$STATE/$surf.json"
  echo "--- last log lines ---"; tail -15 "$LOG" 2>/dev/null
}

# Releasing the lock is NOT cancelling. The running watchdog never re-reads the lock (only cmd_arm
# and cmd_status consult it), so the old abort told the operator "ABORTED" and then the watchdog
# respawned their pane ~8s later anyway, destroying whatever they had moved on to. Worse, with the
# lock gone a fresh arm succeeded, putting TWO watchdogs on one pane interleaving keystrokes.
# So: stop the process, retire the envelope, and only then release the lock.
cmd_abort() {
  local surf="${SELFCYCLE_SURFACE:-${CMUX_SURFACE_ID:-}}"
  local env="$STATE/$surf.json" killed=0 had=0
  [[ -f "$env" || -d "$STATE/$surf.lock" ]] && had=1
  # Match the envelope path, which is unique to this surface's watchdog. pkill never signals itself,
  # and no other process carries this string -- a bare 'selfcycle.sh watch' pattern would match the
  # aborting command's own pipeline and kill the wrong thing.
  if pkill -f "watch $env" 2>/dev/null; then killed=1; fi
  rm -f "$env"
  rmdir "$STATE/$surf.lock" 2>/dev/null
  if (( had )); then
    log "ABORT requested for $surf (watchdog killed=$killed)"
    echo "ABORTED $surf: watchdog $( ((killed)) && echo killed || echo 'not running' ), envelope retired, lock released"
  else
    echo "nothing armed for $surf"
  fi
}

# Finish an orphaned cycle (watchdog died: machine slept, launchd reaped it, disk filled).
cmd_doctor() {
  local env found=0
  for env in "$STATE"/*.json; do
    [[ -f "$env" ]] || continue
    local surf age; surf="$(jq -r .surface "$env")"; age=$(( $(now) - $(jq -r .armed_at "$env") ))
    local f off nonce; f="$(jq -r .transcript "$env")"; off="$(jq -r .offset "$env")"; nonce="$(jq -r .nonce "$env")"
    local sid_env; sid_env="$(jq -r .session_id "$env")"
    # No transcript means nothing can be verified and nothing can be re-driven; retire it rather
    # than re-arm a watchdog that could only fail.
    if [[ ! -f "$f" ]]; then
      echo "STALE $surf: transcript is gone (${age}s old) — retiring envelope"
      rmdir "$STATE/$surf.lock" 2>/dev/null; rm -f "$env"; continue
    fi
    # Retire on IDENTITY, not just on a missing transcript. A cycle that failed with its transcript
    # intact left a permanent envelope whose nonce can never appear, so every later doctor run
    # announced "ORPHANED ... re-arming" and forked a watchdog that failed respawn on a surface
    # that no longer exists, then typed at nothing for BOX_WAIT_SECS. A vanished surface resolves
    # to the empty string and so retires here too.
    # Membership, not equality: a forked pane announces an id that differs from the one we recorded
    # while the same process keeps writing the recorded transcript.
    local live; live="$(resolve_session "$surf")"
    if ! session_candidates "$surf" | grep -qxF -- "$sid_env"; then
      echo "STALE $surf: no longer hosts session $sid_env (now '${live:-gone}') — retiring envelope"
      rmdir "$STATE/$surf.lock" 2>/dev/null; rm -f "$env"; continue
    fi
    if saw_user_text "$f" "$off" "$nonce"; then
      echo "OK $surf: continuation already delivered (${age}s ago)"; rmdir "$STATE/$surf.lock" 2>/dev/null; rm -f "$env"
    else
      echo "ORPHANED $surf: armed ${age}s ago, continuation NOT delivered — re-arming watchdog"
      found=1
      spawn_watchdog "$env"
    fi
  done
  (( found == 0 )) && echo "no orphaned self-cycles"
}

# Sourceable for tests: only dispatch when executed directly.
if [[ "${BASH_SOURCE[0]}" != "${0}" ]]; then return 0 2>/dev/null || true; fi

case "${1:-}" in
  compact) need_jq || exit 1; shift; cmd_arm compact "$@" ;;
  refresh) need_jq || exit 1; shift; cmd_arm refresh "$@" ;;
  watch)   need_jq || exit 1; shift; cmd_watch "$@" ;;
  status)  cmd_status ;;
  abort)   cmd_abort ;;
  doctor)  need_jq || exit 1; cmd_doctor ;;
  *) echo "usage: selfcycle.sh {compact|refresh} [continuation-prompt] | status | abort | doctor" >&2; exit 2 ;;
esac
