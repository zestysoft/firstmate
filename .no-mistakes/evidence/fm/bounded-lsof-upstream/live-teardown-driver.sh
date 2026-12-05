#!/usr/bin/env bash
set -u
. "$1"
EV=$2
fail() { echo "FAIL: $*"; return 1; }
pass() { echo "PASS: $*"; }
spy() {  # <case_dir> <mode: whole-hangs|all-hang>
  cat > "$1/fakebin/lsof" <<SH
#!/usr/bin/env bash
printf '%s lsof %s\n' "\$(date +%T)" "\$*" >> "$1/lsof-calls.log"
case " \$* " in
  *" -p "*) [ "$2" = all-hang ] && { echo "  -> simulated NAS stall (sleep 60)" >> "$1/lsof-calls.log"; exec sleep 60; }
            exec /usr/sbin/lsof "\$@" ;;
esac
echo "  -> WHOLE-SYSTEM lsof requested: simulated NAS stall" >> "$1/lsof-calls.log"; exec sleep 60
SH
  chmod +x "$1/fakebin/lsof"
}
report() { # name case rc elapsed
  { echo "=== $1 (rc=$3, ${4}s)"; echo "--- lsof calls:"; cat "$2/lsof-calls.log" 2>/dev/null || echo "(none)"; echo "--- teardown stderr:"; cat "$2/stderr"; } > "$EV/$1.log"
}
which_s=${3:-all}

if [ "$which_s" = all ] || [ "$which_s" = s1 ]; then
c=$(make_case live-s1); write_meta "$c" no-mistakes ship; land_shippable_commit "$c"; spy "$c" whole-hangs
pid=$(spawn_orphan_sleeper "$c/wt"); sleep 0.3
st=$SECONDS; rc=0; FM_LSOF_TIMEOUT_SECS=5 run_teardown "$c" >"$c/stdout" 2>"$c/stderr" || rc=$?; el=$((SECONDS-st))
report s1-reap-with-real-lsof "$c" $rc $el
alive=no; kill -0 "$pid" 2>/dev/null && { alive=yes; kill -KILL $pid; }
echo "s1 rc=$rc elapsed=$el leaked_alive=$alive wt_exists=$([ -d "$c/wt" ] && echo yes || echo no) whole_calls=$(grep -c WHOLE "$c/lsof-calls.log")"
fi

if [ "$which_s" = all ] || [ "$which_s" = s2 ]; then
c=$(make_case live-s2); write_meta "$c" no-mistakes ship; land_shippable_commit "$c"; spy "$c" all-hang
pid=$(spawn_orphan_sleeper "$c/wt"); sleep 0.3
st=$SECONDS; rc=0; FM_LSOF_TIMEOUT_SECS=3 run_teardown "$c" >"$c/stdout" 2>"$c/stderr" || rc=$?; el=$((SECONDS-st))
report s2-stalled-read-keeps-work "$c" $rc $el
alive=no; kill -0 "$pid" 2>/dev/null && { alive=yes; kill -KILL $pid; }
echo "s2 rc=$rc elapsed=$el leaked_alive=$alive wt_exists=$([ -d "$c/wt" ] && echo yes || echo no) meta=$([ -f "$c/state/task-x1.meta" ] && echo yes || echo no)"
fi

if [ "$which_s" = all ] || [ "$which_s" = s3 ]; then
c=$(make_case live-s3); write_meta "$c" no-mistakes ship; land_shippable_commit "$c"; add_lock_aware_treehouse "$c"; spy "$c" whole-hangs
mkdir -p "$c/hooks"; printf '#!/bin/sh\nsleep 45\n' > "$c/hooks/pre-commit"; chmod +x "$c/hooks/pre-commit"
( sleep 45 | ( cd "$c/wt" && exec git cat-file --batch ) ) </dev/null >"$c/git-holder.out" 2>&1 &
gpid=$!; lock=$(git_index_lock_path "$c/wt"); mkdir -p "$(dirname "$lock")"; : > "$lock"; touch -t 200001010000 "$lock"; sleep 2; ps -o pid,comm,command -p "$(pgrep -f 'git cat-file --batch' | tr '\n' ',' | sed 's/,$//')"
cat "$c/git-holder.out"; git -C "$c/wt" status --short; echo "s3 lock_present_before=$([ -e "$lock" ] && echo yes || echo no) git_holder_pid=$gpid"
st=$SECONDS; rc=0; FM_LSOF_TIMEOUT_SECS=5 FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 run_teardown "$c" >"$c/stdout" 2>"$c/stderr" || rc=$?; el=$((SECONDS-st))
report s3-live-git-holder-keeps-lock "$c" $rc $el
echo "s3 rc=$rc elapsed=$el lock_kept=$([ -e "$lock" ] && echo yes || echo no) wt_exists=$([ -d "$c/wt" ] && echo yes || echo no) whole_calls=$(grep -c WHOLE "$c/lsof-calls.log")"
pkill -f "sleep 45" 2>/dev/null; kill $gpid 2>/dev/null; wait $gpid 2>/dev/null; rm -f "$lock"
fi

if [ "$which_s" = all ] || [ "$which_s" = s4 ]; then
c=$(make_case live-s4); write_meta "$c" no-mistakes ship; land_shippable_commit "$c"; add_lock_aware_treehouse "$c"; spy "$c" whole-hangs
lock=$(git_index_lock_path "$c/wt"); mkdir -p "$(dirname "$lock")"; : > "$lock"; touch -t 200001010000 "$lock"
st=$SECONDS; rc=0; FM_LSOF_TIMEOUT_SECS=5 FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 run_teardown "$c" >"$c/stdout" 2>"$c/stderr" || rc=$?; el=$((SECONDS-st))
report s4-orphaned-lock-recovered "$c" $rc $el
echo "s4 rc=$rc elapsed=$el lock_removed=$([ -e "$lock" ] && echo no || echo yes) whole_calls=$(grep -c WHOLE "$c/lsof-calls.log")"
fi
