#!/usr/bin/env bash
# Live driver: real bin/fm-crew-state.sh against a disposable lab FM_HOME and a
# real private tmux server whose fleet window runs the real `codex` CLI.
set -u
ROOT=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
SOCKDIR=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$LAB")
export TMUX_TMPDIR="$SOCKDIR"
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
export FM_HOME="$LAB"
ID=codexlive
PROJ="$LAB/projects/demo"; WT="$LAB/wt-$ID"
git init -q -b main "$PROJ"; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$PROJ" worktree add -q -b "fm/$ID" "$WT"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m 'finished fix'
SHA=$(git -C "$WT" rev-parse HEAD)
tmux -L fm-lab new-session -d -s fm -n "fm-$ID" -c "$WT" -x 160 -y 40 codex
SOCK="$SOCKDIR/tmux-$(id -u)/fm-lab"
export TMUX="$SOCK,$(tmux -L fm-lab display-message -p '#{pid}'),0"
printf 'window=fm:fm-%s\nworktree=%s\nproject=%s\nkind=ship\nmode=local-only\nharness=codex\n' "$ID" "$WT" "$PROJ" > "$LAB/state/$ID.meta"
printf 'working: implementing\ndone: ready in branch fm/%s\n' "$ID" > "$LAB/state/$ID.status"
sleep 4
cs() { echo "\$ bin/fm-crew-state.sh $ID   # $1"; "$ROOT/bin/fm-crew-state.sh" "$ID"; echo "meta latch: $(grep '^local_done_head=' "$LAB/state/$ID.meta" || echo '(none)')"; echo; }
echo "== real pane (tmux -L fm-lab capture-pane fm:fm-$ID) =="; tmux -L fm-lab capture-pane -p -t "fm:fm-$ID" | grep -v '^\s*$' | head -15; echo
echo "head of fm/$ID: $SHA"; echo
echo "### S1 switch OFF (default)"; cs "no config/done-head-latch"
touch "$LAB/config/done-head-latch"
echo "### S2 switch ON, dirty worktree (worker resumed editing)"; echo wip > "$WT/new-file.txt"; cs "dirty tree"
echo "### S3 switch ON, newer status line after done:"; rm -f "$WT/new-file.txt"; printf 'picking review notes back up\n' >> "$LAB/state/$ID.status"; cs "newer line"
echo "### S4 switch ON, clean tree, done: last line"; printf 'done: ready in branch fm/%s\n' "$ID" >> "$LAB/state/$ID.status"; cs "clean + done last"
echo "### S5 resumed AFTER latch: dirty again"; echo wip2 > "$WT/x.txt"; cs "dirty after latch"
rm -f "$WT/x.txt"
echo "### S6 switch ON, unproven head (branch only in a separate clone)"
ID2=codexunproven; WT2="$LAB/wt-$ID2"; P2="$LAB/projects/other"
git init -q -b main "$P2"; git -C "$P2" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git init -q -b "fm/$ID2" "$WT2"; git -C "$WT2" -c user.email=t@t -c user.name=t commit -q --allow-empty -m only-here
tmux -L fm-lab new-window -d -t "fm:" -n "fm-$ID2" -c "$WT2" sh
printf 'window=fm:fm-%s\nworktree=%s\nproject=%s\nkind=ship\nmode=local-only\nharness=codex\n' "$ID2" "$WT2" "$P2" > "$LAB/state/$ID2.meta"
printf 'done: ready in branch fm/%s\n' "$ID2" > "$LAB/state/$ID2.status"
ID_SAVE=$ID; ID=$ID2; cs "unproven"; ID=$ID_SAVE
tmux -L fm-lab kill-server
sleep 1
"$ROOT/bin/fm-lab-home.sh" teardown "$LAB" && rm -rf "$LAB" && echo "lab torn down"
