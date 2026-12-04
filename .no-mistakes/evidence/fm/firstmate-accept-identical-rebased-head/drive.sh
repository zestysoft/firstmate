#!/usr/bin/env bash
# Live driver: real bin/fm-merge-local.sh and fm_dod_accept_ship_done in a disposable home+project.
set -u
ROOT=$1
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-rebase-live.XXXXXX")
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE
. "$ROOT/bin/fm-dod-lib.sh"
setup() { # name flag(on|off)
  C=$T/$1; P=$C/project; W=$C/worker; H=$C/home; M=$H/state/t.meta
  mkdir -p $H/state $H/config $H/data $H/bin
  printf '#!/bin/sh\nexit 0\n' > $H/bin/fm-guard.sh; chmod +x $H/bin/fm-guard.sh
  [ "$2" = on ] && : > $H/config/local-rebase-landing
  git init -q -b main $P; printf 'base\nline2\n' > $P/f.txt; git -C $P add .; git -C $P commit -qm base
  git -C $P worktree add -q -b fm/t $W
  printf 'approved X\n' > $W/approved.txt; git -C $W add .; git -C $W commit -qm X; X=$(git -C $W rev-parse HEAD)
  printf 'kind=ship\nmode=local-only\nbranch=fm/t\nproject=%s\nworktree=%s\nspawn_gen=g1\n' $P $W > $M
}
done_report() { FM_HOME=$H fm_dod_accept_ship_done ship local-only $W $P 'done [at=1790000000]: ready in branch fm/t' $H/state t $M; }
land() { FM_HOME=$H FM_ROOT_OVERRIDE=$H FM_STATE_OVERRIDE=$H/state bash $ROOT/bin/fm-merge-local.sh t; }
movemain() { printf 'other\n' > $P/other.txt; git -C $P add .; git -C $P commit -qm 'main moves'; }
rebase() { git -C $W -c advice.skippedCherryPicks=false rebase -q main; }
show() { echo "  main=$(git -C $P rev-parse --short HEAD) branch=$(git -C $P rev-parse --short fm/t) recorded=$(grep ^local_done_head= $M | cut -c17-23) dirty=[$(git -C $P status --porcelain)]"; }
run() { echo "\$ $*"; "$@" 2>&1 | sed 's/^/  | /'; echo "  exit=${PIPESTATUS[0]}"; }

echo "=== S1 flag ON: done, main moves, worker rebases (same change), lands tip WITHOUT fresh report"
setup s1 on; run done_report; movemain; rebase; show; run land; show
echo "=== S2 flag ON: done, main moves, rebase, re-report done -> recorded head moves, then lands"
setup s2 on; run done_report; movemain; rebase; Y=$(git -C $W rev-parse HEAD); run done_report; show; [ "$(fm_dod_local_done_head $M)" = "$Y" ] && echo "  recorded head == rebased Y"; run land; show
echo "=== S3 flag OFF (default): rebased branch refuses landing and re-report does not move record"
setup s3 off; run done_report; movemain; rebase; run land; run done_report; show
echo "=== S4 flag ON adversarial: rebase + amended content -> refuse both re-record and land"
setup s4 on; run done_report; movemain; rebase; printf 'revised\n' > $W/approved.txt; git -C $W commit -qa --amend -m Xr; run done_report; run land; show
echo "=== S5 flag ON adversarial: main changes same file conflicting -> landing refuses"
setup s5 on; printf 'mine\n' >> $W/f.txt; git -C $W commit -qam X2; run done_report; printf 'theirs\n' >> $P/f.txt; git -C $P commit -qam conflict; show; run land; show
echo "=== S6 flag ON adversarial: rebased branch with an extra commit -> landing refuses"
setup s6 on; run done_report; movemain; rebase; printf 'sneak\n' > $W/extra.txt; git -C $W add .; git -C $W commit -qm extra; run land; show
echo "=== S7 flag ON adversarial: whitespace-only re-indent after rebase (known declined patch-id gap)"
setup s7 on; printf 'if x:\n    y()\nz()\n' > $W/a.py; git -C $W add .; git -C $W commit -qm py; run done_report; movemain; git -C $W rebase -q main; git -C $W reset -q --soft HEAD~1; printf 'if x:\n    y()\n    z()\n' > $W/a.py; git -C $W add .; git -C $W commit -qm py2; run done_report; show
echo "=== S8 brief text: rebase note only with flag"
H=$T/s1/home; echo "  ON:"; FM_HOME=$H fm_dod_block local-only t fm/t | grep -i 'rebase' | sed 's/^/  | /'
H=$T/s3/home; echo "  OFF:"; FM_HOME=$H fm_dod_block local-only t fm/t | grep -i 'report `done` again' | sed 's/^/  | /' ; echo "  (no rebase-again line above means absent)"
rm -rf "$T"; echo "cleaned $T"
