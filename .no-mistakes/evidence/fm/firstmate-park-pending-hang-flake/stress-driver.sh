#!/usr/bin/env bash
# usage: stress-driver.sh <variant old|new> <rounds> <parallel> <load-loops>
set -u
v=$1 r=$2 p=$3 L=$4 pass=0 failn=0
lp=(); for ((k=0;k<L;k++)); do perl -e '1 while 1' & lp+=($!); done
trap '[ ${#lp[@]} -eq 0 ] || kill "${lp[@]}" 2>/dev/null' EXIT
for ((i=1;i<=r;i++)); do pids=()
  for ((j=1;j<=p;j++)); do TMPDIR=$(mktemp -d) bash tests/zz-$v-pendinghang.test.sh > /tmp/pr.$v.$i.$j 2>&1 & pids+=($!); done
  wait "${pids[@]}"
  for ((j=1;j<=p;j++)); do
    if grep -q '^ok -' /tmp/pr.$v.$i.$j; then pass=$((pass+1)); else failn=$((failn+1)); grep -h 'pending-hang' /tmp/pr.$v.$i.$j | head -1; fi
    rm -f /tmp/pr.$v.$i.$j; done
done
echo "[variant=$v load_loops=$L runs=$((r*p))] pass=$pass fail=$failn"
