#!/usr/bin/env bash
set -u
ROOT=$PWD
EV=~/.no-mistakes/evidence/01M94880WY66HNGEQ1H2XBDGHG
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); rmdir "$LAB"
bin/fm-lab-home.sh create "$LAB" >/dev/null || exit 1
TD=$(bin/fm-lab-home.sh tmux-dir "$LAB")
export TMUX_TMPDIR="$TD"; unset TMUX
SOCK="$TD/tmux-$(id -u)/default"
cleanup(){ [ -S "$SOCK" ] && tmux -S "$SOCK" kill-server 2>/dev/null; bin/fm-lab-home.sh teardown "$LAB" >/dev/null 2>&1; rm -rf "$LAB"; }
trap cleanup EXIT
tmux new-session -d -s lab -n live 'sleep 600'
LIVEPANE=$(tmux list-panes -t lab -F '#{pane_id}' | head -1)
. bin/fm-wake-lib.sh 2>/dev/null
axi(){ FM_HOME="$LAB" "$ROOT/bin/fm-tasks-axi.sh" "$@" >/dev/null || echo "axi $* failed"; }
OLD=$(( $(date +%s) - 7200 ))
age(){ for f in "$LAB/state/$1.meta" "$LAB/state/$1.status"; do [ -e "$f" ] && touch -t "$(date -r $OLD +%Y%m%d%H%M.%S)" "$f"; done; }
# dead worker: endpoint pane does not exist on the live tmux server
axi add deadwkr "Dead worker" --kind ship --repo demo; axi start deadwkr
printf 'window=%%999\nbackend=tmux\nkind=ship\nmode=no-mistakes\nyolo=off\n' > "$LAB/state/deadwkr.meta"
echo "working [at=$OLD]: mid-task" > "$LAB/state/deadwkr.status"; age deadwkr
# no task record
axi add norecord "No record" --kind ship --repo demo; axi start norecord
# queued dispatchable
axi add nextup "Next up" --repo demo
# captain-held in flight
axi add heldrow "Held" --kind ship --repo demo; axi start heldrow
printf 'window=%%999\nbackend=tmux\nkind=ship\nmode=no-mistakes\nyolo=off\n' > "$LAB/state/heldrow.meta"; age heldrow
axi hold heldrow --kind captain --reason "captain call"
# fresh (grace) row with a live pane
axi add fresh "Fresh" --kind ship --repo demo; axi start fresh
printf '%s\n' "window=$LIVEPANE" backend=tmux kind=ship mode=no-mistakes yolo=off > "$LAB/state/fresh.meta"
echo "working [at=$(date +%s)]: just started" > "$LAB/state/fresh.status"
echo "== tmux panes on private lab server: $(tmux list-panes -a -F '#{pane_id}' | tr '\n' ' ')"
echo "== fm-progress-sweep.sh --all (real tasks-axi, real tmux, lab home)"
env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE FM_HOME="$LAB" bin/fm-progress-sweep.sh --all; echo "exit=$?"
echo "== fm-progress-sweep.sh (orphans only)"
FM_HOME="$LAB" bin/fm-progress-sweep.sh; echo "exit=$?"
echo "== bad usage"; FM_HOME="$LAB" bin/fm-progress-sweep.sh --bogus; echo "exit=$?"
settle(){
  for f in "$LAB/state"/*.status; do FM_STATE_OVERRIDE="$LAB/state" bash -c '. "$1"; fm_wake_status_mark_current "$2" "$3"' _ "$ROOT/bin/fm-wake-lib.sh" "$LAB/state" "$f"; done
  ( export FM_HOME="$LAB" FM_STATE_OVERRIDE="$LAB/state"; . "$ROOT/bin/fm-watch.sh"; heartbeat_scan_finds_actionable || :; mark_all_captain_relevant_surfaced ) >/dev/null 2>&1
}
run_watch(){ # one heartbeat
  settle
  rm -f "$LAB/state/.wake-queue"
  printf '3\n' > "$LAB/state/.heartbeat-streak"; touch "$LAB/state/.last-heartbeat"
  touch -t "$(date -r $(( $(date +%s) - 30 )) +%Y%m%d%H%M.%S)" "$LAB/state/.last-heartbeat"
  FM_HOME="$LAB" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    bin/fm-watch.sh > "$LAB/watch.out" 2>"$LAB/watch.err" & local pid=$! i=0
  while [ $i -lt 200 ] && kill -0 $pid 2>/dev/null; do
    [ "$(cat "$LAB/state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 4 ] && break; sleep 0.1; i=$((i+1)); done
  if kill -0 $pid 2>/dev/null; then echo "watcher still running (absorbed heartbeat), streak=$(cat $LAB/state/.heartbeat-streak)"; kill $pid; wait $pid 2>/dev/null
  else wait $pid; echo "watcher exited rc=$? (woke)"; fi
  echo "-- watcher stdout:"; cat "$LAB/watch.out"
  echo "-- progress rows in .wake-queue:"; awk -F '\t' '$4 ~ /^progress-/ {print $3"\t"$4"\t"$5}' "$LAB/state/.wake-queue" 2>/dev/null
  echo "-- streak: $(cat $LAB/state/.heartbeat-streak)"
}
if [ "${MODE:-off}" = on ]; then : > "$LAB/config/progress-sweep"; echo; echo "== fresh lab: fm-watch.sh heartbeat WITH config/progress-sweep"; run_watch
else echo; echo "== fresh lab: fm-watch.sh heartbeat WITHOUT config/progress-sweep"; run_watch; fi
