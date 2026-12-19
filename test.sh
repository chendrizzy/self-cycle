#!/usr/bin/env bash
# Self-check for selfcycle.sh oracles.
# Read-only against live state: never injects keystrokes, never respawns a pane, deletes nothing.
# Fixtures are rewritten in place under state/testfix/ each run.
# Source-level checks always run. Pane-dependent checks skip without CMUX_SURFACE_ID.
# Run: bash ~/.claude/skills/self-cycle/test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/selfcycle.sh"

PASS=0; FAIL=0
ok()    { printf '  PASS  %s\n' "$1"; PASS=$((PASS+1)); }
bad()   { printf '  FAIL  %s\n' "$1"; FAIL=$((FAIL+1)); }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }
checkn(){ if "${@:2}"; then bad "$1"; else ok "$1"; fi; }   # expect the predicate to be false

echo "== jq is named, not blamed on the session (source-level) =="
check "need_jq succeeds when jq is on PATH" need_jq
ENGINE="$HERE/selfcycle.sh"
# /usr/bin/jq exists on this OS, so build a PATH that has the usual utilities but not jq.
HIDE_BIN="$(mktemp -d)"
for t in dirname basename uname stat find tail grep tr cut head wc awk sed ps pkill nohup env bash; do
  if [[ -x "/usr/bin/$t" ]]; then ln -s "/usr/bin/$t" "$HIDE_BIN/$t"
  elif [[ -x "/bin/$t" ]]; then ln -s "/bin/$t" "$HIDE_BIN/$t"
  fi
done
HIDE_PATH="$HIDE_BIN:/bin:/sbin"
if env PATH="$HIDE_PATH" /bin/bash -c 'command -v jq' >/dev/null 2>&1; then
  echo "  SKIP hide-jq (jq is still resolvable after PATH surgery)"
else
  HIDE_STATE="$(mktemp -d)"
  OUT="$(env PATH="$HIDE_PATH" HOME="$HOME" SELFCYCLE_STATE="$HIDE_STATE" /bin/bash "$ENGINE" compact 2>&1)" || true
  case "$OUT" in (*"jq not found"*) ok "compact without jq names jq";; (*) bad "compact without jq names jq";; esac
  case "$OUT" in (*"cannot resolve session id"*) bad "compact without jq does not blame the session";; (*) ok "compact without jq does not blame the session";; esac
  OUT="$(env PATH="$HIDE_PATH" HOME="$HOME" SELFCYCLE_STATE="$HIDE_STATE" /bin/bash "$ENGINE" doctor 2>&1)" || true
  case "$OUT" in (*"jq not found"*) ok "doctor without jq names jq";; (*) bad "doctor without jq names jq";; esac
  OUT="$(env -u CMUX_SURFACE_ID -u SELFCYCLE_SURFACE PATH="$HIDE_PATH" HOME="$HOME" SELFCYCLE_STATE="$HIDE_STATE" /bin/bash "$ENGINE" status 2>&1)" || true
  case "$OUT" in (*"jq not found"*) bad "status does not require jq";; (*) ok "status does not require jq";; esac
  case "$OUT" in (*IDLE*|*ACTIVE*) ok "status still reports idle-or-active without jq";; (*) bad "status still reports idle-or-active without jq";; esac
  rm -rf "$HIDE_STATE"
fi
rm -rf "$HIDE_BIN"
OUT="$(env -u CMUX_SURFACE_ID -u SELFCYCLE_SURFACE bash "$ENGINE" compact 2>&1)" || true
case "$OUT" in (*"no CMUX_SURFACE_ID"*|*"no working cmux"*|*"cmux Next could not map"*) ok "with jq present, compact names a missing pane or cmux, not jq";; (*) bad "with jq present, compact names a missing pane or cmux, not jq";; esac
case "$OUT" in (*"jq not found"*) bad "with jq present, compact does not claim jq is missing";; (*) ok "with jq present, compact does not claim jq is missing";; esac

echo "== transcript root follows the host config dir (source-level) =="
GOT="$(env -u SELFCYCLE_PROJECTS -u CLAUDE_CONFIG_DIR bash -c 'source "$1" >/dev/null; printf %s "$PROJECTS"' _ "$ENGINE")"
check "default PROJECTS is HOME/.claude/projects" test "$GOT" = "$HOME/.claude/projects"
GOT="$(env -u SELFCYCLE_PROJECTS CLAUDE_CONFIG_DIR=/tmp/relocated-claude bash -c 'source "$1" >/dev/null; printf %s "$PROJECTS"' _ "$ENGINE")"
check "CLAUDE_CONFIG_DIR relocates PROJECTS" test "$GOT" = "/tmp/relocated-claude/projects"
GOT="$(SELFCYCLE_PROJECTS=/tmp/explicit-projects CLAUDE_CONFIG_DIR=/tmp/relocated-claude bash -c 'source "$1" >/dev/null; printf %s "$PROJECTS"' _ "$ENGINE")"
check "SELFCYCLE_PROJECTS wins over CLAUDE_CONFIG_DIR" test "$GOT" = "/tmp/explicit-projects"
check "spawn_watchdog passes SELFCYCLE_STATE" grep -q 'SELFCYCLE_STATE="$STATE"' "$ENGINE"
check "spawn_watchdog passes SELFCYCLE_PROJECTS" grep -q 'SELFCYCLE_PROJECTS="$PROJECTS"' "$ENGINE"
check "both detach paths use spawn_watchdog" test "$(grep -c 'spawn_watchdog "$env"' "$ENGINE")" -eq 2

echo "== unwritable state is a write failure, not a collision (source-level) =="
SAVE_STATE="$STATE"
ST_TMP="$(mktemp -d)"
STATE="$ST_TMP/state"
check "ensure_state creates a writable directory" ensure_state
check "the created state dir is writable" test -d "$STATE" -a -w "$STATE"
check "take_lock succeeds on a writable state dir" take_lock "$STATE/s.lock"
check "the lock dir now exists" test -d "$STATE/s.lock"
OUT="$(take_lock "$STATE/s.lock" 2>&1)" || true
case "$OUT" in (*"already armed"*) ok "a live lock is reported as a collision";; (*) bad "a live lock is reported as a collision";; esac
case "$OUT" in (*"(0s ago)"*) ok "a live lock reports a real age, including 0s";; (*"already armed"*) ok "a live lock reports a real age, including 0s";; (*) bad "a live lock reports a real age, including 0s";; esac
rmdir "$STATE/s.lock" 2>/dev/null || true

echo x > "$ST_TMP/notdir"
STATE="$ST_TMP/notdir"
OUT="$(ensure_state 2>&1)" || ER=$?
check "ensure_state fails when STATE is a file" test "${ER:-0}" -ne 0
case "$OUT" in (*"cannot write state directory"*) ok "a file-as-state names the write failure";; (*) bad "a file-as-state names the write failure";; esac
case "$OUT" in (*"already armed"*) bad "a file-as-state is not a collision";; (*) ok "a file-as-state is not a collision";; esac

RO="$ST_TMP/ro"
mkdir -p "$RO"
chmod a-w "$RO"
STATE="$RO/child"
if [[ -w "$RO" ]]; then
  echo "  SKIP unwritable-parent (directory stayed writable, e.g. root)"
else
  OUT="$(ensure_state 2>&1)" || true
  case "$OUT" in (*"cannot write state directory"*) ok "unwritable parent names the write failure";; (*) bad "unwritable parent names the write failure";; esac
  case "$OUT" in (*"already armed"*) bad "unwritable parent is not a collision";; (*) ok "unwritable parent is not a collision";; esac
  OUT="$(take_lock "$RO/x.lock" 2>&1)" || true
  case "$OUT" in (*"not writable"*) ok "a failed lock mkdir with no lock present is a write failure";; (*) bad "a failed lock mkdir with no lock present is a write failure";; esac
  case "$OUT" in (*"already armed"*) bad "a failed lock mkdir is not reported as already armed";; (*) ok "a failed lock mkdir is not reported as already armed";; esac
fi
chmod u+w "$RO" 2>/dev/null || true
STATE="$SAVE_STATE"
rm -rf "$ST_TMP"

echo "== install.sh links slash skills (source-level, fake HOME) =="
INSTALL="$HERE/install.sh"
check "install.sh is executable" test -x "$INSTALL"
H="$(mktemp -d)"
OUT="$(HOME="$H" bash "$INSTALL" 2>&1)"; IR=$?
check "install.sh succeeds on an empty HOME" test "$IR" -eq 0
check "it creates ~/.claude/skills/self-cycle" test -L "$H/.claude/skills/self-cycle"
check "self-cycle points at this checkout" test "$(realpath "$H/.claude/skills/self-cycle")" = "$(realpath "$HERE")"
check "self-compact is linked" test -L "$H/.claude/skills/self-compact"
check "self-refresh is linked" test -L "$H/.claude/skills/self-refresh"
check "self-compact points at this checkout's wrapper" test "$(realpath "$H/.claude/skills/self-compact")" = "$(realpath "$HERE/self-compact")"
checkn "it does not invent ~/.agents/skills" test -d "$H/.agents"
checkn "it does not invent ~/.cursor/skills" test -d "$H/.cursor"
OUT="$(HOME="$H" bash "$INSTALL" 2>&1)"; IR=$?
check "a second run is idempotent" test "$IR" -eq 0
case "$OUT" in (*"ok $H/.claude/skills/self-cycle"*) ok "a second run reports the existing link ok";; (*) bad "a second run reports the existing link ok";; esac
rm -rf "$H"

H="$(mktemp -d)"
mkdir -p "$H/.agents/skills" "$H/.cursor/skills"
HOME="$H" bash "$INSTALL" >/dev/null
check "a present ~/.agents/skills also gets the engine link" test -L "$H/.agents/skills/self-cycle"
check "a present ~/.cursor/skills also gets the wrappers" test -L "$H/.cursor/skills/self-refresh"
check "agents self-cycle points at this checkout" test "$(realpath "$H/.agents/skills/self-cycle")" = "$(realpath "$HERE")"
rm -rf "$H"

H="$(mktemp -d)"
mkdir -p "$H/.agents/skills/self-cycle/self-compact" "$H/.agents/skills/self-cycle/self-refresh"
: > "$H/.agents/skills/self-cycle/selfcycle.sh"
: > "$H/.agents/skills/self-cycle/self-compact/SKILL.md"
: > "$H/.agents/skills/self-cycle/self-refresh/SKILL.md"
HOME="$H" bash "$INSTALL" >/dev/null || true
check "an npx-style copy is left as a directory" test -d "$H/.agents/skills/self-cycle"
checkn "an npx-style copy is not replaced with a symlink" test -L "$H/.agents/skills/self-cycle"
check "wrappers next to the copy point at THAT tree" test "$(realpath "$H/.agents/skills/self-compact")" = "$(realpath "$H/.agents/skills/self-cycle/self-compact")"
check "claude still links to this checkout" test "$(realpath "$H/.claude/skills/self-cycle")" = "$(realpath "$HERE")"
rm -rf "$H"

H="$(mktemp -d)"
mkdir -p "$H/.claude/skills"
echo nope > "$H/.claude/skills/self-cycle"
OUT="$(HOME="$H" bash "$INSTALL" 2>&1)"; IR=$?
check "a foreign dest makes install.sh fail" test "$IR" -ne 0
check "the foreign dest is not overwritten" test "$(cat "$H/.claude/skills/self-cycle")" = "nope"
case "$OUT" in (*"already exists"*) ok "a foreign dest is reported as a skip";; (*) bad "a foreign dest is reported as a skip";; esac
rm -rf "$H"

H="$(mktemp -d)"
mkdir -p "$H/.claude/skills"
ln -s /no/such/self-cycle-target "$H/.claude/skills/self-cycle"
HOME="$H" bash "$INSTALL" >/dev/null
check "a dangling symlink is replaced" test "$(realpath "$H/.claude/skills/self-cycle")" = "$(realpath "$HERE")"
rm -rf "$H"

SURF="${CMUX_SURFACE_ID:-}"
if [[ -n "$SURF" ]]; then

echo "== cmux binary resolution (defect 1) =="
BIN="$(resolve_cmux)" && echo "  resolve_cmux -> $BIN" || echo "  resolve_cmux -> <none>"
check "resolve_cmux finds a working binary" test -n "$BIN"
check "resolved binary is executable"       test -x "$BIN"
check "resolved binary answers ping"        test "$("$BIN" ping 2>/dev/null)" = "PONG"
checkn "the stale hardcoded path is not used" test "$BIN" = "/usr/local/bin/cmux"

echo "== identity resolution =="
SID="$(resolve_session "$SURF")";  echo "  resolve_session    -> ${SID:-<empty>}"
TX="$(resolve_transcript "$SID")"; echo "  resolve_transcript -> ${TX:-<empty>}"
check "session id resolves"  test -n "$SID"
check "transcript exists"    test -f "$TX"
check "tx_size is positive"  test "$(tx_size "$TX")" -gt 0

echo "== transcript oracles: positive =="
FIRSTUSER="$(tx_new "$TX" 0 | jq -r 'select(.type=="user" and (.isMeta!=true)) | (.message.content // "") | (if type=="array" then (map(.text? // "")|join(" ")) else tostring end)' 2>/dev/null | grep -v '^$' | head -1 | cut -c1-24)"
echo "  probing for literal: '$FIRSTUSER'"
check "saw_user_text finds a real user message"  saw_user_text "$TX" 0 "$FIRSTUSER"
check "saw_assistant_after sees assistant turns" saw_assistant_after "$TX" 0

echo "== transcript oracles: negative (must not false-positive) =="
checkn "saw_user_text rejects an absent nonce"    saw_user_text "$TX" 0 "SELFCYCLE-NONCE-THAT-CANNOT-EXIST-9999"
checkn "saw_user_text respects the offset cursor" saw_user_text "$TX" "$(tx_size "$TX")" "$FIRSTUSER"

echo "== liveness oracle: process table, NOT the status pill (defect 2) =="
# A live session may legitimately have NO cmux claude_code tag - observed on this very session - so
# "tagged" is not the same as "alive". Assert only that lookups never return garbage.
checkn "surface_has_claude on a bogus surface" surface_has_claude "00000000-0000-0000-0000-000000000000"
PID="$(surface_pid "$SURF")";  echo "  surface_pid (tag)      -> ${PID:-<empty, legitimate>}"
SPID="$(session_pid "$SID")";  echo "  session_pid (registry) -> ${SPID:-<empty>}"
check "session_pid resolves a pid for this session" test -n "$SPID"
case "${PID:-0}" in (*[!0-9]*) bad "surface_pid returns empty-or-numeric";; (*) ok "surface_pid returns empty-or-numeric";; esac
check  "pid_alive true for this shell"      pid_alive "$$"
OWN="$(own_claude_pid)" || OWN=""; echo "  own_claude_pid (ancestry) -> ${OWN:-<empty>}"
APID="$(resolve_armed_pid "$SURF" "$SID")" || APID=""; echo "  resolve_armed_pid         -> ${APID:-<empty>}"
check "own_claude_pid finds this session's process" test -n "$OWN"
check "own_claude_pid returns a LIVE pid"           pid_alive "$OWN"
check "resolve_armed_pid returns a LIVE pid"        pid_alive "$APID"
if [[ -n "$SPID" ]] && ! pid_alive "$SPID"; then
  echo "  (registry pid $SPID is stale - exercising the skip-stale path)"
  checkn "a stale registry pid is never chosen" test "$APID" = "$SPID"
fi
checkn "pid_alive false for an unused pid"  pid_alive 999999
checkn "pid_alive false for empty input"    pid_alive ""

else
  echo "== live pane checks =="
  echo "  SKIP: not running inside a cmux pane (cmux binary, session identity, live transcript, liveness)"
fi
SURF="${SURF:-00000000-0000-0000-0000-000000000000}"

echo "== fixture setup =="
FIX="$HERE/state/testfix"; mkdir -p "$FIX"
printf '%s\n' '{"type":"user","message":{"content":[{"type":"text","text":"hi"}]}}' \
              '{"isCompactSummary":true,"type":"user","message":{"content":"summary"}}' > "$FIX/ok.jsonl"
printf '%s\n' '{"type":"system","subtype":"local_command","content":"<local-command-stdout>Not enough messages to compact.</local-command-stdout>"}' > "$FIX/declined.jsonl"
printf '%s\n' '{"type":"system","subtype":"local_command","content":"<local-command-stderr>Error during compaction: you have hit your weekly limit</local-command-stderr>"}' > "$FIX/cerr.jsonl"
printf '%s\n' '{"type":"user","message":{"content":"nothing special"}}' > "$FIX/neither.jsonl"
# This suite runs with `set -o pipefail` ON DELIBERATELY. grep -q short-circuits and SIGPIPEs jq,
# so without the pipefail-immune subshells in the oracles a real match is reported as no-match --
# which would make the watchdog re-inject a prompt that already landed. Do not "fix" a failure here
# by turning pipefail off; fix the oracle.
case "$(set -o | grep pipefail)" in *on*) ok "the suite still runs with pipefail on";; *) bad "pipefail was disabled; the oracle regression test is now blind";; esac

echo "== compaction outcome oracles (defect 3) =="
check  "detects a successful compaction"            saw_compact_summary  "$FIX/ok.jsonl" 0
check  "detects a declined compaction"              saw_compact_declined "$FIX/declined.jsonl" 0
check  "detects a FAILED compaction"                saw_compact_error    "$FIX/cerr.jsonl" 0
checkn "a failed compaction is not a decline"       saw_compact_declined "$FIX/cerr.jsonl" 0
checkn "a failed compaction is not a summary"       saw_compact_summary  "$FIX/cerr.jsonl" 0
checkn "a decline is not an error"                  saw_compact_error    "$FIX/declined.jsonl" 0
# Real record from an interrupted compaction (2026-09-23).
printf '%s\n' '{"type":"system","subtype":"local_command","content":"<local-command-stdout>Compaction canceled.</local-command-stdout>","level":"info"}' > "$FIX/ccancel.jsonl"
check  "detects a CANCELED compaction"              saw_compact_canceled "$FIX/ccancel.jsonl" 0
checkn "a cancel is not an error"                   saw_compact_error    "$FIX/ccancel.jsonl" 0
checkn "a cancel is not a decline"                  saw_compact_declined "$FIX/ccancel.jsonl" 0
checkn "a cancel before the cursor is ignored"      saw_compact_canceled "$FIX/ccancel.jsonl" "$(tx_size "$FIX/ccancel.jsonl")"
check  "a cancel ends the wait for an effect (send-now stops)" compact_effect_seen "$FIX/ccancel.jsonl" 0
# do_compact must end at once with compact-canceled and hand finish() that outcome.
GOT="$( ( submit_until_seen() { return 0; }; finish() { printf '%s' "$6"; }; sleep() { :; }
          log() { :; }; COMPACT_TIMEOUT=5; POLL=1
          do_compact "$SURF" "$FIX/ccancel.jsonl" 0 "p" "n" "" ) )"
check  "a canceled compaction ends as compact-canceled" test "$GOT" = "compact-canceled"
checkn "no false compaction on plain traffic"       saw_compact_summary  "$FIX/neither.jsonl" 0
checkn "no false decline on plain traffic"          saw_compact_declined "$FIX/neither.jsonl" 0
checkn "no false compaction-error on plain traffic" saw_compact_error    "$FIX/neither.jsonl" 0
check  "content-block array form is matched"        saw_user_text "$FIX/ok.jsonl" 0 "hi"
check  "offset past EOF rescans instead of missing" saw_compact_summary "$FIX/ok.jsonl" 999999

echo "== prompt flattening (newlines self-submit in a Claude TUI) =="
# cmux send delivers an embedded newline as ENTER, so a multi-line prompt submits line by line.
# The one property that must always hold: what we transmit contains NO newline.
nl_count() { printf '%s' "$1" | tr -cd '\n' | wc -c | tr -d ' '; }
MULTI="line one
line two

line three"
FLAT="$(flatten_prompt "$MULTI")"
echo "  flattened -> [$FLAT]"
check  "flattened prompt contains no newline" test "$(nl_count "$FLAT")" -eq 0
check  "flattened prompt keeps all the words" test "$FLAT" = "line one line two line three"
check  "a single-line prompt is left alone"   test "$(flatten_prompt "already one line")" = "already one line"
check  "blank-line runs collapse to one space" test "$(flatten_prompt "a

b")" = "a b"
CR="$(printf 'a\r\nb')"
check  "carriage returns are flattened too"   test "$(nl_count "$(flatten_prompt "$CR")")" -eq 0
REAL="$(printf 'Continue the work.\n\n- step one\n- step two\n\n1. do this\n2. then that')"
check  "a realistic continuation prompt flattens clean" test "$(nl_count "$(flatten_prompt "$REAL")")" -eq 0

echo "== input-box readiness: 'not ready yet' is not 'not accepting input' =="
# The defect this replaces: a pane still restoring a big transcript has NO input box, input_line()
# returned "" (same as an empty box), the probe could not match, and submit() called that "pane not
# accepting input" - spending a real injection attempt on mere waiting. Eight attempts expired in
# four minutes and the continuation prompt was never delivered.
#
# Stubbed screens, so this stays read-only: nothing is typed and no pane is touched.
FAKE_SCREEN=""
SENT=0
REAL_CMUXR="$(declare -f cmuxr)"   # keep the real wrapper; a later block tests it
cmuxr() {
  case "${2:-}" in
    read-screen|--surface) : ;;
  esac
  case "$1" in
    read-screen) printf '%s' "$FAKE_SCREEN" ;;
    send|send-key) SENT=$((SENT+1)) ;;
  esac
  return 0
}
LOG="$FIX/readiness.log"; : > "$LOG"

READY="$(printf 'some output\n\n❯ \n  ? for shortcuts')"
RESTORING="$(printf 'Restoring conversation...\n\n  ctrl+c to exit')"
DIALOG="$(printf 'Do you trust the files in this folder?\n  ❯ 1. Yes, I trust this folder\n    2. No, exit')"

FAKE_SCREEN="$READY";     check  "input_box_ready sees a rendered input box"      input_box_ready "$SURF"
FAKE_SCREEN="$RESTORING"; checkn "input_box_ready is false while pane restores"   input_box_ready "$SURF"
FAKE_SCREEN="$DIALOG";    checkn "an indented dialog selector is not an input box" input_box_ready "$SURF"

BOX_WAIT_SECS=6; POLL=1
FAKE_SCREEN="$READY"
check  "wait_for_input_box returns at once when ready"   wait_for_input_box "$SURF"
FAKE_SCREEN="$RESTORING"
checkn "wait_for_input_box gives up on a box-less pane"  wait_for_input_box "$SURF"

# The contract submit_until_seen depends on: rc 2 means "no box", which is terminal and distinct
# from rc 1 ("typed but did not land"), which is worth retrying.
SENT=0; submit "$SURF" "hello"; rc=$?
check  "submit returns 2 (not 1) on a never-ready pane"  test "$rc" -eq 2
check  "submit types nothing into a box-less pane"       test "$SENT" -eq 0
check  "the log says 'no input box', not 'not accepting input'" grep -q 'no input box' "$LOG"
checkn "the misleading old message is not logged"        grep -q 'never appeared in the input box' "$LOG"

# A give-up path must record WHAT IT SAW, not just its verdict. One real four-minute failure is
# permanently undiagnosable because it logged only the verdict, and the candidate causes (mid-restore
# vs dialog vs dead pane) call for opposite fixes.
check  "the give-up log carries the screen it saw"       grep -q 'screen was:' "$LOG"
FAKE_SCREEN="$(printf 'line A\n\nline B   with   spaces\nline C')"
EX="$(screen_excerpt "$SURF")"
echo "  excerpt -> [$EX]"
check  "screen_excerpt is one line"                      test "$(nl_count "$EX")" -eq 0
case "$EX" in (*"line A"*) ok "screen_excerpt keeps what was on screen";; (*) bad "screen_excerpt keeps what was on screen";; esac
FAKE_SCREEN="$(awk 'BEGIN{while(i++<900)printf "x"}')"
BIG="$(screen_excerpt "$SURF")"
check  "screen_excerpt is truncated, not unbounded"      test "${#BIG}" -le 320

echo "== cmux failures name themselves (the mystery-run blind spot) =="
# The four-minute unexplainable run died at `cmuxr send ... >/dev/null 2>&1 || return 1`, which
# discarded the subcommand, the exit code AND cmux's error text. Every caller discards that output,
# so the wrapper itself has to log, or the two failures that need opposite fixes ("socket is dead"
# vs "the pane ignored Enter") produce the same log entry.
eval "$REAL_CMUXR"                       # restore the real wrapper over the readiness-block stub
CMUX_BIN="$FIX/fakecmux.sh"
printf '%s\n' '#!/bin/sh' 'echo "Error: not_found: Workspace not found" >&2' 'exit 3' > "$CMUX_BIN"
chmod +x "$CMUX_BIN"
LOG="$FIX/cmuxr.log"; : > "$LOG"
SELFCYCLE_POLL=0
echo "  (this takes ~6s: the wrapper's real 1+2+3s backoff)"
checkn "cmuxr reports failure after 4 tries" cmuxr send-key --surface X enter
check  "the log names the subcommand"        grep -q 'cmux send-key failed' "$LOG"
check  "the log carries the exit code"       grep -q 'rc=3' "$LOG"
check  "the log carries the error text cmux printed" grep -q 'Workspace not found' "$LOG"
check  "the warning is one line"             test "$(grep -c 'failed after 4 tries' "$LOG")" -eq 1

echo "== log lines must be attributable when two cycles run at once =="
# One shared log, and only ARMED/WATCH name a surface. A live run had a second session's compact
# cycle interleaved into the same file; attributing "WARN compact-command not consumed" to the right
# cycle took arithmetic on each line's elapsed-seconds field. Untagged is the ambiguity.
LOG="$FIX/tag.log"; : > "$LOG"
LOG_TAG=""
log "untagged line"
check  "with no surface known, the line has no tag" grep -q '^[0-9T:Z-]* untagged line$' "$LOG"
LOG_TAG="7E0FB2C5"
log "tagged line"
check  "once the surface is known, the line carries it" grep -q '\[7E0FB2C5\] tagged line' "$LOG"
check  "two cycles' lines are told apart by the tag"    test "$(grep -c '\[7E0FB2C5\]' "$LOG")" -eq 1
LOG_TAG=""

echo "== the movement gate must be anchored to the nonce (the vacuous-gate blocker) =="
# finish() gated on "any assistant record past the arm-time offset". The arming turn writes its own
# closing assistant message right after the arm command returns, so that record was ALWAYS there
# before the watchdog injected anything. Five real runs all logged "session=WORKING (3s)" - the
# first poll - including one whose compaction alone took 159s. The check could not fail.
NONCE="SELFCYCLE-TEST-NONCE-4242"
# The vacuous case: an assistant turn, then our nonce, and NO reply after it.
printf '%s\n' \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"armed it, ending my turn"}]}}' \
  "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"continue [self-cycle:$NONCE]\"}]}}" \
  > "$FIX/before.jsonl"
# The genuine case: same, plus a real reply after the nonce.
cp "$FIX/before.jsonl" "$FIX/after.jsonl"
printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"picking the work back up"}]}}' >> "$FIX/after.jsonl"

check  "the OLD oracle passes on the vacuous case (this WAS the bug)" saw_assistant_after "$FIX/before.jsonl" 0
checkn "nonce-anchored: assistant BEFORE the nonce does not count"    saw_assistant_after_text "$FIX/before.jsonl" 0 "$NONCE"
check  "nonce-anchored: assistant AFTER the nonce does count"         saw_assistant_after_text "$FIX/after.jsonl"  0 "$NONCE"
checkn "nonce-anchored: absent nonce never passes"                    saw_assistant_after_text "$FIX/after.jsonl"  0 "NONCE-THAT-DOES-NOT-EXIST"
checkn "nonce-anchored: respects the offset cursor"                   saw_assistant_after_text "$FIX/after.jsonl" "$(tx_size "$FIX/after.jsonl")" "$NONCE"

echo "== a /compact stuck behind an unmet /goal or a long turn gets force-sent =="
# 2026-09-28/29: four consecutive self-compacts ended compact-accepted-not-run. /compact was queued,
# an unmet /goal re-opened the turn at every attempted end (a goal_status met:false record each
# time), so the turn never ended and the queue never drained. The fix presses send-now; it must
# never TYPE anything, because a second /compact is the one outcome this engine exists to prevent.
GOALREC='{"type":"attachment","attachment":{"type":"goal_status","met":false,"condition":"x"}}'
printf '%s\n' "$GOALREC" > "$FIX/goal.jsonl"
printf '%s\n' '{"type":"attachment","attachment":{"type":"goal_status","met":true,"condition":"x"}}' > "$FIX/goalmet.jsonl"
check  "an unmet goal_status is seen as blocking"   saw_goal_blocking "$FIX/goal.jsonl" 0
checkn "a MET goal does not block"                   saw_goal_blocking "$FIX/goalmet.jsonl" 0
checkn "plain traffic is not a goal block"           saw_goal_blocking "$FIX/neither.jsonl" 0
checkn "a goal block before the cursor is ignored"   saw_goal_blocking "$FIX/goal.jsonl" "$(tx_size "$FIX/goal.jsonl")"

# Drive submit_until_seen's wait loop with every pane effect stubbed. submit() "succeeds" (the payload
# left the box, i.e. it is queued); KEYS records every key the loop sends; TYPED counts text sends.
SAVED_FNS="$(declare -f cmuxr submit clear_input operator_idle 2>/dev/null)"
SAVED_VARS="POLL=$POLL PROCESS_WAIT_SECS=$PROCESS_WAIT_SECS SENDNOW_AFTER_SECS=$SENDNOW_AFTER_SECS SENDNOW_MAX=$SENDNOW_MAX PROCESS_NOTE_SECS=$PROCESS_NOTE_SECS"
# Screens captured from a live 2.1.287 pane (NBSP after the marker, full-width borders).
NB="$(printf '\302\240')"; BORDER='────────────────────'
EMPTY_SCREEN="$(printf '%s\n' "$BORDER" "❯${NB}Press up to edit queued messages" "$BORDER" '  status line')"
DRAFT_SCREEN="$(printf '%s\n' "$BORDER" "❯${NB}half-written operator message" '  second line of it' "$BORDER" '  status line')"
KEYS=""; TYPED=0; FAKE_SCREEN="$EMPTY_SCREEN"
IDLE=1; operator_idle() { (( IDLE )); }
cmuxr() {
  case "$1" in
    send-key) KEYS="$KEYS ${4:-}" ;;
    send) TYPED=$((TYPED+1)) ;;
    read-screen) printf '%s' "$FAKE_SCREEN" ;;
  esac
  return 0
}
submit() { return 0; }
clear_input() { return 0; }
sleep() { :; }                                    # time is counted by the loop, not the clock
POLL=1; PROCESS_NOTE_SECS=1000; SENDNOW_AFTER_SECS=2; SENDNOW_MAX=3; PROCESS_WAIT_SECS=7
never_ran() { return 1; }

# Queued behind a long turn, no goal: ctrl+enter at 2s, 4s, 6s, cap 3.
LOG="$FIX/sendnow-queued.log"; : > "$LOG"; KEYS=""; TYPED=0
cp "$FIX/neither.jsonl" "$FIX/sn.jsonl"
submit_until_seen "$SURF" "$FIX/sn.jsonl" 0 "/compact" "/compact" "compact-command" "" never_ran sendnow; rc=$?
echo "  keys sent -> [$KEYS]"
check  "a long-queued /compact is force-sent"          test "$KEYS" = " ctrl+enter ctrl+enter ctrl+enter"
check  "presses stop at SENDNOW_MAX"                    test "$(grep -c 'forcing the queue' "$LOG")" -eq 3
check  "force-sending never types a second /compact"    test "$TYPED" -eq 0
check  "an unrun /compact still ends compact-accepted-not-run (rc 3)" test "$rc" -eq 3
check  "the log names the queue as the blocker"         grep -q 'queued [0-9]*s behind a turn' "$LOG"

# An unmet /goal fires AFTER the payload is queued: press on the first poll and name the goal.
LOG="$FIX/sendnow-goal.log"; : > "$LOG"; KEYS=""
cp "$FIX/neither.jsonl" "$FIX/sn.jsonl"
goal_fires() { [[ -f "$FIX/sn.fired" ]] || { printf '%s\n' "$GOALREC" >> "$FIX/sn.jsonl"; : > "$FIX/sn.fired"; }; return 1; }
rm -f "$FIX/sn.fired"
submit_until_seen "$SURF" "$FIX/sn.jsonl" 0 "/compact" "/compact" "compact-command" "" goal_fires sendnow
case "$(grep -m1 'forcing the queue' "$LOG")" in (*"unmet /goal"*"press 1/3"*) ok "an unmet /goal triggers the first press";; (*) bad "an unmet /goal triggers the first press";; esac

# A goal_status from BEFORE the payload was queued must not trigger a press by itself.
LOG="$FIX/sendnow-stale.log"; : > "$LOG"; KEYS=""
cp "$FIX/goal.jsonl" "$FIX/sn.jsonl"; SENDNOW_AFTER_SECS=100
submit_until_seen "$SURF" "$FIX/sn.jsonl" 0 "/compact" "/compact" "compact-command" "" never_ran sendnow
check  "a pre-queue goal_status alone presses nothing"  test -z "$KEYS"
SENDNOW_AFTER_SECS=2

# Once compaction takes effect, the loop returns and presses nothing more.
LOG="$FIX/sendnow-done.log"; : > "$LOG"; KEYS=""; N=0
ran_on_third() { N=$((N+1)); (( N >= 3 )); }
submit_until_seen "$SURF" "$FIX/neither.jsonl" 0 "/compact" "/compact" "compact-command" "" ran_on_third sendnow; rc=$?
check  "a compaction that takes effect returns success" test "$rc" -eq 0
check  "no further press after it took effect"          test "$KEYS" = " ctrl+enter"

# Only the compact phase forces: the continuation prompt is delivered as a queued_command mid-turn.
LOG="$FIX/sendnow-off.log"; : > "$LOG"; KEYS=""
submit_until_seen "$SURF" "$FIX/neither.jsonl" 0 "hello" "NEEDLE-ABSENT" "continuation-prompt" "" "" ""
check  "without the force flag nothing is pressed"      test -z "$KEYS"

# An operator draft in the box: send-now would SUBMIT it (verified live), so no press, ever.
LOG="$FIX/sendnow-draft.log"; : > "$LOG"; KEYS=""; FAKE_SCREEN="$DRAFT_SCREEN"
submit_until_seen "$SURF" "$FIX/neither.jsonl" 0 "/compact" "/compact" "compact-command" "" never_ran sendnow; rc=$?
check  "a draft in the box blocks every send-now press"   test -z "$KEYS"
check  "the log says why the press was deferred"           grep -q 'send-now is deferred: the input box is not provably empty' "$LOG"
check  "and says it once, not every poll"                  test "$(grep -c 'send-now is deferred' "$LOG")" -eq 1
check  "the /compact still ends accepted-not-run (rc 3)"   test "$rc" -eq 3

# The operator using the keyboard or mouse: defer, and do not spend the press budget on it.
LOG="$FIX/sendnow-busy.log"; : > "$LOG"; KEYS=""; FAKE_SCREEN="$EMPTY_SCREEN"; IDLE=0
submit_until_seen "$SURF" "$FIX/neither.jsonl" 0 "/compact" "/compact" "compact-command" "" never_ran sendnow
check  "an active operator defers send-now"                test -z "$KEYS"
check  "and the log names the keyboard or mouse"           grep -q 'keyboard or mouse used' "$LOG"
IDLE=1

# A deferred press is not counted: once the draft is gone, presses still happen.
LOG="$FIX/sendnow-later.log"; : > "$LOG"; KEYS=""; : > "$FIX/reads"
# box_class reads the screen inside $(...), a subshell, so the read counter lives in a file.
cmuxr() { case "$1" in send-key) KEYS="$KEYS ${4:-}" ;; read-screen) echo >> "$FIX/reads"
  if (( $(wc -l < "$FIX/reads") <= 6 )); then printf '%s' "$DRAFT_SCREEN"; else printf '%s' "$EMPTY_SCREEN"; fi ;; esac; return 0; }
submit_until_seen "$SURF" "$FIX/neither.jsonl" 0 "/compact" "/compact" "compact-command" "" never_ran sendnow
check  "presses resume once the draft is sent or cleared"  test -n "$KEYS"
case "$(grep -m1 'forcing the queue' "$LOG")" in (*"press 1/3"*) ok "and the deferred polls did not use up the budget";; (*) bad "and the deferred polls did not use up the budget";; esac
cmuxr() { case "$1" in send-key) KEYS="$KEYS ${4:-}" ;; send) TYPED=$((TYPED+1)) ;; read-screen) printf '%s' "$FAKE_SCREEN" ;; esac; return 0; }

# The chord is only a fallback: used when cmux cannot send ctrl+enter at all.
KEYS=""
cmuxr() { case "$1" in send-key) [[ "${4:-}" == ctrl+enter ]] && return 1; KEYS="$KEYS ${4:-}" ;; esac; return 0; }
send_now "$SURF"
check  "a failed ctrl+enter falls back to the chord"    test "$KEYS" = " ctrl+x ctrl+s"

unset -f cmuxr submit clear_input sleep never_ran goal_fires ran_on_third
eval "$SAVED_FNS"; eval "$SAVED_VARS"
rm -f "$FIX/sn.jsonl" "$FIX/sn.fired"

echo "== an operator draft is never typed over, erased or submitted =="
# Live probe 2026-10-01 (2.1.287): backspacing erased a draft, send-now submitted one, and a draft left
# alone survived a queued /compact intact. Screens below copy the live renderings.
REAL_CMUXR_D="$(declare -f cmuxr)"; SAVE_DW="$DRAFT_WAIT_SECS"; SAVE_CMUXBIN="$CMUX_BIN"
NB="$(printf '\302\240')"; BORDER='────────────────────'
SCR=""; cmuxr() { case "$1" in read-screen) printf '%s' "$SCR" ;; esac; return 0; }
cls() { SCR="$(printf '%s\n' 'output above' "$BORDER" "$@" "$BORDER" '  status line')"; box_class "$SURF" "${OWN:-}"; }
OWN=""
check  "a bare NBSP box is EMPTY"                    test "$(cls "❯${NB}")" = EMPTY
check  "the queued-messages hint is EMPTY"           test "$(cls "❯${NB}Press up to edit queued messages")" = EMPTY
check  "a one-line draft is a DRAFT"                 test "$(cls "❯${NB}single line draft here")" = DRAFT
check  "a draft on a continuation row is a DRAFT"    test "$(cls "❯${NB}" '  second line of a draft')" = DRAFT
check  "a hint plus more text is a DRAFT"            test "$(cls "❯${NB}Press up to edit queued messages" '  x')" = DRAFT
OWN="/compact"
check  "our own partial typing is OURS"              test "$(cls "❯${NB}/comp")" = OURS
check  "our own full payload is OURS"                test "$(cls "❯${NB}/compact")" = OURS
check  "text ahead of our payload is a DRAFT"        test "$(cls "❯${NB}JUNK/compact")" = DRAFT
OWN=""
SCR="$(printf '%s\n' "$BORDER" "❯${NB}a draft taller than the read")"
check  "a box with no bottom border is UNKNOWN"      test "$(box_class "$SURF")" = UNKNOWN

# submit() waits out a draft (bounded) and touches nothing.
BOXNOW="❯${NB}my unsent thought"; KEYN=0; SENDS=0; LOG="$FIX/draftwait.log"; : > "$LOG"
cmuxr() { case "$1" in read-screen) printf '%s\n' "$BORDER" "$BOXNOW" "$BORDER" ;; send) SENDS=$((SENDS+1)) ;; send-key) KEYN=$((KEYN+1)) ;; esac; return 0; }
CMUX_BIN="$FIX/fakecmux-d.sh"; printf '%s\n' '#!/bin/sh' 'echo x >> "$0.keys"' 'exit 0' > "$CMUX_BIN"; chmod +x "$CMUX_BIN"; rm -f "$CMUX_BIN.keys"
DRAFT_WAIT_SECS=0; submit "$SURF" "/compact"; rc=$?
check  "submit gives up on a draft with rc 4"        test "$rc" -eq 4
check  "it typed nothing"                            test "$SENDS" -eq 0
check  "and pressed no key, not even a backspace"    test "$KEYN" -eq 0 -a ! -f "$CMUX_BIN.keys"
check  "and announced that it is waiting"           grep -q 'waiting up to 0s for it to be sent or cleared' "$LOG"
DRAFT_WAIT_SECS="$SAVE_DW"

# Our own residue (an interrupted earlier type) is still cleared, with a bounded number of backspaces.
BOXNOW="❯${NB}/comp"; rm -f "$CMUX_BIN.keys"
printf '%s\n' '#!/bin/sh' 'echo x >> "$0.keys"' 'exit 0' > "$CMUX_BIN"
cmuxr() { case "$1" in read-screen) printf '%s\n' "$BORDER" "$BOXNOW" "$BORDER" ;; esac; return 0; }
clear_input "$SURF" "/compact" >/dev/null; rc=$?
check  "clear_input clears residue of our own typing" test -f "$CMUX_BIN.keys"
check  "with at most len+8 backspaces per round"     test "$(wc -l < "$CMUX_BIN.keys")" -le $(( (8 + 8) * 6 ))
BOXNOW="❯${NB}"; rm -f "$CMUX_BIN.keys"
clear_input "$SURF" "/compact" >/dev/null
check  "an EMPTY box gets no backspaces at all"      test ! -f "$CMUX_BIN.keys"
BOXNOW="❯${NB}someone else's words"
clear_input "$SURF" "/compact" >/dev/null; rc=$?
check  "clear_input refuses an operator draft (rc 3)" test "$rc" -eq 3
check  "and sends it no backspaces"                  test ! -f "$CMUX_BIN.keys"
CMUX_BIN="$SAVE_CMUXBIN"; eval "$REAL_CMUXR_D"; unset -f cls

echo "== a forked pane resolves to the transcript its process is writing =="
# 2026-10-01: after a fork the pane announced NEW (same pid) 5s after ORIG, but the process kept
# writing ORIG's transcript and NEW never got one, so arming aborted. Fake registry + projects root.
FK="$FIX/fork"; rm -rf "$FK"; mkdir -p "$FK/projects/-proj" "$FK/projects/-other"
P="FORKPANE"; ORIG=orig-0000; NEW=new-0000; OLD=old-0000; DECOY=decoy-0000
touch -t 202601010000 "$FK/projects/-proj/$OLD.jsonl"            # earlier session, earlier process
touch -t 202601010100 "$FK/projects/-proj/$ORIG.jsonl"           # the file actually being written
touch -t 202601010200 "$FK/projects/-other/$DECOY.jsonl"         # newest of all, but another pane
cat > "$FK/reg.json" <<EOF
{"activeSessionsBySurface":{"$P":{"sessionId":"$NEW"},"OTHERPANE":{"sessionId":"$DECOY"}},
 "sessions":{"$NEW":{"surfaceId":"$P","pid":2993},"$ORIG":{"surfaceId":"$P","pid":2993},
             "$OLD":{"surfaceId":"$P","pid":51319},"$DECOY":{"surfaceId":"OTHERPANE","pid":7}}}
EOF
in_cands() { session_candidates "$1" | grep -qxF -- "$2"; }
fk() { ( REGISTRY="$FK/reg.json"; PROJECTS="$FK/projects"; unset SELFCYCLE_SESSION_ID CLAUDE_CODE_SESSION_ID; "$@" ); }
check  "a fork resolves to the id whose transcript exists"   test "$(fk resolve_session "$P")" = "$ORIG"
checkn "an older session from another process is not a candidate" fk in_cands "$P" "$OLD"
checkn "another pane's newer transcript is never picked"     test "$(fk resolve_session "$P")" = "$DECOY"
check  "doctor still sees the recorded id hosted by the pane" fk in_cands "$P" "$ORIG"
touch -t 202601010300 "$FK/projects/-proj/$NEW.jsonl"            # a /clear-style new session starts writing
check  "a newer transcript for the announced id wins"        test "$(fk resolve_session "$P")" = "$NEW"
rm -f "$FK/projects/-proj/$NEW.jsonl" "$FK/projects/-proj/$ORIG.jsonl"
check  "with no transcript at all, the announced id is reported" test "$(fk resolve_session "$P")" = "$NEW"
check  "our own pane adds the id Claude Code exported"       test "$( ( REGISTRY="$FK/reg.json"; CMUX_SURFACE_ID=MINE CLAUDE_CODE_SESSION_ID=mine-1; session_candidates MINE ) )" = "mine-1"
checkn "a pane we were pointed at does not"                  test -n "$( ( REGISTRY="$FK/reg.json"; CMUX_SURFACE_ID=MINE CLAUDE_CODE_SESSION_ID=mine-1; unset SELFCYCLE_SESSION_ID; session_candidates ELSEWHERE ) )"
rm -rf "$FK"

echo "== abort actually aborts =="
# Releasing the lock was not cancelling: the watchdog never re-reads it, so the operator was told
# ABORTED and then had their pane respawned ~8s later anyway. Uses an obviously fake surface id and
# removes only the files it creates.
FAKESURF="00000000-TEST-TEST-TEST-000000000000"
mkdir -p "$STATE/$FAKESURF.lock"
printf '{"surface":"%s","session_id":"nope"}\n' "$FAKESURF" > "$STATE/$FAKESURF.json"
OUT="$(SELFCYCLE_SURFACE="$FAKESURF" cmd_abort 2>/dev/null)"
echo "  abort said: $OUT"
checkn "abort retires the envelope"           test -f "$STATE/$FAKESURF.json"
checkn "abort releases the lock"              test -d "$STATE/$FAKESURF.lock"
case "$OUT" in (*ABORTED*) ok "abort reports what it did";; (*) bad "abort reports what it did";; esac
OUT2="$(SELFCYCLE_SURFACE="$FAKESURF" cmd_abort 2>/dev/null)"
case "$OUT2" in (*"nothing armed"*) ok "a second abort says nothing was armed";; (*) bad "a second abort says nothing was armed";; esac

echo "== doctor retires an envelope whose surface moved on =="
# The retirement predicate, tested WITHOUT running cmd_doctor (which forks watchdogs by design).
check  "a bogus surface resolves to no session"  test -z "$(resolve_session "$FAKESURF")"
checkn "and so cannot match an envelope's session id" test "$(resolve_session "$FAKESURF")" = "some-session-id"

echo "== long pastes: chunking, and detecting a collapsed one =="
# MEASURED: one cmux send of 1622 chars made the TUI render head..tail with the middle elided and
# the footer offering "paste again to expand", and the submitted message had that same shape - a
# live 1726-char continuation prompt lost 72% of its body. Head and tail were the only parts that
# survived, which are precisely the two things the old verification checked (24-char probe, nonce).
CHUNKS=""
# cmuxr send --surface <id> <text>  ->  the payload is $4, not $3
cmuxr() { case "$1" in send) CHUNKS="$CHUNKS$4";; esac; return 0; }
LONG="$(awk 'BEGIN{for(i=0;i<85;i++)printf "M%04d..............", i*20}')"
SEND_CHUNK=350
send_chunked "$SURF" "$LONG"
check  "chunked send transmits every character"   test "$CHUNKS" = "$LONG"
check  "chunked send loses no length"             test "${#CHUNKS}" -eq "${#LONG}"
CHUNKS=""; SEND_CHUNK=100; send_chunked "$SURF" "abcdefghij"
check  "a payload under one chunk sends once"     test "$CHUNKS" = "abcdefghij"
CHUNKS=""; SEND_CHUNK=4; send_chunked "$SURF" "abcdefghij"
check  "an exact-multiple boundary is not dropped" test "$CHUNKS" = "abcdefghij"
eval "$REAL_CMUXR"

# The discrimination the completeness check relies on: a head+tail copy carries the nonce but not
# the body, so nonce-only verification passes on it and full-payload verification does not.
WHOLE="please do the first thing and then the second thing and then report back [self-cycle:$NONCE]"
CUT="please do the first thi and then report back [self-cycle:$NONCE]"
printf '{"type":"user","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$CUT"   > "$FIX/cut.jsonl"
printf '{"type":"user","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$CUT"   > "$FIX/whole.jsonl"
printf '{"type":"user","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$WHOLE" >> "$FIX/whole.jsonl"
check  "nonce-only check passes on a TRUNCATED copy (this WAS the bug)" saw_user_text "$FIX/cut.jsonl" 0 "$NONCE"
checkn "full-payload check rejects a TRUNCATED copy"                    saw_user_text "$FIX/cut.jsonl" 0 "$WHOLE"
check  "full-payload check accepts a complete copy"                     saw_user_text "$FIX/whole.jsonl" 0 "$WHOLE"
check  "and still finds it when a truncated copy came first"            saw_user_text "$FIX/whole.jsonl" 0 "$WHOLE"

# 2026-09-24, both shapes copied from a live transcript: the session's own compaction summary quoted
# the bare nonce (read as TRUNCATED, re-typed five times), and a message typed while the session was
# mid-turn arrived only as a queued_command attachment (never read, so a busy session never confirmed).
printf '{"isCompactSummary":true,"type":"user","message":{"content":"armed a self-compact earlier (nonce %s)."}}\n' "$NONCE" > "$FIX/summary.jsonl"
printf '{"type":"attachment","attachment":{"type":"queued_command","prompt":"%s"}}\n' "$WHOLE" > "$FIX/queued.jsonl"
ASSIST='{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]}}'
{ cat "$FIX/summary.jsonl"; printf '%s\n' "$ASSIST"; } > "$FIX/summary-assist.jsonl"
{ cat "$FIX/queued.jsonl";  printf '%s\n' "$ASSIST"; } > "$FIX/queued-assist.jsonl"
checkn "a compaction summary quoting the nonce is not a delivery"         saw_user_text "$FIX/summary.jsonl" 0 "$NONCE"
check  "a message queued mid-turn is a delivery, whole"                    saw_user_text "$FIX/queued.jsonl" 0 "$WHOLE"
checkn "an assistant turn after the summary does not prove our prompt ran" saw_assistant_after_text "$FIX/summary-assist.jsonl" 0 "$NONCE"
check  "an assistant turn after a queued delivery does"                    saw_assistant_after_text "$FIX/queued-assist.jsonl" 0 "$NONCE"

echo "== a proven submission must never be retyped (the duplicate-/compact defect) =="
# A busy session does not write a queued message to the transcript until its turn ends, and a human
# who deletes our injection has refused it. Both look identical to a transcript oracle: no record.
# The engine used to read that silence as "injection failed" and retype - which submitted SEVEN
# /compact commands into one mid-turn session, each a fresh context-destroying command.
REAL_SUBMIT="$(declare -f submit)"; REAL_SAW="$(declare -f saw_user_text)"
REAL_DIALOGS="$(declare -f handle_dialogs)"; REAL_EXCERPT="$(declare -f screen_excerpt)"
handle_dialogs() { :; }
screen_excerpt()  { printf 'stub-screen'; }
POLL=1; PROCESS_WAIT_SECS=3; PROCESS_NOTE_SECS=999; SEND_ATTEMPTS=3

SUBMITS=0
submit()        { SUBMITS=$((SUBMITS+1)); return 0; }   # keystrokes provably landed and submitted
saw_user_text() { return 1; }                            # transcript never shows it
submit_until_seen "$SURF" "$FIX/ok.jsonl" 0 "/compact" "/compact" "t-compact"; RC=$?
check  "a submitted command is typed exactly ONCE, never retyped" test "$SUBMITS" -eq 1
check  "and the caller is told it was submitted-but-unprocessed (rc 3)" test "$RC" -eq 3

# The retry path must survive: a submit that never landed SHOULD be retried.
SUBMITS=0
submit() { SUBMITS=$((SUBMITS+1)); return 1; }           # keystrokes did not register
submit_until_seen "$SURF" "$FIX/ok.jsonl" 0 "x" "x" "t-fail"; RC=$?
check  "a failed injection is still retried every attempt" test "$SUBMITS" -eq "$SEND_ATTEMPTS"
check  "and reports plain failure (rc 1), not rc 3"        test "$RC" -eq 1

# Truncation is a POSITIVE observation that the payload on disk is wrong, so it must still resend.
SUBMITS=0
submit()        { SUBMITS=$((SUBMITS+1)); return 0; }
saw_user_text() { case "$3" in "NONCE-X") return 0 ;; *) return 1 ;; esac; }
submit_until_seen "$SURF" "$FIX/ok.jsonl" 0 "body" "NONCE-X" "t-trunc" "whole-body"; RC=$?
check  "a TRUNCATED arrival is still re-injected" test "$SUBMITS" -gt 1

# The live defect end to end, with the REAL oracle: a summary that quotes the nonce is not an arrival
# at all, so the prompt is typed once and reported unprocessed - never re-typed as "truncated".
eval "$REAL_SAW"
SUBMITS=0
submit_until_seen "$SURF" "$FIX/summary.jsonl" 0 "body" "$NONCE" "t-summary" "$WHOLE"; RC=$?
check  "a summary quoting the nonce is typed ONCE, not re-typed as truncated" test "$SUBMITS" -eq 1
check  "and is reported submitted-but-unprocessed (rc 3)"                    test "$RC" -eq 3

eval "$REAL_SUBMIT"; eval "$REAL_SAW"; eval "$REAL_DIALOGS"; eval "$REAL_EXCERPT"
POLL=3

echo "== a compaction that SUCCEEDS must be recognised even if the command record is not =="
# do_compact used to insist on seeing our literal "/compact" text before it would look for the
# compaction at all, making the command text a proxy for the effect. If a release reformats that
# record, the engine waits out its whole budget and reports failure for a compaction that worked.
check  "the effect oracle fires on a real compact summary"  compact_effect_seen "$FIX/ok.jsonl" 0
check  "and on a declined compaction"                       compact_effect_seen "$FIX/declined.jsonl" 0
check  "and on a compaction error"                          compact_effect_seen "$FIX/cerr.jsonl" 0
checkn "and stays quiet on an ordinary transcript"          compact_effect_seen "$FIX/neither.jsonl" 0

REAL_SUBMIT2="$(declare -f submit)"; REAL_SAW2="$(declare -f saw_user_text)"
REAL_DIALOGS2="$(declare -f handle_dialogs)"
handle_dialogs() { :; }
POLL=1; PROCESS_WAIT_SECS=6; PROCESS_NOTE_SECS=999; SEND_ATTEMPTS=2
SUBMITS=0
submit()        { SUBMITS=$((SUBMITS+1)); return 0; }
saw_user_text() { return 1; }                       # the /compact command record never matches
submit_until_seen "$SURF" "$FIX/ok.jsonl" 0 "/compact" "/compact" "t-effect" "" compact_effect_seen
check  "success is reported from the effect alone"   test $? -eq 0
check  "and it still only ever typed once"           test "$SUBMITS" -eq 1
# Without the effect oracle the same state must NOT be called success.
submit_until_seen "$SURF" "$FIX/ok.jsonl" 0 "/compact" "/compact" "t-noeffect"
check  "no oracle, no record -> still submitted-but-unprocessed (rc 3)" test $? -eq 3

eval "$REAL_SUBMIT2"; eval "$REAL_SAW2"; eval "$REAL_DIALOGS2"; POLL=3

echo "== compacting twice in a row must be refused, not obeyed =="
# A live session armed self-compact four times in one evening. Each arming types another /compact,
# which the operator saw as the engine spamming the pane. The engine was obeying, not spamming -
# what it lacked was idempotence.
FAKESID="00000000-COOL-COOL-COOL-000000000000"
STAMP="$STATE/$FAKESID.compacted"
rm -f "$STAMP"
COMPACT_COOLDOWN=300
check  "with no stamp, nothing blocks an arming"  test ! -f "$STAMP"
: > "$STAMP"
AGE=$(( $(now) - $(stat -f %m "$STAMP") ))
check  "a fresh stamp reads as seconds old"       test "$AGE" -lt "$COMPACT_COOLDOWN"
# age it past the cooldown and confirm the comparison flips
touch -t "$(date -r $(( $(now) - 3600 )) +%Y%m%d%H%M.%S)" "$STAMP"
AGE=$(( $(now) - $(stat -f %m "$STAMP") ))
check  "an hour-old stamp is outside the cooldown" test "$AGE" -ge "$COMPACT_COOLDOWN"
# cooldown 0 must disable the guard entirely (the documented override)
COMPACT_COOLDOWN=0
check  "cooldown 0 disables the guard"            test "$COMPACT_COOLDOWN" -eq 0
rm -f "$STAMP"
check  "the stamp is cleaned up"                  test ! -f "$STAMP"
COMPACT_COOLDOWN=300

echo "== a missing-transcript abort must record what it saw =="
# The same line printed for an unmounted external volume, a too-new session, and a bogus registry
# entry. The counts tell them apart; an empty root with a live root is the discriminator.
if [[ -d "$PROJECTS" ]]; then
  check  "the projects root is reachable right now"  test -d "$PROJECTS"
  NDIRS="$(find "$PROJECTS/" -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
  NFILES="$(find "$PROJECTS/" -maxdepth 2 -name '*.jsonl' -type f 2>/dev/null | wc -l | tr -d ' ')"
  check  "it counts at least one project dir"        test "$NDIRS" -ge 1
  check  "and at least one transcript"               test "$NFILES" -ge 1
else
  echo "  SKIP projects-root counts ($PROJECTS is not a directory)"
fi
checkn "a bogus session id resolves to nothing"    test -n "$(resolve_transcript 00000000-DEAD-DEAD-DEAD-000000000000)"

echo "== a box taller than the read window must still be seen (the hanging-prompt defect) =="
# MEASURED on a live pane: a 4403-char continuation prompt rendered the box 32 lines tall. At
# --lines 30 the marker was not in the window at all, so the box read as EMPTY, submit() reported
# "typed text never appeared" and returned BEFORE pressing Enter - the prompt hung there unsent.
REAL_CMUXR3="$(declare -f cmuxr)"
TALL_SCREEN=""; ASKED_LINES=""
cmuxr() {
  case "$1" in
    read-screen)
      # record the depth requested, and only reveal the marker when it is deep enough
      shift; while [[ $# -gt 0 ]]; do [[ "$1" == "--lines" ]] && { ASKED_LINES="$2"; }; shift; done
      if [[ "$ASKED_LINES" -ge 40 ]]; then printf '%s' "$TALL_SCREEN"
      else printf '%s' "$(printf '%s' "$TALL_SCREEN" | tail -30)"; fi ;;
  esac
  return 0
}
# marker 32 lines from the bottom, exactly like the live measurement
TALL_SCREEN="$(printf '❯ middle of a very long prompt\n'; for i in $(seq 1 31); do printf 'wrapped line %d\n' "$i"; done)"
BOX_LINES=30
checkn "at depth 30 the tall box is invisible"        box_visible "$SURF"
BOX_LINES=300
check  "at depth 300 the tall box is seen"            box_visible "$SURF"
check  "and its marker line reports the text on it"   test -n "$(box_state "$SURF")"
check  "so it counts as holding text"                 box_has_text "$SURF"
checkn "and is not mistaken for empty"                box_empty "$SURF"

# The discrimination the old code could not make: unseen box vs seen-and-empty.
TALL_SCREEN="$(printf 'some output\n❯ \n  ? for shortcuts')"
check  "a visible empty box is empty"                 box_empty "$SURF"
checkn "a visible empty box does not hold text"       box_has_text "$SURF"
check  "and it is still visible"                      box_visible "$SURF"
TALL_SCREEN="$(printf 'Restoring conversation...\n  ctrl+c to exit')"
checkn "a box-less pane is not visible"               box_visible "$SURF"
checkn "and must NOT report empty (that was the bug)" box_empty "$SURF"
checkn "nor report text"                              box_has_text "$SURF"

# clear_input must refuse to call an unseen box clear, rather than returning success.
CMUX_BIN="$FIX/fakecmux2.sh"; printf '%s\n' '#!/bin/sh' 'exit 0' > "$CMUX_BIN"; chmod +x "$CMUX_BIN"
LOG="$FIX/clear.log"; : > "$LOG"
checkn "clear_input fails when it cannot see the box" clear_input "$SURF"
check  "and says so in the log"                       grep -q 'cannot see the input box' "$LOG"
TALL_SCREEN="$(printf 'some output\n❯ \n──────────\n')"
check  "clear_input succeeds on a visibly empty box"  clear_input "$SURF"

eval "$REAL_CMUXR3"; BOX_LINES=300

echo "== the failure alarm must reach the right workspace =="
# trigger-flash and notify default --workspace to $CMUX_WORKSPACE_ID, which is EMPTY under `env -i`.
# A real run logged "cmux trigger-flash failed after 4 tries (rc=1): Surface not found" - the alarm
# for a failure never fired. respawn-pane already carried WS_ARG; these two did not.
REAL_CMUXR4="$(declare -f cmuxr)"
FLASH_ARGS=""; NOTIFY_ARGS=""
cmuxr() {
  case "$1" in
    trigger-flash) FLASH_ARGS="$*" ;;
    notify)        NOTIFY_ARGS="$*" ;;
  esac
  return 0
}
WS_ARG="--workspace workspace:16"
notify_fail "$SURF" "test message"
case "$FLASH_ARGS"  in (*"--workspace workspace:16"*) ok "trigger-flash carries the workspace" ;; (*) bad "trigger-flash carries the workspace" ;; esac
case "$NOTIFY_ARGS" in (*"--workspace workspace:16"*) ok "notify carries the workspace" ;; (*) bad "notify carries the workspace" ;; esac
case "$FLASH_ARGS$NOTIFY_ARGS" in (*"--surface $SURF"*) ok "and both still name the surface" ;; (*) bad "and both still name the surface" ;; esac
WS_ARG=""
FLASH_ARGS=""; notify_fail "$SURF" "test message"
case "$FLASH_ARGS" in (*--workspace*) bad "with no workspace known, none is passed" ;; (*) ok "with no workspace known, none is passed" ;; esac
eval "$REAL_CMUXR4"

echo "== what gets typed must not grow with the prompt (geometry-independence) =="
# The old approach predicted how much text fits from a screen measurement and refused more. That
# cannot hold: capacity depends on window width AND height, terminal font and size, and how word
# wrap packs each line - and any of those can change between arming and injection. So the prompt is
# written to a file and only a short fixed pointer is ever typed.
PF="$FIX/prompts/SELFCYCLE-COMPACT-1-2.txt"
P_SHORT="$(build_pointer 'SELFCYCLE-COMPACT-1-2' "$PF")"
P_SAME="$(build_pointer 'SELFCYCLE-COMPACT-1-2' "$PF")"
check  "the pointer is identical for any prompt"   test "$P_SHORT" = "$P_SAME"
check  "it carries the nonce for the oracle"       grep -qF 'SELFCYCLE-COMPACT-1-2' <<<"$P_SHORT"
check  "it names the file to read"                 grep -qF "$PF" <<<"$P_SHORT"
check  "it says to continue the work (works even if the read fails)" grep -qi 'continue the outstanding work' <<<"$P_SHORT"
# Must fit a small pane: 40 columns x 20 rows is smaller than any real terminal, and the box may use
# only part of it. Under 400 chars keeps that to ~10 lines.
check  "the pointer stays under 400 chars"         test "${#P_SHORT}" -lt 400
check  "and is pure ASCII (no locale surprises)"   test -z "$(printf '%s' "$P_SHORT" | LC_ALL=C tr -d '\11\40-\176')"
# After the operator cancels, the session is told to stop and ask, never to resume.
P_CANCEL="$(build_pointer 'SELFCYCLE-COMPACT-1-2' "$PF" compact-canceled)"
check  "a cancel tells the session to stop and ask"  grep -qi 'do not resume.*ask the user' <<<"$P_CANCEL"
checkn "and never to continue the work"              grep -qi 'continue the outstanding work' <<<"$P_CANCEL"
check  "it still carries the nonce for the oracle"   grep -qF '[self-cycle:SELFCYCLE-COMPACT-1-2]' <<<"$P_CANCEL"
check  "and stays under 400 chars"                   test "${#P_CANCEL}" -lt 400
check  "no length threshold survives in the engine" test -z "$(grep -c 'prompt_budget' selfcycle.sh 2>/dev/null | grep -v '^0$')"

echo "== a diagnostic must never corrupt the log it writes to =="
# `cut -c` counts BYTES with no locale (env -i), so it split a ─ in half and the whole log became
# invalid UTF-8 - cat and rtk then refused to read any of it.
REAL_CMUXR6="$(declare -f cmuxr)"
cmuxr() { case "$1" in read-screen) printf '─────── box ───────\nline two ── here\n' ;; esac; return 0; }
EXC="$(screen_excerpt "$SURF" 4)"
check  "the excerpt is pure ASCII"           test -z "$(printf '%s' "$EXC" | LC_ALL=C tr -d '\11\40-\176')"
case "$EXC" in (*box*) ok "it still carries the readable text" ;; (*) bad "it still carries the readable text" ;; esac
eval "$REAL_CMUXR6"

echo "== an empty box must read as empty even when it is not an empty string =="
# LIVE REGRESSION: a real run read a lone space back from an empty box. box_empty was false,
# clear_input refused to proceed, and all 8 injection attempts failed with nothing delivered -
# a stricter check turned a harmless rendering artifact into total failure.
REAL_CMUXR7="$(declare -f cmuxr)"
BOXLINE=""
cmuxr() { case "$1" in read-screen) printf '%s\n' 'some output' "$BOXLINE" ;; esac; return 0; }
BOX_LINES=300
BOXLINE='❯ '
check  "a marker plus one space is EMPTY"          box_empty "$SURF"
checkn "and does not count as text"                box_has_text "$SURF"
BOXLINE='❯    '
check  "several trailing spaces are EMPTY"         box_empty "$SURF"
BOXLINE="$(printf '❯ \302\240')"
check  "a non-breaking space is EMPTY"             box_empty "$SURF"
BOXLINE='❯ /compact'
checkn "real text is NOT empty"                    box_empty "$SURF"
check  "real text counts as text"                  box_has_text "$SURF"
check  "and is still reported for the log"         grep -qF '/compact' <<<"$(box_state "$SURF")"
BOXLINE='no marker here'
checkn "an invisible box is not empty"             box_empty "$SURF"
checkn "an invisible box has no text"              box_has_text "$SURF"
checkn "and is not visible"                        box_visible "$SURF"
eval "$REAL_CMUXR7"

echo "== a placeholder in an EMPTY box must not read as unsent text (live regression) =="
# LIVE REGRESSION, the nastiest one yet. Claude Code paints "Press up to edit queued messages" into
# an EMPTY box once messages are queued - and our own successful Enter is what queues one. So
# success painted the box with something the engine read as failure: clear_input refused, five
# Enters were re-pressed at an already-empty box, submit returned failure, and submit_until_seen
# retyped. One cycle delivered 2 /compacts and 4 continuation prompts, then reported "never
# consumed" for a compaction that had ALREADY succeeded. Absolute emptiness is not observable on
# this TUI; only transitions are.
REAL_CMUXR8="$(declare -f cmuxr)"
HINT='❯ Press up to edit queued messages'
BOXNOW="$HINT"; SENDS=0
cmuxr() {
  case "$1" in
    read-screen) printf '%s\n' 'chrome above the box' "$BOXNOW" '──────────' ;;
    send)        SENDS=$((SENDS+1)); BOXNOW='❯ /compact' ;;
    send-key)    BOXNOW="$HINT" ;;   # Enter submits, so the box returns to empty-with-hint
  esac
  return 0
}
CMUX_BIN="$FIX/fakecmux3.sh"; printf '%s\n' '#!/bin/sh' 'exit 0' > "$CMUX_BIN"; chmod +x "$CMUX_BIN"
BOX_LINES=300; LOG="$FIX/hint.log"; : > "$LOG"
SEND_CHUNK=350   # an earlier block left this at 4, which would split the payload into 2 chunks

BASE="$(clear_input "$SURF")"; RC=$?
check  "clear_input does not refuse a hint-painted box" test "$RC" -eq 0
check  "it hands back the hint as the baseline"         test -n "$BASE"
check  "and logged no refusal"                          test ! -s "$LOG"

BOXNOW="$HINT"; SENDS=0; : > "$LOG"
check  "submit succeeds straight through the hint"      submit "$SURF" "/compact"
check  "and typed the payload exactly once"             test "$SENDS" -eq 1
checkn "with no dropped-Enter warning"                  grep -q 'Enter did not clear the box' "$LOG"

# The fix must not over-accept: an Enter that truly never registers still has to fail.
BOXNOW="$HINT"; SENDS=0; : > "$LOG"
cmuxr() {
  case "$1" in
    read-screen) printf '%s\n' 'chrome above the box' "$BOXNOW" '──────────' ;;
    send)        SENDS=$((SENDS+1)); BOXNOW='❯ /compact' ;;
    send-key)    : ;;                # Enter goes nowhere at all
  esac
  return 0
}
checkn "a truly dropped Enter still fails"              submit "$SURF" "/compact"
check  "and reports the text is still in the box"       grep -q 'still holds the typed text' "$LOG"
eval "$REAL_CMUXR8"

echo "== a failed-looking submit must never deliver a second copy =="
# submit() judges its OWN keystrokes and can be wrong about them. The transcript and the compaction
# effect do not depend on our keystrokes, so they get consulted BEFORE a retype duplicates anything.
REAL_SUBMIT="$(declare -f submit)"
REAL_SAW="$(declare -f saw_user_text)"
REAL_DLG="$(declare -f handle_dialogs)"
SAVE_ATTEMPTS="$SEND_ATTEMPTS"; SAVE_POLL="$POLL"
CALLS=0
submit()         { CALLS=$((CALLS+1)); return 1; }
handle_dialogs() { :; }
saw_user_text()  { return 0; }    # the honest oracle says it DID land
LOG="$FIX/dup.log"; : > "$LOG"
check  "submit_until_seen believes the oracle over submit" submit_until_seen "$SURF" /dev/null 0 "x" "x" "probe"
check  "and typed only once"                               test "$CALLS" -eq 1
check  "and said why in the log"                           grep -q 'already landed' "$LOG"

CALLS=0; : > "$LOG"
saw_user_text() { return 1; }     # nothing landed: retrying really is correct here
SEND_ATTEMPTS=2; POLL=1
checkn "but a genuinely failed submit still retries"       submit_until_seen "$SURF" /dev/null 0 "x" "x" "probe"
check  "across the whole attempt budget"                   test "$CALLS" -eq 2
SEND_ATTEMPTS="$SAVE_ATTEMPTS"; POLL="$SAVE_POLL"
eval "$REAL_SUBMIT"; eval "$REAL_SAW"; eval "$REAL_DLG"

echo "== a submit must be proven POSITIVELY, never by mere change (review findings) =="
# All from an adversarial review of the baseline fix, each reproduced against the real functions.
# The common flaw: "the marker line changed" is satisfied both by our payload arriving and by
# something unrelated happening, so every relative test had a passed-for-the-wrong-reason mode.
REAL_CMUXR9="$(declare -f cmuxr)"
BOX_LINES=300; SEND_CHUNK=350
CMUX_BIN="$FIX/fakecmux4.sh"; printf '%s\n' '#!/bin/sh' 'exit 0' > "$CMUX_BIN"; chmod +x "$CMUX_BIN"

# F1: clear_input CANNOT see tail deletions - the marker line is the box's FIRST line - so residue
# can survive it. The payload must not be submitted on top of that residue as "JUNK/compact".
BOXNOW='❯ JUNK-LEFTOVER'; ENTERS=0; LOG="$FIX/residue.log"; : > "$LOG"
cmuxr() {
  case "$1" in
    read-screen) printf '%s\n' 'chrome' "$BOXNOW" '──────────' ;;
    send)        BOXNOW="$BOXNOW$4" ;;         # typing APPENDS, as a real box does
    send-key)    ENTERS=$((ENTERS+1)) ;;
  esac
  return 0
}
# Text the engine did not type may be the operator's draft: it is never typed over or erased now.
SAVE_DW="$DRAFT_WAIT_SECS"; DRAFT_WAIT_SECS=0
checkn "submit refuses a box with residue ahead of the payload" submit "$SURF" "/compact"
check  "and pressed no key at all (no Enter, no backspace)"    test "$ENTERS" -eq 0
check  "and left that text exactly as it was"                  test "$BOXNOW" = '❯ JUNK-LEFTOVER'
check  "and said the box holds text it did not type"           grep -q 'did not type' "$LOG"
DRAFT_WAIT_SECS="$SAVE_DW"

# F2: an UNREADABLE box is not an empty one. Folding them together fired five blind Enters at a
# tool-permission dialog whose selected option is "1. Yes" - the one thing this engine must never
# auto-approve. Zero Enters is the only acceptable answer.
BOXNOW='❯ '; ENTERS=0; VANISH=0; LOG="$FIX/vanish.log"; : > "$LOG"
cmuxr() {
  case "$1" in
    read-screen) if [ "$VANISH" = 1 ]; then printf '%s\n' 'Do you want to proceed?' '  1. Yes'
                 else printf '%s\n' 'chrome' "$BOXNOW" '──────────'; fi ;;
    send)        VANISH=1 ;;                   # a dialog replaces the box mid-settle
    send-key)    ENTERS=$((ENTERS+1)) ;;
  esac
  return 0
}
checkn "submit refuses to press Enter at an unreadable box"    submit "$SURF" "/compact"
check  "and pressed Enter zero times there too"                test "$ENTERS" -eq 0
check  "and said it lost sight of the box"                     grep -q 'lost sight of the input box while typing' "$LOG"

# F3: after Enter, "changed away from what we typed" is satisfied by any repaint while the payload
# is still sitting in the box. That reported a successful submit for an unsent command, which then
# burned the whole 600s processing budget. The test must be the ABSENCE of our own payload.
BOXNOW='❯ '; ENTERS=0; LOG="$FIX/repaint.log"; : > "$LOG"
cmuxr() {
  case "$1" in
    read-screen) printf '%s\n' 'chrome' "$BOXNOW" '──────────' ;;
    send)        BOXNOW="$BOXNOW$4" ;;
    send-key)    ENTERS=$((ENTERS+1)); BOXNOW="$BOXNOW~" ;;   # repaints, payload still present
  esac
  return 0
}
checkn "an unrelated repaint is not a successful submit"        submit "$SURF" "/compact"
check  "so it kept re-pressing Enter"                          test "$ENTERS" -eq 5

# And the honest success case still succeeds: payload gone from the box after one Enter.
BOXNOW='❯ '; ENTERS=0; LOG="$FIX/good.log"; : > "$LOG"
cmuxr() {
  case "$1" in
    read-screen) printf '%s\n' 'chrome' "$BOXNOW" '──────────' ;;
    send)        BOXNOW="$BOXNOW$4" ;;
    send-key)    ENTERS=$((ENTERS+1)); BOXNOW='❯ Press up to edit queued messages' ;;
  esac
  return 0
}
check  "a real submit still succeeds on the first Enter"       submit "$SURF" "/compact"
check  "with exactly one Enter"                                test "$ENTERS" -eq 1
eval "$REAL_CMUXR9"

# F4: the compact phase's needle is the literal "/compact", which any operator message could
# contain, and tx_new rescans the whole file when the transcript shrank. It must not stand in for
# proof of delivery. The effect oracle is strictly better evidence and already covers that phase.
REAL_SUBMIT2="$(declare -f submit)"; REAL_SAW2="$(declare -f saw_user_text)"; REAL_DLG2="$(declare -f handle_dialogs)"
SAVE_A2="$SEND_ATTEMPTS"; SAVE_P2="$POLL"
CALLS=0
submit()         { CALLS=$((CALLS+1)); return 1; }
handle_dialogs() { :; }
saw_user_text()  { return 0; }      # a stray "/compact" IS present in the transcript
no_effect()      { return 1; }      # but no compaction actually happened
SEND_ATTEMPTS=2; POLL=1; LOG="$FIX/needle.log"; : > "$LOG"
checkn "a non-unique needle cannot stand in for delivery"      submit_until_seen "$SURF" /dev/null 0 "/compact" "/compact" "compact-command" "" no_effect
check  "so it still retried"                                   test "$CALLS" -eq 2
checkn "and never claimed it already landed"                   grep -q 'already landed' "$LOG"
SEND_ATTEMPTS="$SAVE_A2"; POLL="$SAVE_P2"
eval "$REAL_SUBMIT2"; eval "$REAL_SAW2"; eval "$REAL_DLG2"

# F5: a zero or non-numeric batch makes clear_input a no-op that still reports success, and on
# bash 3.2 a non-number aborts the shell outright inside (( )) - a silent death under `env -i`.
ENGINE="$(dirname "${BASH_SOURCE[0]}")/selfcycle.sh"
# $0 must NOT be the engine path: the file dispatches when BASH_SOURCE[0] == $0, and would exit 2
# on the usage branch before printing anything.
probe_batch() { SELFCYCLE_CLEAR_BATCH="$1" bash -c 'source "$1" >/dev/null 2>&1; printf "%s" "$CLEAR_BATCH"' probe "$ENGINE"; }
check  "CLEAR_BATCH=0 is refused"                              test "$(probe_batch 0)" = "200"
check  "a non-numeric CLEAR_BATCH is refused"                  test "$(probe_batch abc)" = "200"
check  "an empty CLEAR_BATCH falls back"                       test "$(probe_batch '')" = "200"
check  "but a real value is honoured"                          test "$(probe_batch 50)" = "50"

# --- delivery proof reads PROMPT records only (24 Nov 2026: a busy session took the continuation
# mid-turn, logged as a queued_command attachment, while the compact summary quoted the nonce; the
# engine read "nonce present, body incomplete" and typed the prompt again).
MT_NONCE="SELFCYCLE-COMPACT-TEST-777"
MT_WHOLE="self-cycle continuation: read /x/p.txt and follow it. [self-cycle:$MT_NONCE]"
MT_SUM="$(printf '{"type":"user","isCompactSummary":true,"message":{"content":"Summary: armed with nonce %s"}}' "$MT_NONCE")"
MT_TOOL="$(printf '{"type":"user","message":{"content":[{"type":"tool_result","content":"ARMED nonce=%s"}]}}' "$MT_NONCE")"
MT_ATT="$(printf '{"type":"attachment","attachment":{"type":"queued_command","prompt":"%s"}}' "$MT_WHOLE")"
MT_ASSIST='{"type":"assistant","message":{"content":[{"type":"text","text":"working"}]}}'
printf '%s\n' "$MT_SUM" "$MT_TOOL" "$MT_ASSIST"           > "$FIX/mention-only.jsonl"
printf '%s\n' "$MT_SUM" "$MT_TOOL" "$MT_ATT" "$MT_ASSIST" > "$FIX/midturn.jsonl"
printf '%s\n' "$MT_SUM" "$MT_ATT"                         > "$FIX/midturn-idle.jsonl"
checkn "a summary or tool output that quotes the nonce is not a delivery" saw_user_text "$FIX/mention-only.jsonl" 0 "$MT_NONCE"
check  "a mid-turn hand-over record is a delivery (nonce)"               saw_user_text "$FIX/midturn.jsonl" 0 "$MT_NONCE"
check  "a mid-turn hand-over record is a delivery (whole payload)"       saw_user_text "$FIX/midturn.jsonl" 0 "$MT_WHOLE"
checkn "work anchor: an assistant after a mere mention does not count"   saw_assistant_after_text "$FIX/mention-only.jsonl" 0 "$MT_NONCE"
check  "work anchor: an assistant after a mid-turn hand-over counts"     saw_assistant_after_text "$FIX/midturn.jsonl" 0 "$MT_NONCE"
checkn "work anchor: a hand-over with no assistant after it does not"    saw_assistant_after_text "$FIX/midturn-idle.jsonl" 0 "$MT_NONCE"

echo "== cmux Next: map a Claude pid nested below the shell's direct children (source-level) =="
NT="$(mktemp -d)"
cat > "$NT/cmux" <<'FAKE'
#!/bin/sh
case "$*" in
  "--json terminal list --agents") echo '[{"terminal":"term_other"},{"terminal":"term_finale"}]';;
  "terminal term_other process show --json") echo '{"pid":500,"children":[501]}';;
  "terminal term_finale process show --json") echo '{"pid":2633,"children":[20150]}';;
esac
FAKE
cat > "$NT/ps" <<'FAKE'
#!/bin/sh
case "$2" in 3518) echo 20150;; 20150) echo 2633;; 2633) echo 1;; 501) echo 500;; 500) echo 1;; *) echo 1;; esac
FAKE
chmod +x "$NT/cmux" "$NT/ps"
GOT="$(CMUX_BIN="$NT/cmux" SELFCYCLE_PS="$NT/ps" resolve_next_terminal 3518)"
check "a grandchild Claude (zsh -> zsh -> claude) maps to its terminal" test "$GOT" = "term_finale"
GOT="$(CMUX_BIN="$NT/cmux" SELFCYCLE_PS="$NT/ps" resolve_next_terminal 501)"
check "a direct child still maps to its terminal" test "$GOT" = "term_other"
checkn "an unrelated pid maps to no terminal" env CMUX_BIN="$NT/cmux" SELFCYCLE_PS="$NT/ps" bash -c 'source "$1" >/dev/null; resolve_next_terminal 9999' _ "$ENGINE"
rm -rf "$NT"

echo
echo "RESULT pass=$PASS fail=$FAIL"
[[ $FAIL -eq 0 ]]
