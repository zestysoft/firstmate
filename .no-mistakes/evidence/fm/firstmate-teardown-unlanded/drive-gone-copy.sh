#!/usr/bin/env bash
# Drive bin/fm-teardown.sh (real script, real git, real tasks-axi) in a disposable
# marked lab FM_HOME for a ship whose copy (worktree) is already gone.
# External boundaries stubbed: tmux, treehouse, gh/gh-axi, no-mistakes.
set -u
TEARDOWN_ROOT=$1   # tree containing bin/fm-teardown.sh
LABEL=$2
WT_ROOT=$(pwd)
G() { git -c user.email=t@t -c user.name=t "$@"; }
new_lab() {  # name mode
  LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); rmdir "$LAB"
  "$WT_ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null; LAB=$(cd "$LAB" && pwd -P)
  W=$LAB/work; mkdir -p $W/fakebin
  for c in tmux treehouse no-mistakes; do printf '#!/usr/bin/env bash\nexit 0\n' > $W/fakebin/$c; done
  printf '#!/usr/bin/env bash\ncase "$1 $2" in "pr list") printf "%%s\\n" "count: 0 (showing first 0)" "pull_requests[]: []";; "pr view") exit 1;; esac\nexit 0\n' > $W/fakebin/gh-axi
  printf '#!/usr/bin/env bash\nexit 1\n' > $W/fakebin/gh
  chmod +x $W/fakebin/*
  git init -q --bare $W/origin.git; git -C $W/origin.git symbolic-ref HEAD refs/heads/main
  git clone -q $W/origin.git $W/seed 2>/dev/null; G -C $W/seed commit -q --allow-empty -m base; git -C $W/seed push -q origin main; rm -rf $W/seed
  git clone -q $W/origin.git $W/project; git -C $W/project remote set-head origin main
  git -C $W/project worktree add -q -b fm/task-x1 $W/wt main
  touch $LAB/state/.last-watcher-beat
  printf '%s\n' window=firstmate:fm-task-x1 endpoint_task_id=task-x1 worktree=$W/wt project=$W/project kind=ship mode=$2 spawn_gen=lab-x1 branch=fm/task-x1 > $LAB/state/task-x1.meta
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > $LAB/data/backlog.md
  tasks-axi add task-x1 "lab fixture" --kind ship --file $LAB/data/backlog.md >/dev/null
  tasks-axi start task-x1 --file $LAB/data/backlog.md >/dev/null
}
commit_wt() { printf '%s\n' "$2" > $W/wt/$1; git -C $W/wt add $1; G -C $W/wt commit -q -m "add $1"; }
run() {
  echo "\$ fm-teardown.sh task-x1 $*   [FM_HOME=lab, copy gone]"
  env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_GATE_REFUSE_BYPASS \
    FM_HOME=$LAB PATH="$W/fakebin:$PATH" "$TEARDOWN_ROOT/bin/fm-teardown.sh" task-x1 "$@" > $W/out 2> $W/err
  RC=$?
  sed 's/^/  stdout| /' $W/out | tail -6; sed 's/^/  stderr| /' $W/err | tail -12
  echo "  exit=$RC  meta=$([ -f $LAB/state/task-x1.meta ] && echo present || echo retired)  backlog=$(tasks-axi show task-x1 --file $LAB/data/backlog.md 2>/dev/null | sed -n 's/^  state: *//p' | head -1)  branch=$(git -C $W/project rev-parse -q --verify refs/heads/fm/task-x1 >/dev/null && echo kept || echo deleted)"
}
scenario() { echo; echo "=== [$LABEL] $1"; }
done_lab() { rm -rf "$LAB"; }

scenario "S1 no-mistakes ship, copy gone, branch has commits on no remote"
new_lab s1 no-mistakes; commit_wt f.txt unlanded-s1; rm -rf $W/wt; run; done_lab

scenario "S2 no-mistakes ship, copy gone, branch pushed to origin"
new_lab s2 no-mistakes; commit_wt f.txt pushed-s2; git -C $W/wt push -q origin fm/task-x1; git -C $W/project fetch -q origin; rm -rf $W/wt; run; done_lab

scenario "S3 no-mistakes ship, copy gone, squash-merged upstream and remote branch pruned"
new_lab s3 no-mistakes; commit_wt f.txt squashed-s3
git clone -q $W/origin.git $W/land; printf 'squashed-s3\n' > $W/land/f.txt; git -C $W/land add f.txt; G -C $W/land commit -q -m squash; git -C $W/land push -q origin HEAD:main; rm -rf $W/land
rm -rf $W/wt; run; done_lab

scenario "S4 (adversarial) no-mistakes ship, copy gone, merged only into LOCAL main, never pushed"
new_lab s4 no-mistakes; commit_wt f.txt localonly-s4; git -C $W/project update-ref refs/heads/main $(git -C $W/wt rev-parse HEAD); rm -rf $W/wt; run; done_lab

scenario "S5 no-mistakes ship, copy gone, no pr= recorded, merged PR discovered by branch"
new_lab s5 no-mistakes; commit_wt f.txt pr-s5; H=$(git -C $W/wt rev-parse HEAD)
printf '#!/usr/bin/env bash\ncase "$1 $2" in "pr list") printf "%%s\\n" "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  7,merged";; "pr view") printf "%%s\\n" "pull_request:" "  number: 7" "  state: merged";; esac\nexit 0\n' > $W/fakebin/gh-axi
printf '#!/usr/bin/env bash\ncase " $* " in *"state,headRefOid,url"*) printf "MERGED\\t%s\\thttps://github.com/example/repo/pull/7\\n"; exit 0;; *headRefOid*) echo %s; exit 0;; esac\nexit 1\n' $H $H > $W/fakebin/gh
rm -rf $W/wt; run; echo "  backlog row: $(grep -n 'task-x1' $LAB/data/backlog.md | head -2 | tr '\n' ' ')"; done_lab

scenario "S6 local-only ship, copy gone, content-equal replay landed on local main"
new_lab s6 local-only; commit_wt f.txt equal-s6; T=$(git -C $W/wt rev-parse 'HEAD^{tree}')
L=$(printf 'replayed\n' | git -C $W/project -c user.email=t@t -c user.name=t commit-tree $T -p refs/heads/main); git -C $W/project update-ref refs/heads/main $L
rm -rf $W/wt; run; done_lab

scenario "S7 local-only ship, copy gone, unmerged local work"
new_lab s7 local-only; commit_wt f.txt unmerged-s7; rm -rf $W/wt; run; done_lab

scenario "S8 escape hatch: S1 setup with --force"
new_lab s8 no-mistakes; commit_wt f.txt forced-s8; rm -rf $W/wt; run --force; done_lab
