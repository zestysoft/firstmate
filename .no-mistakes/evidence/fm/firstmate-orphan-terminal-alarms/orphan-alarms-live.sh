#!/usr/bin/env bash
# Live driver: real Herdr lab session + real fm-watch.sh event_wait_or_sleep /
# handle_push_transition, lab FM_HOME. Usage: orphan-alarms-live.sh <worktree>
set -u
ROOT=$1
fail() { printf 'FAIL - %s\n' "$1"; RESULT=1; }
pass() { printf 'PASS - %s\n' "$1"; }
RESULT=0
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane
SESSION="fm-lab-orphan-$$"
export HERDR_SESSION="$SESSION"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null || { echo "lab home create failed"; exit 1; }
cleanup_all() { herdr_safe_stop_and_delete "$SESSION"; rm -rf "$LAB"; }
trap cleanup_all EXIT
fm_herdr_lab_prepare "$SESSION" || { echo "lab prepare failed"; exit 1; }
echo "herdr: $(herdr --version | head -1); lab session: $SESSION; lab home: $LAB"

env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE true
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$LAB"
# Load the real watcher functions (source guard returns before the lock/loop).
. "$ROOT/bin/fm-watch.sh"
echo "watcher STATE=$STATE CONFIG=$CONFIG"
WAKES="$LAB/wakes"; : > "$WAKES"
wake() { printf '%s\n' "$1" >> "$WAKES"; return 0; }
POLL=10
fm_backend_source herdr || { echo source failed; exit 1; }

CONTAINER_RAW=$(fm_backend_herdr_container_ensure /tmp) || { echo container failed; exit 1; }
CONTAINER=${CONTAINER_RAW%%$'\t'*}; SEEDED=${CONTAINER_RAW#*$'\t'}
mkpane() { # <name> -> pane id
  local ids tab pane
  ids=$(fm_backend_herdr_create_task "$CONTAINER" "$1" /tmp "$SEEDED") || return 1
  read -r tab pane <<<"$ids"; SEEDED=; echo "$pane"
}
reset() { rm -f "$STATE"/*.meta "$STATE"/.wake-queue* "$STATE"/.watch-triage.log "$STATE"/.herdr-escalated-* ; : > "$WAKES"; _event_cap_key=; _event_cap_ok=0; _event_cap_fails=0; }
stale_rows() { awk -F '\t' -v w="$1" '$3=="stale" && $4==w' "$STATE/.wake-queue" 2>/dev/null; }
report() { fm_herdr_lab_cli "$SESSION" pane report-agent "$1" --source fm-orphan-test --agent claude --state "$2" >/dev/null 2>&1; }

# drive <pane> <task> <retire:0|1> : record task for pane, open the real watcher
# wait, optionally remove the task record mid-wait, then drive idle->blocked.
drive() {
  local pane=$1 task=$2 retire=$3
  report "$pane" idle
  printf 'window=%s\nbackend=herdr\nkind=ship\n' "$SESSION:$pane" > "$STATE/$task.meta"
  ( sleep 1.5
    [ "$retire" = 1 ] && rm -f "$STATE/$task.meta"
    sleep 0.3; report "$pane" blocked ) &
  local bg=$!
  event_wait_or_sleep
  wait "$bg"
}
show() {
  echo "  wake-queue:"; sed 's/^/    /' "$STATE/.wake-queue" 2>/dev/null
  echo "  wakes:"; sed 's/^/    /' "$WAKES"
  echo "  triage log:"; sed 's/^/    /' "$STATE/.watch-triage.log" 2>/dev/null
  echo "  dedupe markers: $(cd "$STATE" && ls -a | grep herdr-escalated | tr '\n' ' ')"
}

P1=$(mkpane fm-orph1); P2=$(mkpane fm-orph2); P3=$(mkpane fm-orph3)
echo "panes: $P1 $P2 $P3"

echo; echo "== S2: flag ON, task torn down while wait open -> leftover edge is only logged"
reset; : > "$CONFIG/orphan-terminal-alarms"
drive "$P1" orph1 1; show
W="$SESSION:$P1"
[ -z "$(stale_rows "$W")" ] && [ ! -s "$STATE/.wake-queue" ] || fail "S2 leftover endpoint queued a stall"
[ ! -s "$WAKES" ] || fail "S2 leftover endpoint woke supervisor"
grep -q "absorbed push blocked (leftover endpoint, no task record): $W" "$STATE/.watch-triage.log" 2>/dev/null || fail "S2 no triage log line"
ls -a "$STATE" | grep -q herdr-escalated || fail "S2 dedupe marker not committed"
[ $RESULT = 0 ] && pass "S2 flag on: retired endpoint edge from real herdr logged+committed, no stall, no wake"

echo; echo "== S3: flag ON, live task -> blocked edge still stalls"
R0=$RESULT; reset; : > "$CONFIG/orphan-terminal-alarms"
drive "$P2" orph2 0; show
W="$SESSION:$P2"
[ -n "$(stale_rows "$W")" ] || fail "S3 live task did not stall"
[ "$(wc -l < "$WAKES" | tr -d ' ')" = 1 ] || fail "S3 live task wake count != 1"
grep -q leftover "$STATE/.watch-triage.log" 2>/dev/null && fail "S3 live task misclassified as leftover"
[ $RESULT = $R0 ] && pass "S3 flag on: live task blocked edge still raises stale wake"

echo; echo "== S4: flag OFF (default), task torn down while wait open -> stall as before"
R0=$RESULT; reset; rm -f "$CONFIG/orphan-terminal-alarms"
drive "$P3" orph3 1; show
W="$SESSION:$P3"
[ -n "$(awk -F '\t' '$3=="stale"' "$STATE/.wake-queue" 2>/dev/null)" ] || fail "S4 flag off did not stall"
[ "$(wc -l < "$WAKES" | tr -d ' ')" = 1 ] || fail "S4 flag off wake count != 1"
grep -q leftover "$STATE/.watch-triage.log" 2>/dev/null && fail "S4 flag off still skipped"
[ $RESULT = $R0 ] && pass "S4 flag off: same retired-endpoint edge raises the stall unchanged"

echo; echo "overall: $([ $RESULT = 0 ] && echo PASS || echo FAIL)"
exit $RESULT
