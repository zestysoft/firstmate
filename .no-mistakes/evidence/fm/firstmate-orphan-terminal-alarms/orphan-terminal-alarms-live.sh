#!/usr/bin/env bash
# Live driver for config/orphan-terminal-alarms against a REAL Herdr lab session.
# Each scenario: real fm-lab-* Herdr session, real task pane, real report-agent
# idle->blocked edge captured by the production fm_backend_herdr_wait_transition
# subscriber, then the production handle_push_transition (bin/fm-push-transition-lib.sh)
# acting on that real record in a disposable state/config dir.
# Usage: orphan-terminal-alarms-live.sh <worktree>
set -u
ROOT=$1
cd "$ROOT" || exit 1
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane
SESSION="fm-lab-orphan-$$"
export HERDR_SESSION="$SESSION"
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/fm-orphan.XXXXXX")
cleanup_all() { rm -rf "$SCRATCH"; herdr_safe_stop_and_delete "$SESSION"; }
trap cleanup_all EXIT
FAILS=0
ok() { printf 'PASS - %s\n' "$1"; }
bad() { printf 'FAIL - %s\n' "$1"; FAILS=$((FAILS+1)); }

fm_herdr_lab_prepare "$SESSION" || { echo "FAIL - could not prepare lab"; exit 1; }
. "$ROOT/bin/fm-backend.sh"
fm_backend_source herdr || exit 1
echo "herdr: $(herdr --version | head -1); session: $SESSION"
fm_backend_herdr_events_capable "$SESSION" || { echo "FAIL - herdr not events capable"; exit 1; }
CONTAINER_RAW=$(fm_backend_herdr_container_ensure /tmp) || exit 1
CONTAINER=${CONTAINER_RAW%%$'\t'*}; SEEDED=${CONTAINER_RAW#*$'\t'}

export STATE="$SCRATCH/state" FM_STATE_OVERRIDE="$SCRATCH/state" FM_ROOT_OVERRIDE="$ROOT"
mkdir -p "$STATE"
. "$ROOT/bin/fm-push-transition-lib.sh"
WAKES="$SCRATCH/wakes"
wake() { printf '%s\n' "$1" >> "$WAKES"; return 0; }

n=0
fm_write_meta() { local f=$1; shift; printf '%s\n' "$@" > "$f"; }
# new_pane -> prints pane id, registers idle
new_pane() {
  local ids tab pane
  ids=$(fm_backend_herdr_create_task "$CONTAINER" "fm-orph$n" /tmp "$SEEDED") || return 1
  read -r tab pane <<<"$ids"
  fm_herdr_lab_cli "$SESSION" pane report-agent "$pane" --source fm-orphan-test --agent claude --state idle >/dev/null 2>&1 || return 1
  printf '%s' "$pane"
}
# drive <pane> <remove-meta-during-wait 0|1> -> sets REC
drive() {
  local pane=$1 rm_meta=$2 out="$SCRATCH/out" rcf="$SCRATCH/rc"
  : > "$out"; : > "$rcf"
  ( fm_backend_herdr_wait_transition "$SESSION" 10 "$STATE" "$SESSION:$pane" > "$out"; echo $? > "$rcf" ) &
  local w=$!
  sleep 0.7
  [ "$rm_meta" = 1 ] && { rm -f "$STATE/task$n.meta"; echo "  (task record task$n.meta removed while the bounded wait was open)"; }
  fm_herdr_lab_cli "$SESSION" pane report-agent "$pane" --source fm-orphan-test --agent claude --state blocked >/dev/null 2>&1
  wait "$w"
  REC=$(cat "$out"); echo "  real wait_transition rc=$(cat "$rcf") to=$(fm_transition_to_status "$REC") pane=$(fm_transition_pane_id "$REC")"
}
reset() { rm -f "$STATE"/.wake-queue "$STATE"/.watch-triage.log "$STATE"/.herdr-escalated-* "$WAKES"; }
stale_for() { awk -F '\t' -v w="$1" '$3=="stale" && $4==w' "$STATE/.wake-queue" 2>/dev/null; }
show() {
  echo "  --- .wake-queue:"; sed 's/^/    /' "$STATE/.wake-queue" 2>/dev/null
  echo "  --- wakes:"; sed 's/^/    /' "$WAKES" 2>/dev/null
  echo "  --- .watch-triage.log:"; sed 's/^/    /' "$STATE/.watch-triage.log" 2>/dev/null
  echo "  --- dedupe markers:"; ls -A "$STATE" | grep herdr-escalated | sed 's/^/    /'
}

export CONFIG="$SCRATCH/config"; mkdir -p "$CONFIG"

echo; echo "=== S1: flag ON, live task window goes blocked -> still a stall"
: > "$CONFIG/orphan-terminal-alarms"; reset
n=$((n+1)); P=$(new_pane) || exit 1; W="$SESSION:$P"
fm_write_meta "$STATE/task$n.meta" "window=$W" "backend=herdr" "kind=ship"
drive "$P" 0
handle_push_transition herdr "$SESSION" "$REC"; show
[ -n "$(stale_for "$W")" ] && [ "$(wc -l < "$WAKES" | tr -d ' ')" = 1 ] && ok "S1 live task still alarms with flag on" || bad "S1"

echo; echo "=== S2: flag ON, task torn down while wait open, leftover pane goes blocked -> logged only"
reset
n=$((n+1)); P=$(new_pane) || exit 1; W="$SESSION:$P"
fm_write_meta "$STATE/task$n.meta" "window=$W" "backend=herdr" "kind=ship"
drive "$P" 1
handle_push_transition herdr "$SESSION" "$REC"; show
if [ -z "$(stale_for "$W")" ] && [ ! -s "$STATE/.wake-queue" ] && [ ! -s "$WAKES" ] \
  && grep -q "leftover endpoint, no task record): $W" "$STATE/.watch-triage.log" \
  && ls -A "$STATE" | grep -q herdr-escalated; then ok "S2 leftover endpoint absorbed (no stall/wake, logged, committed)"; else bad "S2"; fi

echo; echo "=== S3: flag ON, another task's record exists but not for this pane (adversarial) -> still no stall"
reset
fm_write_meta "$STATE/other.meta" "window=$SESSION:not-this-pane" "backend=herdr" "kind=ship"
n=$((n+1)); P=$(new_pane) || exit 1; W="$SESSION:$P"
fm_write_meta "$STATE/task$n.meta" "window=$W" "backend=herdr" "kind=ship"
drive "$P" 1
handle_push_transition herdr "$SESSION" "$REC"; show
if [ ! -s "$STATE/.wake-queue" ] && [ ! -s "$WAKES" ] && grep -q "leftover endpoint" "$STATE/.watch-triage.log"; then ok "S3 unrelated record does not make leftover look owned"; else bad "S3"; fi
rm -f "$STATE/other.meta"

echo; echo "=== S4: flag OFF (default), same torn-down leftover pane -> stall exactly as before"
rm -f "$CONFIG/orphan-terminal-alarms"; reset
n=$((n+1)); P=$(new_pane) || exit 1; W="$SESSION:$P"
fm_write_meta "$STATE/task$n.meta" "window=$W" "backend=herdr" "kind=ship"
drive "$P" 1
handle_push_transition herdr "$SESSION" "$REC"; show
if [ -n "$(stale_for "$W")" ] && [ "$(wc -l < "$WAKES" | tr -d ' ')" = 1 ] && ! grep -q "leftover endpoint" "$STATE/.watch-triage.log" 2>/dev/null; then ok "S4 default-off unchanged: leftover still stalls"; else bad "S4"; fi

echo; echo "RESULT: $FAILS failure(s)"
cleanup_all; trap - EXIT
herdr session list 2>/dev/null | grep -c "$SESSION" | sed 's/^/lab sessions remaining: /'
exit "$FAILS"
