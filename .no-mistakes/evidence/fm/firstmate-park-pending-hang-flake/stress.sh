#!/usr/bin/env bash
# usage: stress.sh <script> <runs> <loadloops>
s=$1; n=$2; L=$3; pids=()
for i in $(seq "$L"); do ( while :; do :; done ) & pids+=($!); done
pass=0; fail=0
for i in $(seq "$n"); do
  if out=$(bash "$s" 2>&1) && grep -q '^ok' <<<"$out"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL run $i: $(grep -m1 'not ok\|pending-hang' <<<"$out")"; fi
done
kill "${pids[@]}" 2>/dev/null; wait 2>/dev/null
echo "$(basename "$s") load=$L runs=$n pass=$pass fail=$fail"
