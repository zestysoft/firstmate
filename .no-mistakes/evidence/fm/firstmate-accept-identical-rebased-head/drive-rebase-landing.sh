#!/usr/bin/env bash
# Drives the real bin/fm-merge-local.sh + fm-dod-lib.sh ready recording against
# disposable git repos and a disposable FM_HOME. Usage: drive-rebase-landing.sh <repo-root>
set -u
ROOT=$1; . "$ROOT/bin/fm-dod-lib.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-rl.XXXXXX"); trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
setup() { # $1 name, $2 on|off
  C="$T/$1"; P="$C/project"; W="$C/worker"; H="$C/home"; M="$H/state/local-task.meta"
  mkdir -p "$H/state" "$H/data" "$H/config" "$H/bin"
  [ "$2" = on ] && : > "$H/config/local-rebase-landing"
  printf '#!/bin/sh\nexit 0\n' > "$H/bin/fm-guard.sh"; chmod +x "$H/bin/fm-guard.sh"
  git init -q -b main "$P"; printf '1\n2\n3\n4\n5\n6\n7\n' > "$P/lines.txt"
  git -C "$P" add .; git -C "$P" commit -q -m init
  git -C "$P" worktree add -q -b fm/local-task "$W"
  printf '1\n2\n3\n4\nfive\n6\n7\n' > "$W/lines.txt"; git -C "$W" commit -q -am X
  X=$(git -C "$W" rev-parse HEAD)
  printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=g1\n' "$P" "$W" > "$M"
}
ready() { FM_HOME="$H" fm_dod_accept_ship_done ship local-only "$W" "$P" 'done [at=1790000000]: ready in branch fm/local-task' "$H/state" local-task "$M" >/dev/null 2>&1 && echo "ready report: ACCEPTED" || echo "ready report: REFUSED"; echo "recorded local_done_head: $(fm_dod_local_done_head "$M" | cut -c1-10) (X=${X:0:10})"; }
land() { echo '$ bin/fm-merge-local.sh local-task'; FM_ROOT_OVERRIDE="$H" FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" bash "$ROOT/bin/fm-merge-local.sh" local-task 2>&1 | sed 's/^/  /'; echo "  exit=${PIPESTATUS[0]}; main=$(git -C "$P" rev-parse --short HEAD); lines.txt=$(tr '\n' ' ' < "$P/lines.txt")"; }
main_edit() { printf "$1" > "$P/lines.txt"; git -C "$P" commit -q -am 'main moves'; }
rebase() { git -C "$W" -c advice.skippedCherryPicks=false rebase -q main 2>&1 | tail -1; echo "worker rebased: $(git -C "$W" rev-parse --short HEAD)"; }

echo "=== S1 switch OFF (default): rebase after main moved -> refused, record unchanged"
setup off off; ready; main_edit '1\n2\nthree\n4\n5\n6\n7\n'; rebase; ready; land
echo; echo "=== S2 switch ON: same change rebased next to a main edit -> re-recorded, lands"
setup on on; ready; main_edit '1\n2\nthree\n4\n5\n6\n7\n'; rebase; ready; land
echo; echo "=== S3 switch ON: rebased tip, no fresh ready report -> lands by content equality"
setup tip on; ready; main_edit '1\n2\nthree\n4\n5\n6\n7\n'; rebase; land
echo; echo "=== S4 switch ON (adversarial): rebase + whitespace-only change -> refused"
setup ws on; ready; main_edit '1\n2\nthree\n4\n5\n6\n7\n'; rebase
printf '1\n2\nthree\n4\n  five\n6\n7\n' > "$W/lines.txt"; git -C "$W" commit -q -a --amend -m X; ready; land
echo; echo "=== S5 switch ON (adversarial): main edits the same line -> conflicting resolution refused"
setup conflict on; ready; main_edit '1\n2\n3\n4\nFIVE\n6\n7\n'
git -C "$W" rebase -q main >/dev/null 2>&1; printf '1\n2\n3\n4\nfive\n6\n7\n' > "$W/lines.txt"; git -C "$W" add lines.txt; GIT_EDITOR=true git -C "$W" rebase --continue >/dev/null 2>&1
echo "worker resolved rebase: $(git -C "$W" rev-parse --short HEAD)"; ready; land
echo; echo "=== S6 switch ON (adversarial): rebase with different content -> refused"
setup diff on; ready; main_edit '1\n2\nthree\n4\n5\n6\n7\n'; rebase
printf '1\n2\nthree\n4\nFIVE-revised\n6\n7\n' > "$W/lines.txt"; git -C "$W" commit -q -a --amend -m X; ready; land
echo; echo "=== S0 switch OFF (default): unrebased recorded head still lands exactly as before"
setup plain off; ready; land
