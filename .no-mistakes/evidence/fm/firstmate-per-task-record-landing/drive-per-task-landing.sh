#!/usr/bin/env bash
# Drive bin/fm-merge-local.sh and bin/fm-local-record-replay.py end-to-end in a
# disposable FM_HOME + project for a project that replaced its monolithic
# orchestrator/tasks.json with one file per task.
# Usage: drive-per-task-landing.sh <repo-root-with-bin> <variant>
#   variant: happy | line-file-differs | line-file-lost-line | branch-edits-index | monolithic
set -u
REPO=$1 VARIANT=$2
BIN="$REPO/bin"
WTROOT={run-worktree}
. "$WTROOT/tests/lib.sh"
. "$BIN/fm-dod-lib.sh"
fm_git_identity fmtest fmtest@example.invalid
T=$(mktemp -d "${TMPDIR:-/tmp}/fm-pertask.XXXXXX")
trap 'rm -rf "$T"' EXIT
PROJ="$T/project" WT="$T/worker" HOME_DIR="$T/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/bin"
printf '#!/bin/sh\nexit 0\n' > "$HOME_DIR/bin/fm-guard.sh"; chmod +x "$HOME_DIR/bin/fm-guard.sh"
fm_git_worktree "$PROJ" "$WT" fm/local-task
mkdir -p "$PROJ/orchestrator/tasks"
printf '# Handover\n\n## old\nold lane.\n' > "$PROJ/HANDOFF.md"
printf '{"tasks":[{"id":"old"}]}\n' > "$PROJ/orchestrator/tasks.json"
printf '{"id":"old"}\n' > "$PROJ/orchestrator/tasks/old.json"
git -C "$PROJ" add -A; git -C "$PROJ" commit -qm base
git -C "$WT" reset -q --hard main
# Worker: hook change + its own per-task file + handover entry.
printf 'hook v2\n' > "$WT/hook.sh"
printf '{"id":"local-task","status":"done"}\n' > "$WT/orchestrator/tasks/local-task.json"
printf '\n## local-task\nOnly this task entry.\n' >> "$WT/HANDOFF.md"
if [ "$VARIANT" = branch-edits-index ]; then
  printf '{"tasks":[{"id":"old"},{"id":"local-task"}]}\n' > "$WT/orchestrator/tasks.json"
fi
if [ "$VARIANT" = monolithic ]; then
  printf '{"tasks":[{"id":"old"},{"id":"local-task"}]}\n' > "$WT/orchestrator/tasks.json"
fi
git -C "$WT" add -A; git -C "$WT" commit -qm task
X=$(git -C "$WT" rev-parse HEAD)
printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\n' "$PROJ" "$WT" > "$HOME_DIR/state/local-task.meta"
FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
  'done [at=1790000000]: ready in branch fm/local-task' "$HOME_DIR/state" local-task "$HOME_DIR/state/local-task.meta" \
  || { echo "fixture readiness refused"; exit 2; }
# Line moves: the hook change and per-task file land byte-identical (manual FF of
# the code), another lane adds a handover entry, and (unless monolithic) the
# monolithic index is replaced by one file per task.
git -C "$PROJ" checkout -q fm/local-task -- hook.sh orchestrator/tasks/local-task.json
case "$VARIANT" in
  line-file-differs) printf '{"id":"local-task","status":"DONE"}\n' > "$PROJ/orchestrator/tasks/local-task.json" ;;
  line-file-lost-line) printf '{"id":"local-task","status":"done"}\nextra\n' > "$WT/orchestrator/tasks/local-task.json"
     git -C "$WT" commit -qam 'add line'; X=$(git -C "$WT" rev-parse HEAD)
     FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
       'done [at=1790000100]: ready in branch fm/local-task' "$HOME_DIR/state" local-task "$HOME_DIR/state/local-task.meta" || { echo "fixture readiness refused"; exit 2; } ;;
esac
printf '\n## lane-two\nSecond lane.\n' >> "$PROJ/HANDOFF.md"
if [ "$VARIANT" = monolithic ]; then
  printf '{"tasks":[{"id":"old"},{"id":"lane-two"}]}\n' > "$PROJ/orchestrator/tasks.json"
else
  git -C "$PROJ" rm -q orchestrator/tasks.json
fi
git -C "$PROJ" add -A; git -C "$PROJ" commit -qm 'line: per-task files, other lane'
BEFORE=$(git -C "$PROJ" rev-parse main)
echo "== variant: $VARIANT  (bin: $BIN)"
echo "== line tree before landing:"; git -C "$PROJ" ls-tree -r --name-only main | sed 's/^/   /'
echo "== checker --file-proof (teardown cleanup proof) against branch tip vs line:"
python3 "$BIN/fm-local-record-replay.py" "$PROJ" local-task "$X" main "$HOME_DIR/config/local-landing-records.json" --file-proof >"$T/fp.out" 2>&1; echo "   exit=$?"; head -c 600 "$T/fp.out" | sed 's/^/   /'; echo
echo "== fm-merge-local.sh local-task:"
rc=0
FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
  bash "$BIN/fm-merge-local.sh" local-task >"$T/merge.out" 2>&1 || rc=$?
sed 's/^/   /' "$T/merge.out"; echo "   exit=$rc"
AFTER=$(git -C "$PROJ" rev-parse main)
if [ "$rc" -eq 0 ]; then
  echo "== landed: main moved $BEFORE -> $AFTER (parent ok: $([ "$(git -C "$PROJ" rev-parse main^)" = "$BEFORE" ] && echo yes || echo no))"
  echo "== landed HANDOFF.md:"; git -C "$PROJ" show main:HANDOFF.md | sed 's/^/   /'
  echo "== orchestrator/tasks.json on main after landing: $(git -C "$PROJ" cat-file -e main:orchestrator/tasks.json 2>/dev/null && echo present || echo absent)"
  echo "== diff line->landed:"; git -C "$PROJ" diff --stat "$BEFORE" main | sed 's/^/   /'
  echo "== checker --contained (cleanup containment) after landing:"
  python3 "$BIN/fm-local-record-replay.py" "$PROJ" local-task "$X" main "$HOME_DIR/config/local-landing-records.json" --contained 2>&1 | sed 's/^/   /'; echo "   exit=${PIPESTATUS[0]}"
  echo "== checker --file-proof (teardown proof) after landing:"
  python3 "$BIN/fm-local-record-replay.py" "$PROJ" local-task "$X" main "$HOME_DIR/config/local-landing-records.json" --file-proof 2>&1 | head -c 700 | sed 's/^/   /'; echo; echo "   exit=${PIPESTATUS[0]}"
  echo "== worker branch unchanged: $([ "$(git -C "$PROJ" rev-parse fm/local-task)" = "$X" ] && echo yes || echo no)"
else
  echo "== main unchanged: $([ "$AFTER" = "$BEFORE" ] && echo yes || echo no)"
fi
exit $rc
