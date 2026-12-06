#!/usr/bin/env bash
# Live drive of bin/fm-fleet-sync.sh with real git/ps/lsof against a throwaway FM_HOME.
set -u
ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-fleet-live.XXXXXX"); HOLD=''
trap '[ -n "$HOLD" ] && { pkill -P "$HOLD" 2>/dev/null; kill "$HOLD" 2>/dev/null; }; rm -rf "$T"' EXIT
build() { # name
  local w="$T/work-$1" r="$T/remotes/$1.git" c="$T/home/projects/$1"
  mkdir -p "$T/remotes" "$T/home/projects"
  git init -q "$w"; git -C "$w" symbolic-ref HEAD refs/heads/main
  echo v0 > "$w/f"; git -C "$w" add f; git -C "$w" -c user.name=t -c user.email=t@t commit -qm C0
  git clone -q --bare "$w" "$r"; git -C "$w" remote add origin "file://$r"
  git -C "$w" push -q -u origin main; git -C "$w" push -q origin main:refs/heads/feature
  git clone -q "file://$r" "$c"; git -C "$c" branch -q feature origin/feature
  echo v1 > "$w/f"; git -C "$w" -c user.name=t -c user.email=t@t commit -qam C1
  git -C "$w" push -q origin main; git -C "$w" push -q origin --delete feature
  git -C "$c" pack-refs --all
  : > "$c/.git/packed-refs.lock"; touch -t "$(date -v-10M +%Y%m%d%H%M.%S)" "$c/.git/packed-refs.lock"
}
run() { env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  FM_HOME="$T/home" FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRIES=2 FM_FLEET_SYNC_PACKED_REFS_LOCK_RETRY_WAIT_SECS=0 \
  FM_FLEET_SYNC_PACKED_REFS_LOCK_AGE_SECS=60 "$ROOT/bin/fm-fleet-sync.sh" "$@"; }

echo "== F1: orphaned 10-minute-old packed-refs.lock, no live git process in the clone"
build orphan
run orphan; echo "exit=$?"
[ -e "$T/home/projects/orphan/.git/packed-refs.lock" ] && echo "lock: PRESENT" || echo "lock: removed"
echo "clone main: $(git -C "$T/home/projects/orphan" log -1 --format=%s main)"

echo; echo "== F2: same, but a real live git process (git hash-object --stdin) sits with cwd in the clone"
build held
( cd "$T/home/projects/held" && sleep 60 | git hash-object --stdin >/dev/null ) & HOLD=$!
sleep 1; echo "holder: $(ps -U "$(id -un)" -o pid=,comm= | awk '$2 ~ /(^|\/)git$/')"
s=$(date +%s); run held; echo "exit=$? elapsed=$(( $(date +%s)-s ))s"
[ -e "$T/home/projects/held/.git/packed-refs.lock" ] && echo "lock: PRESENT (kept)" || echo "lock: removed"
echo "clone main: $(git -C "$T/home/projects/held" log -1 --format=%s main)"
