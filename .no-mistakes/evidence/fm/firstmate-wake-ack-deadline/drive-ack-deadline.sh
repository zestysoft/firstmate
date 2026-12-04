#!/usr/bin/env bash
# Live driver: real bin/fm-watch.sh + bin/fm-wake-drain.sh against a disposable lab FM_HOME.
set -u
REPO=$1
ONLY=${2:-all}
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX TMUX_PANE
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$REPO/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/tmux"
export FM_HOME="$LAB" TMUX_TMPDIR="$LAB/tmux"
tmux -L fm-lab new-session -d -s primary 'sleep 900'
STATE="$LAB/state"; Q="$STATE/.wake-queue"; M="$STATE/.watcher-down"
cleanup() { tmux -L fm-lab kill-server 2>/dev/null; rm -rf "$LAB"; }
trap cleanup EXIT
reset_home() { rm -rf "$STATE"/.wake-queue* "$STATE"/.watcher-down* "$STATE"/.watch* "$LAB/config/wake-ack-deadline"; }
backdate() { touch -t "$(date -r $(( $(date +%s) - $1 )) +%Y%m%d%H%M.%S)" "$M"; }
present() {  # queue a real wake and present it via the real drain
  ( . "$REPO/bin/fm-wake-lib.sh"; fm_wake_append signal t1.status "signal: t1 finished; land it" )
  ERR=$("$REPO/bin/fm-wake-drain.sh" 2>&1 >/dev/null)
  echo "  drain stderr: $ERR"
  ACK=$(printf '%s\n' "$ERR" | sed -n 's/^WAKE_ACK_REQUIRED: *//p')
  GEN=$(printf '%s\n' "$ERR" | sed -n 's/.*--recovery-generation \([A-Za-z0-9._-]*\)$/\1/p')
  SEQ=$(printf '%s\n' "$ERR" | sed -n 's/.*--ack-through \([0-9]*\) .*/\1/p')
}
run_watch() {  # <secs> [successor]: run the real watcher, report exit/out
  local secs=$1 succ=${2:-0} out="$LAB/w.out" pid i=0
  env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_WATCH_HANDLING_SUCCESSOR=$succ \
    "$REPO/bin/fm-watch.sh" > "$out" 2>"$LAB/w.err" &
  pid=$!
  while kill -0 $pid 2>/dev/null && [ $i -lt $((secs*10)) ]; do sleep 0.1; i=$((i+1)); done
  echo "  marker while watcher alive (before stop): $(cat "$M" 2>/dev/null || echo '<none>')"
  if kill -0 $pid 2>/dev/null; then kill -TERM $pid; wait $pid 2>/dev/null; echo "  watcher: still running after ${secs}s (silent, killed)"; else wait $pid; echo "  watcher: exited rc=$? after ~$((i/10))s"; fi
  echo "  watcher stdout: $(tr '\n' '|' < "$out")"
}
show() { echo "  marker=$(cat "$M" 2>/dev/null || echo '<none>')  queued_rows=$(cat "$Q" 2>/dev/null | grep -c . || true)"; }

if [ "$ONLY" = base ]; then
echo "== S0 BASE COMMIT: deadline=60 configured, episode 120s old, handling successor"
reset_home; present; echo 60 > "$LAB/config/wake-ack-deadline"; backdate 120; run_watch 8 1; show
exit 0
fi
echo "== S1 reproduce: no deadline configured, presented wake never acked, marker 2h old"
reset_home; present; show; backdate 7200
echo " -- handling successor"; run_watch 6 1; show
echo " -- (fresh) normal watcher start"; reset_home; present; backdate 7200; run_watch 6; show

[ "$ONLY" = all ] || exit 0
echo "== S2 adversarial: invalid deadline file ('soon') keeps the unbounded default"
reset_home; present; backdate 7200; echo soon > "$LAB/config/wake-ack-deadline"
run_watch 6 1; show

echo "== S3 adversarial: deadline=60 but episode only 5s old -> still waits"
reset_home; present; echo 60 > "$LAB/config/wake-ack-deadline"; backdate 5
run_watch 6 1; show

echo "== S4 deadline=60, episode 120s old, handling successor -> visible re-present on same generation"
reset_home; present; echo 60 > "$LAB/config/wake-ack-deadline"; G1=$GEN; A1=$ACK; backdate 120
run_watch 20 1; show
echo " -- the re-presented drain the primary would run:"
"$REPO/bin/fm-wake-drain.sh" 2>&1 | sed 's/^/  | /'
echo " -- original ack command from first presentation: $A1"
"$REPO/bin/fm-wake-drain.sh" --ack-through "$SEQ" --recovery-generation "$G1" >/dev/null 2>&1; echo "  ack rc=$?"; show

echo "== S5 deadline=60, normal (non-successor) watcher start over overdue presented wake"
reset_home; present; echo 60 > "$LAB/config/wake-ack-deadline"; backdate 120
run_watch 20 0; show

echo "== S6 stuck handling marker with empty queue expires (no manual removal)"
reset_home; present; "$REPO/bin/fm-wake-drain.sh" --ack-through "$SEQ" --recovery-generation "$GEN" >/dev/null 2>&1
printf 'announced:handling:%s\n' "$GEN" > "$M"; echo 60 > "$LAB/config/wake-ack-deadline"; backdate 120; show
run_watch 6 1; show
echo " -- late ack of the expired episode:"; "$REPO/bin/fm-wake-drain.sh" --ack-through "$SEQ" --recovery-generation "$GEN" 2>&1 | sed 's/^/  | /'; echo "  late ack rc=${PIPESTATUS[0]}"

echo "== S7 adversarial: overdue downtime episode with empty queue is NOT retired"
reset_home; printf 'announced:downtime:g.9.zzz\n' > "$M"; echo 60 > "$LAB/config/wake-ack-deadline"; backdate 120
run_watch 6 1; show
