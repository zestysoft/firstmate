#!/usr/bin/env bash
# Live drive of bin/fm-procevent.sh reconcile in disposable lab homes.
set -u
ROOT=$1
run_case() {  # <label> <flag:on|off>
  local label=$1 flag=$2 LAB
  LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
  "$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
  export FM_HOME="$LAB" FM_PROCEVENT_CLAIM_ROOT="$LAB/claims"
  unset FM_CONFIG_OVERRIDE FM_STATE_OVERRIDE FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE
  mkdir -p "$LAB/config" "$LAB/claims"
  [ "$flag" = on ] && : > "$LAB/config/procevent-publish-once"
  echo "=== $label (config/procevent-publish-once: $flag) ==="
  pe() { "$ROOT/bin/fm-procevent.sh" "$@"; }
  pe register lavish demo-src -- /bin/sh -c 'printf "real result\n"'
  echo "--- reconcile #1 (starts runner)"; pe reconcile
  for i in $(seq 1 100); do ls "$LAB/state/procevent-inbox/"demo-src.*.result >/dev/null 2>&1 && break; sleep 0.1; done
  echo "captured: $(ls "$LAB/state/procevent-inbox/" | tr '\n' ' ')"
  sleep 0.5
  q() { echo "queue rows: $(wc -l < "$LAB/state/.wake-queue" 2>/dev/null | tr -d ' ')"; awk -F '\t' '{print "  ["$3"] "$4" | "$5}' "$LAB/state/.wake-queue" 2>/dev/null; }
  q; m1=$(cat "$LAB/state/.watcher-down" 2>/dev/null); echo "watcher-down marker: ${m1:-<absent>}"
  seq=$(ls "$LAB/state/procevent-inbox/" | sed -n 's/^demo-src\.\([0-9]*\)\.result$/\1/p' | head -1)
  for n in 2 3; do echo "--- reconcile #$n"; pe reconcile; q; done
  echo "watcher-down marker after repeats: $(cat "$LAB/state/.watcher-down" 2>/dev/null || echo '<absent>') (unchanged=$([ "$m1" = "$(cat "$LAB/state/.watcher-down" 2>/dev/null)" ] && echo yes || echo no))"
  echo "--- drain queue (simulate wake consumed), reconcile #4"
  : > "$LAB/state/.wake-queue"; pe reconcile; q
  echo "--- handled demo-src $seq; drain; reconcile #5"
  pe handled demo-src "$seq"; : > "$LAB/state/.wake-queue"; pe reconcile; q
  pe retire demo-src >/dev/null 2>&1
  "$ROOT/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1; rm -rf "$LAB"
  echo
}
run_case "DEFAULT" off
run_case "OPT-IN" on
