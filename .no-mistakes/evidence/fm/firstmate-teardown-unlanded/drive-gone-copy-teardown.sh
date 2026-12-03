#!/usr/bin/env bash
# Live driver: real bin/fm-teardown.sh against disposable marked lab homes
# (bin/fm-lab-home.sh) with throwaway origin/project git repos. Only external
# boundaries (gh, gh-axi, no-mistakes, treehouse, tmux) are shimmed so nothing
# reaches GitHub or the operator's tmux server.
set -u
REPO=$1
G="git -c user.email=t@t -c user.name=t"
scenario() { echo; echo "=================== $* ==================="; }
mk() {  # name mode -> sets LAB
  LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); rmdir "$LAB"
  "$REPO/bin/fm-lab-home.sh" create "$LAB" >/dev/null; LAB=$(cd "$LAB" && pwd -P)
  mkdir -p "$LAB/fakebin" "$LAB/tmux"
  for t in treehouse tmux no-mistakes; do printf '#!/bin/sh\necho "$0 $*" >> %s/shim.log\nexit 0\n' "$LAB" > "$LAB/fakebin/$t"; done
  cat > "$LAB/fakebin/gh-axi" <<'SH'
#!/bin/sh
case "$1 $2" in "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []";; "pr view") echo "not found" >&2; exit 1;; esac
SH
  cat > "$LAB/fakebin/gh" <<'SH'
#!/bin/sh
case "$1 $2" in "pr view") echo "not found" >&2; exit 1;; esac
SH
  chmod +x "$LAB"/fakebin/*
  git init -q --bare "$LAB/origin.git"; git -C "$LAB/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$LAB/origin.git" "$LAB/seed" 2>/dev/null
  $G -C "$LAB/seed" commit -q --allow-empty -m baseline; git -C "$LAB/seed" push -q origin main; rm -rf "$LAB/seed"
  git clone -q "$LAB/origin.git" "$LAB/projects/proj"; git -C "$LAB/projects/proj" remote set-head origin main
  WT="$LAB/projects/proj-wt"
  git -C "$LAB/projects/proj" worktree add -q -b fm/task-x1 "$WT" main
  printf '%s\n' "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" "worktree=$WT" \
    "project=$LAB/projects/proj" "kind=ship" "mode=$2" "spawn_gen=lab-task-x1" "branch=fm/task-x1" \
    > "$LAB/state/task-x1.meta"
  touch "$LAB/state/.last-watcher-beat"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$LAB/data/backlog.md"
  tasks-axi add task-x1 "lab task" --kind ship --file "$LAB/data/backlog.md" >/dev/null
  tasks-axi start task-x1 --file "$LAB/data/backlog.md" >/dev/null
}
commit_wt() { printf '%s\n' "$2" > "$WT/$1"; git -C "$WT" add "$1"; $G -C "$WT" commit -q -m "work $1"; }
gone() { git -C "$LAB/projects/proj" worktree remove --force "$WT"; echo "[setup] copy removed: $( [ -d "$WT" ] && echo present || echo gone ); branch in project: $(git -C "$LAB/projects/proj" rev-parse --short fm/task-x1)"; }
td() {
  ( cd "$REPO" && env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE \
      -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX \
      FM_HOME="$LAB" TMUX_TMPDIR="$LAB/tmux" PATH="$LAB/fakebin:$PATH" bin/fm-teardown.sh task-x1 "$@" ) > "$LAB/out" 2>&1
  RC=$?
  echo "\$ FM_HOME=<lab> bin/fm-teardown.sh task-x1 $*   -> exit $RC"; sed 's/^/    | /' "$LAB/out" | head -25
}
report() {
  echo "[after] record: $( [ -f "$LAB/state/task-x1.meta" ] && echo present || echo retired ); backlog state: $(tasks-axi show task-x1 --file "$LAB/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -1)"
  grep -o 'https://github.com/[^ )]*' "$LAB/data/backlog.md" | head -1 | sed 's/^/[after] backlog PR link: /'
}
cleanup() { rm -rf "$LAB"; }

scenario "S1 no-mistakes ship, copy gone, branch unlanded (never pushed) -> REFUSE"
mk s1 no-mistakes; commit_wt f.txt unlanded; gone; td; report; cleanup

scenario "S2 copy gone, branch pushed to origin -> tears down"
mk s2 no-mistakes; commit_wt f.txt pushed; git -C "$WT" push -q origin fm/task-x1; gone; td; report; cleanup

scenario "S3 copy gone, squash-merged upstream and remote branch pruned -> tears down"
mk s3 no-mistakes; commit_wt f.txt squashed
git clone -q "$LAB/origin.git" "$LAB/sq"; printf 'squashed\n' > "$LAB/sq/f.txt"; git -C "$LAB/sq" add f.txt; $G -C "$LAB/sq" commit -q -m "squash (#7)"; git -C "$LAB/sq" push -q origin HEAD:main; rm -rf "$LAB/sq"
gone; td; report; cleanup

scenario "S4 ADVERSARIAL no-mistakes ship merged only into LOCAL main, never pushed -> REFUSE"
mk s4 no-mistakes; commit_wt f.txt localonly; git -C "$LAB/projects/proj" update-ref refs/heads/main fm/task-x1; gone; td; report; cleanup

scenario "S5 local-only ship merged into local main, copy gone -> tears down"
mk s5 local-only; commit_wt f.txt localmerge; git -C "$LAB/projects/proj" update-ref refs/heads/main fm/task-x1; gone; td; report; cleanup

scenario "S6 local-only ship, copy gone, branch not in local main -> REFUSE"
mk s6 local-only; commit_wt f.txt localunlanded; gone; td; report; cleanup

scenario "S7 merged PR discovered by branch (no pr= recorded), copy gone -> tears down and records PR URL"
mk s7 no-mistakes; commit_wt f.txt prmerged; H=$(git -C "$WT" rev-parse HEAD)
cat > "$LAB/fakebin/gh-axi" <<'SH'
#!/bin/sh
case "$1 $2" in "pr list") printf '%s\n' "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  7,merged";; "pr view") printf '%s\n' "pull_request:" "  number: 7" "  state: merged" '  merged: "2026-12-01T00:00:00Z"';; esac
SH
cat > "$LAB/fakebin/gh" <<SH
#!/bin/sh
case "\$1 \$2" in
  "pr view") case " \$* " in
    *"state,headRefOid,url"*) printf '%s\\t%s\\t%s\\n' MERGED '$H' 'https://github.com/example/repo/pull/7'; exit 0;;
    *headRefOid*) printf '%s\\n' '$H'; exit 0;;
  esac;;
esac
echo "error: pull request not found" >&2; exit 1
SH
chmod +x "$LAB/fakebin/gh" "$LAB/fakebin/gh-axi"
gone; td; report; cleanup

scenario "S8 escape hatch: unlanded gone copy with --force -> proceeds"
mk s8 no-mistakes; commit_wt f.txt forced; gone; td --force; report; cleanup
