#!/usr/bin/env bash
# Live drive of bin/fm-lock-lib.sh against real ps/lsof/git in a throwaway repo.
set -u
WT=$1
. "$WT/bin/fm-lock-lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-lock-live.XXXXXX")
trap 'kill $GITPID 2>/dev/null; rm -rf "$T"' EXIT
git init -q "$T/repo"; cd "$T/repo"; echo a > f; git add f; git -c user.name=t -c user.email=t@t commit -qm init
# wrap real lsof to log argv
mkdir "$T/bin"; REAL_LSOF=$(command -v lsof)
cat > "$T/bin/lsof" <<W
#!/bin/sh
echo "lsof \$*" >> "$T/lsof.log"
exec $REAL_LSOF "\$@"
W
chmod +x "$T/bin/lsof"; export PATH="$T/bin:$PATH"

echo "== S1: orphaned index.lock (no holder), aged 120s, min age 60"
touch "$T/repo/.git/index.lock"; touch -t "$(date -v-2M +%Y%m%d%H%M.%S)" "$T/repo/.git/index.lock"
fm_lock_is_provably_stale "$T/repo/.git/index.lock" "$T/repo" 60; echo "stale-rc=$? (expect 0 = provably stale)"

echo "== S2: same orphan but too young (age<min 600)"
fm_lock_is_provably_stale "$T/repo/.git/index.lock" "$T/repo" 600; echo "stale-rc=$? (expect 1 = keep)"
rm -f "$T/repo/.git/index.lock"

echo "== S3: real 'git commit' (blocked in editor, cwd in worktree, NOT a task candidate pid) is alive while an aged index.lock exists"
echo b >> f; git add f
( GIT_EDITOR="sh -c 'sleep 40' --" git -c user.name=t -c user.email=t@t commit -q >/dev/null 2>&1 ) & GITPID=$!
for i in $(seq 1 50); do [ -e .git/index.lock ] && break; sleep 0.1; done
:
touch -t "$(date -v-5M +%Y%m%d%H%M.%S)" .git/index.lock
echo "live git pids: $(fm_lock_git_pids | tr '\n' ' ')"
FM_LOCK_HOLDER_PIDS="" fm_lock_is_provably_stale "$T/repo/.git/index.lock" "$T/repo" 60; echo "stale-rc=$? (expect 1 = live holder, keep)"
pkill -P $GITPID 2>/dev/null; kill $GITPID 2>/dev/null; pkill -f "sleep 40" 2>/dev/null; wait 2>/dev/null
rm -f .git/index.lock

echo "== S4: unreadable process table (ps hangs past 5s bound) keeps lock"
touch .git/index.lock; touch -t "$(date -v-5M +%Y%m%d%H%M.%S)" .git/index.lock
mkdir "$T/hang"; printf '#!/bin/sh\nexec sleep 30\n' > "$T/hang/ps"; chmod +x "$T/hang/ps"
s=$(date +%s); PATH="$T/hang:$PATH" fm_lock_is_provably_stale "$T/repo/.git/index.lock" "$T/repo" 60; rc=$?; echo "stale-rc=$rc elapsed=$(( $(date +%s)-s ))s (expect 1 = keep, bounded)"
ls .git/index.lock && echo "lock still present"

echo "== S5: every lsof call was pid-scoped (no whole-system lsof)"
cat "$T/lsof.log"
if grep -v -- ' -p ' "$T/lsof.log"; then echo "FAIL: unscoped lsof"; else echo "OK: all lsof calls carry -a -p <pids>"; fi
