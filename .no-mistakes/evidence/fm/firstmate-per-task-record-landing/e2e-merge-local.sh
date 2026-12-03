#!/usr/bin/env bash
# End-to-end: bin/fm-merge-local.sh lands a stale per-task-layout branch in a disposable lab home.
# Usage: e2e-merge-local.sh <worktree-root>
set -u
ROOT=$1; cd "$ROOT"
. "$ROOT/tests/lib.sh"; . "$ROOT/bin/fm-dod-lib.sh"
fm_git_identity fmtest fmtest@example.invalid
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); trap 'rm -rf "$LAB"' EXIT
bin/fm-lab-home.sh create "$LAB" >/dev/null
PROJ="$LAB/projects/demo"; WT="$LAB/worker"; META="$LAB/state/local-task.meta"
fm_git_worktree "$PROJ" "$WT" fm/local-task
mkdir -p "$PROJ/orchestrator/tasks"
printf '# Handover\n' > "$PROJ/HANDOFF.md"
printf '{"tasks":[{"id":"old"}]}\n' > "$PROJ/orchestrator/tasks.json"
printf '{"id":"old"}\n' > "$PROJ/orchestrator/tasks/old.json"
git -C "$PROJ" add -A; git -C "$PROJ" commit -qm records
git -C "$WT" reset -q --hard main
printf 'approved X\n' > "$WT/approved.txt"
printf '{"id":"local-task"}\n' > "$WT/orchestrator/tasks/local-task.json"
printf '\n## local-task\nOnly this task entry.\n' >> "$WT/HANDOFF.md"
git -C "$WT" add -A; git -C "$WT" commit -qm task; X=$(git -C "$WT" rev-parse HEAD)
printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\n' "$PROJ" "$WT" > "$META"
FM_HOME="$LAB" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" 'done [at=1790000000]: ready in branch fm/local-task' "$LAB/state" local-task "$META" || { echo readiness refused; exit 1; }
# The line moves on: migrates to one file per task (drops tasks.json) and already
# carries the branch's code and per-task file byte for byte; handover entry not yet.
git -C "$PROJ" checkout -q fm/local-task -- approved.txt orchestrator/tasks/local-task.json
git -C "$PROJ" rm -q orchestrator/tasks.json
git -C "$PROJ" commit -qm 'one file per task'
BEFORE=$(git -C "$PROJ" rev-parse HEAD)
echo "line before: $(git -C "$PROJ" log --oneline -1)"; echo "line files: $(git -C "$PROJ" ls-files | tr '\n' ' ')"
echo "--- bin/fm-merge-local.sh local-task"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  FM_HOME="$LAB" bash "$ROOT/bin/fm-merge-local.sh" local-task 2>&1; rc=$?
echo "--- exit=$rc"
echo "line after: $(git -C "$PROJ" log --oneline -1)  parent==before? $([ "$(git -C "$PROJ" rev-parse HEAD^ 2>/dev/null)" = "$BEFORE" ] && echo yes || echo no)"
echo "line files: $(git -C "$PROJ" ls-files | tr '\n' ' ')"
echo "HANDOFF.md on line:"; sed 's/^/  /' "$PROJ/HANDOFF.md"
echo "deleted paths vs before: [$(git -C "$PROJ" diff --name-only --diff-filter=D "$BEFORE" HEAD | tr '\n' ' ')]"
echo "worker branch unmoved? $([ "$(git -C "$WT" rev-parse HEAD)" = "$X" ] && echo yes || echo no)"
echo "--- cleanup containment proof (--contained) against landed line"
python3 bin/fm-local-record-replay.py "$PROJ" local-task "$X" "$(git -C "$PROJ" rev-parse HEAD)" "$LAB/config/local-landing-records.json" --contained >/dev/null 2>&1; echo "contained exit=$?"
echo "--- --file-proof against landed line"
python3 bin/fm-local-record-replay.py "$PROJ" local-task "$X" "$(git -C "$PROJ" rev-parse HEAD)" "$LAB/config/local-landing-records.json" --file-proof 2>&1 | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(" ",f["path"],f["comparison"]) for f in d["files"]]'
exit $rc
