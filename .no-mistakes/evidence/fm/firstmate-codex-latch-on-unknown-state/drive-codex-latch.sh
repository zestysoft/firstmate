#!/usr/bin/env bash
# Live driver: real bin/fm-crew-state.sh against a disposable lab FM_HOME and a
# real private tmux server hosting the worker window.
set -u
REPO="$1"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$REPO/bin/fm-lab-home.sh" create "$LAB" >/dev/null
TD=$("$REPO/bin/fm-lab-home.sh" tmux-dir "$LAB")
SOCK="$TD/tmux-$(id -u)/fm-lab"; mkdir -p -m 700 "$TD/tmux-$(id -u)"
cleanup() { [ -S "$SOCK" ] && tmux -S "$SOCK" kill-server 2>/dev/null; "$REPO/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1; rm -rf "$LAB"; }
trap cleanup EXIT
tmux -S "$SOCK" new-session -d -s fm -n placeholder
export TMUX="$SOCK,$(tmux -S "$SOCK" display -p '#{pid}'),0"
export FM_HOME="$LAB"
unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS

mk_worker() { # id harness status-line [project-override]
  local id=$1 h=$2 line=$3 wt="$LAB/wt-$1" proj
  git init -q -b "fm/$id" "$wt"; git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
  git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m 'finished fix'
  proj="${4:-$wt}"
  tmux -S "$SOCK" new-window -d -t "fm:" -n "fm-$id" "sh -c 'echo codex-like worker $id; sleep 600'"
  printf '%s\n' "window=fm:fm-$id" "worktree=$wt" "project=$proj" kind=ship mode=local-only "harness=$h" > "$LAB/state/$id.meta"
  printf '%s\n' "$line" > "$LAB/state/$id.status"
}
show() { # title id
  echo "=== $1 ==="
  echo "\$ FM_HOME=\$LAB bin/fm-crew-state.sh $2   (config/done-head-latch: $([ -e "$LAB/config/done-head-latch" ] && echo present || echo absent))"
  echo "status: $(cat "$LAB/state/$2.status")"
  "$REPO/bin/fm-crew-state.sh" "$2"; echo "exit=$?"
  echo "worktree HEAD: $(git -C "$LAB/wt-$2" rev-parse HEAD)"
  echo "meta local_done_head: $(grep '^local_done_head=' "$LAB/state/$2.meta" || echo '<none>')"
  echo
}

echo "##### S1: flag OFF (default) - Codex local-only ship done"
mk_worker offdone codex 'done: ready in branch fm/offdone'
show "flag off, codex done" offdone

touch "$LAB/config/done-head-latch"
echo "##### S2: flag ON - Codex proven ship done"
mk_worker ondone codex 'done: ready in branch fm/ondone'
show "flag on, codex proven done" ondone
echo "--- re-read (idempotent) ---"
"$REPO/bin/fm-crew-state.sh" ondone | head -3; grep -c '^local_done_head=' "$LAB/state/ondone.meta"
echo

echo "##### S3: flag ON - Codex working line"
mk_worker onwork codex 'working: still implementing'
show "flag on, codex working" onwork

echo "##### S4: flag ON - Codex done whose named head the project never received"
git init -q -b main "$LAB/proj"; git -C "$LAB/proj" -c user.name=t -c user.email=t@t commit -q --allow-empty -m p
mk_worker onunproven codex 'done: ready in branch fm/onunproven' "$LAB/proj"
show "flag on, codex unproven done" onunproven

echo "##### S5: flag ON - Codex done but worker window gone"
mk_worker ongone codex 'done: ready in branch fm/ongone'
tmux -S "$SOCK" kill-window -t fm:fm-ongone
show "flag on, codex window gone" ongone

echo "##### S6: flag ON - other harnesses (kimi, claude) with done line"
mk_worker onkimi kimi 'done: ready in branch fm/onkimi'
show "flag on, kimi done" onkimi
mk_worker onclaude claude 'done: ready in branch fm/onclaude'
show "flag on, claude done" onclaude
