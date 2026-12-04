#!/usr/bin/env bash
# Live driver: real bin/fm-procevent.sh against disposable lab homes.
set -u
ROOT=$1; WORK=$2
export FM_PROCEVENT_CLAIM_ROOT="$WORK/claims"
BLOCKER="$WORK/blocker.sh"
cat > "$BLOCKER" <<'B'
#!/usr/bin/env bash
t=$1; shift; while [ ! -e "$t" ]; do [ "$SECONDS" -lt 60 ] || exit 75; sleep 0.05; done; printf '%s\n' "$@"
B
chmod +x "$BLOCKER"
pe() { env -u FM_CONFIG_OVERRIDE -u FM_STATE_OVERRIDE FM_HOME="$1" "$ROOT/bin/fm-procevent.sh" "${@:2}"; }
rows() { [ -e "$1/state/.wake-queue" ] && grep -c . "$1/state/.wake-queue" || echo 0; }
marker() { cat "$1/state/.watcher-down" 2>/dev/null | tr '\n' ' ' || echo none; }

run_mode() {  # <label> <optin:0|1>
  local label=$1 optin=$2 H="$WORK/lab-$1"
  "$ROOT/bin/fm-lab-home.sh" create "$H" >/dev/null || { echo "lab create failed"; exit 1; }
  rm -f "$H/config/procevent-publish-once"
  [ "$optin" = 1 ] && : > "$H/config/procevent-publish-once"
  echo "=== mode=$label  config/procevent-publish-once present: $([ -e "$H/config/procevent-publish-once" ] && echo yes || echo no)"
  echo "\$ fm-procevent.sh register lavish src-demo -- blocker TRIGGER 'review done'"
  pe "$H" register lavish src-demo -- "$BLOCKER" "$WORK/trig-$label" "review done"
  pe "$H" reconcile >/dev/null   # starts runner
  for _ in $(seq 1 50); do [ -e "$FM_PROCEVENT_CLAIM_ROOT/src-demo.claim" ] || [ -d "$H/state/procevent" ] && break; sleep 0.1; done
  sleep 1; : > "$WORK/trig-$label"
  for _ in $(seq 1 100); do ls "$H"/state/procevent-inbox/src-demo.*.result >/dev/null 2>&1 && [ "$(rows "$H")" -ge 1 ] && break; sleep 0.1; done
  rm -f "$WORK/trig-$label"
  sleep 1
  echo "captured: $(ls "$H"/state/procevent-inbox/ | tr '\n' ' ')"
  echo "after runner publish: queue rows=$(rows "$H")  watcher-down marker=[$(marker "$H")]"
  for i in 1 2 3; do
    out=$(pe "$H" reconcile); echo "reconcile #$i -> $out | queue rows=$(rows "$H") marker=[$(marker "$H")]"
  done
  echo "-- concurrent: two reconciles at once"
  pe "$H" reconcile >/dev/null & a=$!; pe "$H" reconcile >/dev/null & b=$!; wait $a; wait $b
  echo "queue rows=$(rows "$H") marker=[$(marker "$H")]"
  echo "-- drain queue (row gone, still unhandled)"
  mv "$H/state/.wake-queue" "$H/state/.wake-queue.drained"
  out=$(pe "$H" reconcile); echo "reconcile -> $out | queue rows=$(rows "$H")"
  echo "-- queue contents:"; awk -F '\t' '{print "   kind="$3" key="$4" payload="$5}' "$H/state/.wake-queue"
  seq=$(ls "$H"/state/procevent-inbox/src-demo.*.result | sed 's/.*src-demo\.\([0-9]*\)\.result/\1/' | head -1)
  echo "-- handled acknowledgement for seq $seq, drain, reconcile"
  pe "$H" handled src-demo "$seq"
  mv "$H/state/.wake-queue" "$H/state/.wake-queue.drained2"
  out=$(pe "$H" reconcile); echo "reconcile -> $out | queue rows=$(rows "$H")"
  pe "$H" retire src-demo >/dev/null 2>&1; pe "$H" sweep-home >/dev/null 2>&1
  echo
}
run_mode off 0
run_mode on 1
