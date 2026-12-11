#!/usr/bin/env bash
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's landing branch to local_done_head= in state/<task-id>.meta,
# recorded when the done report was accepted by bin/fm-dod-lib.sh, whose
# fm_dod_pin_local_done_head owns when a later report may move it. Missing or
# malformed heads refuse. A local-only record with no local_done_head= field at
# all (one written before that field existed, or a done report the readiness
# gate has not yet evaluated) is put through that same gate instead: the task's
# current status line must be a stamped ship done that fm_dod_accept_ship_done
# accepts, and the head it names (the worker copy's HEAD) must have been
# committed at or before that stamp, so work committed after the report never
# lands on it. That head then lands by the rules below and is recorded as
# local_done_head= with the report's stamp only once the landing succeeds. A
# gate refusal, an unstamped or absent done, or a later commit refuses; the
# branch tip is never landed in place of the reported head.
# The landing branch is the task's recorded base_branch= (bin/fm-spawn.sh writes
# it from --base-branch) when there is one, read from the task record and never
# from the clone's origin/HEAD record, so a task based on a named feature or
# release branch lands on that branch without anyone re-pointing the clone's
# default-branch record by hand; a task with no recorded base lands on the
# default branch exactly as before. The project's main checkout must be on that
# landing branch and clean; a checkout on any other branch, including the
# default branch when the task recorded a base, is refused by name rather than
# landed somewhere else.
# While the landing branch is still an ancestor of the recorded head, only that
# exact commit lands and the recorded ship branch must still point at it.
# Once the landing branch has moved past the point the recorded head can
# fast-forward, the approval is held by content instead of by commit name: the
# recorded head's change is three-way merged onto the current landing branch
# with git merge-tree (Git 2.38 or newer), and the ship branch's current tip
# lands when it is a linear (merge-free) fast-forward of the landing branch
# whose tree equals that merge result. A conflicting merge, a missing recorded
# commit, a branch tree that differs, or merge commits above the landing branch
# refuse; a resolved conflict is new content that needs a newer readiness
# report to re-record the head.
# A stale branch still at the recorded head may instead replay only its own
# records when every other changed path is proven present on the line.
# bin/fm-local-record-replay.py owns configuration, record parsing and proofs.
# This creates a linear commit on the line without moving the worker branch or
# changing its checkout or readiness record. Its original head is verified in
# the same ref transaction as the landing. Cleanup re-proves record containment.
# A merge result equal to the landing branch's own tree means the change is
# already there, so it refuses rather than landing the same content twice.
# Either way, a landing that would remove any path the landing branch has
# refuses and names those paths. Git history cannot tell a deliberate deletion
# from a commit whose content came from an older base and so drops files a
# landed commit added, so the operator states it: retry with one
# --confirm-deletion <path> for every named path. Confirmations must name
# exactly the paths the landing removes; a missing or extra one refuses.
#
# This is firstmate's merge gate-action (the captain's merge authority applied
# locally instead of via a GitHub PR). It is the one sanctioned exception to hard
# rule #1 "never run state-changing git in projects/", and it is narrow: it only
# runs for mode=local-only tasks, only after the captain approves (or yolo=on
# auto-approves), and only as a clean fast-forward. A diverged branch needs a
# rebase onto the default branch before landing. A newer ready report may then
# re-record the head; fm_dod_pin_local_done_head in bin/fm-dod-lib.sh owns which
# heads qualify (a rebase of the same change, a continuation of the recorded
# content, or a re-application through a resolved conflict that fast-forwards
# the default branch). A re-recorded head lands by the same rules as any
# recorded head. Without a newer report, the content check above lands a rebase
# whose tree matches. Every refusal here leaves the task record untouched.
# Revised work needs a new task/approval record. See AGENTS.md prime directives,
# project management, and task lifecycle.
# The task's existing per-task control lock serializes the captain-hold check
# through that fast-forward. A still-held or unreadable row refuses before the
# merge, so a captain approval must be recorded as an `answer --release` before
# this entrypoint is invoked. The lock ends when the fast-forward returns;
# docs/captain-hold-lifecycle.md owns the accepted merge-to-cleanup residual.
# A per-checkout lock in the project's Git directory serializes different
# tasks across the checks, checkout update, ref transaction, and rollback.
# tests/fm-merge-local.test.sh covers pinned-head landing, re-recorded heads,
# content-equal landing after the default branch moved, deletion refusals, and
# race refusals.
# Usage: fm-merge-local.sh <task-id> [--confirm-deletion <path>]...
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
if [ "$#" -lt 1 ] || ! fm_pr_task_id_valid "$1"; then
  echo "error: invalid local merge request" >&2
  exit 2
fi
ID=$1
shift
CONFIRMED_DELETIONS=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --confirm-deletion)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "error: --confirm-deletion needs a path" >&2
        exit 2
      fi
      CONFIRMED_DELETIONS+=("$2")
      shift 2
      ;;
    *)
      echo "error: invalid local merge request" >&2
      exit 2
      ;;
  esac
done
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
"$FM_ROOT/bin/fm-guard.sh" || true
# Role partition: landing local-only work is MAIN-owned; the Pi supervision
# branch reports readiness and never lands (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). This action is deliberately NOT
# relocated under the away-posture record: unlike the PR merge it has no
# record-side grant gate of its own, so a parked main keeps it held for the
# captain's return. This precedes reading the task record, because the wrong
# actor is refused for its role whatever it says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "local-only landing (fm-merge-local)"

MERGE_CONTROL_LOCK=
MERGE_META_LOCK=
MERGE_PROJECT_LOCK=
MERGE_DELETIONS_TMP=
MERGE_REPLAY=0
MERGE_BRANCH_HEAD=
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
merge_control_cleanup() {
  local result=$? candidate=unresolved line=${before:-unresolved}
  if [ "$result" -ne 0 ]; then
    PROJ=${PROJ:-$(fm_dod_meta_value "$META" project 2>/dev/null || true)}
    BRANCH=${BRANCH:-$(fm_dod_meta_value "$META" branch 2>/dev/null || true)}
    DEFAULT=${DEFAULT:-$(fm_dod_project_default_branch "$PROJ" 2>/dev/null || true)}
    if [ -n "${PROJ:-}" ] && [ -n "${BRANCH:-}" ]; then
      candidate=$(git -C "$PROJ" rev-parse --verify "refs/heads/$BRANCH^{commit}" 2>/dev/null || echo missing)
    fi
    if [ "$line" = unresolved ] && [ -n "${PROJ:-}" ] && [ -n "${DEFAULT:-}" ]; then
      line=$(git -C "$PROJ" rev-parse --verify "refs/heads/$DEFAULT^{commit}" 2>/dev/null || echo missing)
    fi
    printf 'comparison: recorded readiness %s; branch %s at %s; local line %s at %s; evaluated landing %s.\n' "${MERGE_HEAD:-${MERGE_EXPECTED_HEAD:-missing-or-malformed}}" "${BRANCH:-unresolved}" "$candidate" "${DEFAULT:-unresolved}" "$line" "${MERGE_LAND:-unresolved}" >&2
    echo 'Resolve the refusal above, reconcile a fresh stamped readiness report with fm-crew-state.sh, and retry after configured approval; retain the branch meanwhile.' >&2
  fi
  [ -z "$MERGE_DELETIONS_TMP" ] || rm -f -- "$MERGE_DELETIONS_TMP"
  [ -z "$MERGE_PROJECT_LOCK" ] || fm_lock_release "$MERGE_PROJECT_LOCK" || true
  [ -z "$MERGE_META_LOCK" ] || fm_lock_release "$MERGE_META_LOCK" || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
}
trap merge_control_cleanup EXIT

[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
# MERGE_PIN_AT is the done stamp of an unrecorded report this landing records.
MERGE_PIN_AT=
# The head a report names when the record has none yet, then its stamp: the
# gate must accept the current stamped done, and that head must predate it.
merge_unrecorded_ready_head() {
  local kind mode wt line at sha when reason
  kind=$(fm_dod_meta_value "$META" kind)
  mode=$(fm_dod_meta_value "$META" mode)
  wt=$(fm_dod_meta_value "$META" worktree)
  [ "$mode" = local-only ] || return 1
  line=$(status_current_line "$STATE/$ID.status" "$kind" 2>/dev/null) || return 1
  fm_dod_should_gate_ship_done "$kind" "$mode" "$line" || return 1
  at=$(status_line_at_epoch "$line" 2>/dev/null) || at=
  case "$at" in
    ''|*[!0-9]*) echo "error: the done report for task $ID carries no at= stamp; report readiness again" >&2; return 1 ;;
  esac
  reason=$(fm_dod_accept_ship_done "$kind" "$mode" "$wt" "$(fm_dod_meta_value "$META" project)" "$line") || {
    echo "error: readiness for task $ID was refused: $reason" >&2
    return 1
  }
  sha=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null) && when=$(git -C "$wt" log -1 --format=%ct "$sha") || return 1
  [ "$when" -le "$at" ] || {
    echo "error: named head $sha was committed after the done report at=$at; report readiness again" >&2
    return 1
  }
  printf '%s %s\n' "$sha" "$at"
}
# 0 while the record still holds what this landing read: the same recorded
# head, or still no head for an unrecorded report.
merge_recorded_head_unchanged() {
  if [ -n "$MERGE_PIN_AT" ]; then
    if grep -q '^local_done_head=' "$META"; then return 1; fi
  else
    [ "$(fm_dod_local_done_head "$META")" = "$MERGE_HEAD" ]
  fi
}
if grep -q '^local_done_head=' "$META"; then
  MERGE_EXPECTED_HEAD=$(fm_dod_local_done_head "$META")
else
  merge_ready=$(merge_unrecorded_ready_head) && MERGE_EXPECTED_HEAD=${merge_ready% *} && MERGE_PIN_AT=${merge_ready#* }
fi || {
  echo "error: missing or malformed local done head for task $ID; report readiness before approval" >&2
  exit 1
}

MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_lock_acquire_wait "$MERGE_CONTROL_LOCK"
MERGE_META_LOCK=$(fm_meta_lock_path "$META")
fm_lock_acquire_wait "$MERGE_META_LOCK"
if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
  echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
fi
if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
  echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
  exit 1
fi
MERGE_HEAD=$MERGE_EXPECTED_HEAD
merge_recorded_head_unchanged || {
  echo "error: task $ID local done head changed while waiting to merge; refusing" >&2
  exit 1
}

PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only; merge PR tasks with bin/fm-pr-merge.sh <id> <PR url> after approval" >&2; exit 1; }

BASE_BRANCH=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)
BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
  exit 1
fi
# MERGE_LAND is the commit that lands: the recorded head itself, or a
# content-equal branch tip chosen by content_equal_land_candidate below.
MERGE_LAND=
branch_tip() {
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}"
}
local_head_matches() {
  [ -n "$MERGE_LAND" ] && [ "$(branch_tip)" = "${MERGE_BRANCH_HEAD:-$MERGE_LAND}" ]
}
project_git_dir=$(git -C "$PROJ" rev-parse --absolute-git-dir) || {
  echo "error: cannot determine the project checkout's Git directory" >&2
  exit 1
}
MERGE_PROJECT_LOCK="$project_git_dir/fm-local-landing.lock"
fm_lock_acquire_wait "$MERGE_PROJECT_LOCK"
git -C "$PROJ" cat-file -e "$MERGE_HEAD^{commit}" 2>/dev/null || {
  echo "error: the recorded local done head $MERGE_HEAD is not a commit in $PROJ; refusing" >&2
  exit 1
}

# The landing branch: the task's recorded base when it has one, else the
# project's default branch. A recorded base is read from the task record only.
if [ -n "$BASE_BRANCH" ]; then
  fm_base_branch_valid "$BASE_BRANCH" local-only none "fm-merge-local.sh $ID" || exit 1
  git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$BASE_BRANCH" >/dev/null || {
    echo "error: task $ID lands on its recorded base branch '$BASE_BRANCH', but $PROJ has no local branch of that name; create or check it out there, then retry" >&2
    exit 1
  }
  DEFAULT=$BASE_BRANCH
else
  DEFAULT=$(fm_dod_project_default_branch "$PROJ") || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }
fi

# The project's main checkout must be on the landing branch and clean, so the
# fast-forward lands predictably (firstmate never writes here otherwise).
cur=$(git -C "$PROJ" symbolic-ref HEAD 2>/dev/null || echo "")
cur=${cur#refs/heads/}
if [ "$cur" != "$DEFAULT" ]; then
  if [ -n "$BASE_BRANCH" ]; then
    echo "error: $PROJ is on '$cur', but task $ID lands on its recorded base branch '$BASE_BRANCH'; check out $BASE_BRANCH in $PROJ before retrying, because the base named at intake is the landing branch and is not re-pointed here" >&2
  else
    echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT'; cannot merge safely" >&2
  fi
  exit 1
fi
if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi

refuse_diverged() {
  echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged)." >&2
  echo "Have the crewmate rebase $BRANCH onto $DEFAULT and report ready again, then retry." >&2
  exit 1
}

# The default branch moved past the recorded head, so the head cannot land as
# recorded. Accept the branch tip only when it carries exactly the recorded
# change applied to the current default branch (see the header).
content_equal_land_candidate() {
  local merged merge_status default_tree tip
  merged=$(git -C "$PROJ" merge-tree --write-tree "$before" "$MERGE_HEAD" 2>/dev/null) || {
    merge_status=$?
    if [ "$merge_status" -eq 1 ]; then
      echo "REFUSED: the recorded local done head $MERGE_HEAD conflicts with the current $DEFAULT ($before); the clean content-equal carrier proof failed before approval." >&2
      echo "After resolving the rebase and reporting readiness with a newer at= stamp, reconcile that report with:" >&2
      printf '  FM_HOME=%q FM_STATE_OVERRIDE=%q %q %q\n' "$FM_HOME" "$STATE" "$SCRIPT_DIR/fm-crew-state.sh" "$ID" >&2
      echo "Then retry this merge after configured approval. If readiness refuses the revised content, it needs a new task/approval record; repeating the merge cannot clear that refusal." >&2
    else
      echo "error: could not merge the recorded local done head onto $DEFAULT (git merge-tree --write-tree exit $merge_status; Git 2.38 or newer required); refusing" >&2
    fi
    exit 1
  }
  merged=$(printf '%s\n' "$merged" | head -1)
  default_tree=$(git -C "$PROJ" rev-parse --verify "$before^{tree}") || exit 1
  if [ "$merged" = "$default_tree" ]; then
    echo "REFUSED: the recorded change for task $ID is already on $DEFAULT; nothing to land." >&2
    exit 1
  fi
  tip=$(branch_tip) || {
    echo "error: branch $BRANCH is missing; refusing" >&2
    exit 1
  }
  git -C "$PROJ" merge-base --is-ancestor "$before" "$tip" || refuse_diverged
  if [ -n "$(git -C "$PROJ" rev-list --min-parents=2 "$before..$tip")" ]; then
    echo "REFUSED: $BRANCH has merge commits above $DEFAULT; only a linear rebase of the recorded change can land in its place." >&2
    exit 1
  fi
  if [ "$(git -C "$PROJ" rev-parse --verify "$tip^{tree}")" != "$merged" ]; then
    echo "error: branch $BRANCH content differs from the recorded local done head applied to $DEFAULT; refusing" >&2
    exit 1
  fi
  MERGE_LAND=$tip
}

# Clean fast-forward only: DEFAULT must be an ancestor of the landed commit.
before=$(git -C "$PROJ" rev-parse --verify "refs/heads/$DEFAULT^{commit}")
ancestor_status=0
git -C "$PROJ" merge-base --is-ancestor "$before" "$MERGE_HEAD" || ancestor_status=$?
case "$ancestor_status" in
  0)
    MERGE_LAND=$MERGE_HEAD
    local_head_matches || { echo "error: branch $BRANCH differs from the recorded local done head; refusing" >&2; exit 1; }
    ;;
  1)
    MERGE_BRANCH_HEAD=$(branch_tip) || exit 1
    if [ "$MERGE_BRANCH_HEAD" = "$MERGE_HEAD" ]; then
      replay_tree=$(python3 "$SCRIPT_DIR/fm-local-record-replay.py" "$PROJ" "$ID" "$MERGE_HEAD" "$before" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/local-landing-records.json") || exit 1
      MERGE_LAND=$(printf 'Replay records for task %s from %s\n' "$ID" "$MERGE_HEAD" | git -C "$PROJ" commit-tree "$replay_tree" -p "$before") || exit 1
      MERGE_REPLAY=1
    else
      MERGE_BRANCH_HEAD=
      content_equal_land_candidate
    fi
    ;;
  *)
    echo "error: could not compare $DEFAULT with the recorded local done head; refusing" >&2
    exit 1
    ;;
esac

# Every path the default branch has and the landed commit lacks must be
# confirmed by name (see the header); the operator states it, nothing infers it.
REMOVED_PATHS=()
path_listed() {  # <path> <list...>
  local want=$1 have
  shift
  for have in "$@"; do
    [ "$have" != "$want" ] || return 0
  done
  return 1
}
refuse_unconfirmed_deletions() {
  local path unconfirmed=0 extra=() retry
  MERGE_DELETIONS_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-merge-local-deletions.XXXXXX") || exit 1
  git -C "$PROJ" diff-tree -r -z --no-renames --diff-filter=D --name-only "$before" "$MERGE_LAND" \
    > "$MERGE_DELETIONS_TMP" || {
    echo "error: could not list the paths landing $BRANCH would remove from $DEFAULT; refusing" >&2
    exit 1
  }
  while IFS= read -r -d '' path; do
    REMOVED_PATHS+=("$path")
    path_listed "$path" ${CONFIRMED_DELETIONS[@]+"${CONFIRMED_DELETIONS[@]}"} || unconfirmed=1
  done < "$MERGE_DELETIONS_TMP"
  rm -f -- "$MERGE_DELETIONS_TMP"
  MERGE_DELETIONS_TMP=
  for path in ${CONFIRMED_DELETIONS[@]+"${CONFIRMED_DELETIONS[@]}"}; do
    path_listed "$path" ${REMOVED_PATHS[@]+"${REMOVED_PATHS[@]}"} || extra+=("$path")
  done
  if [ "${#extra[@]}" -gt 0 ]; then
    echo "error: --confirm-deletion names paths landing $BRANCH does not remove from $DEFAULT; refusing:" >&2
    printf '  %q\n' "${extra[@]}" >&2
    exit 1
  fi
  [ "$unconfirmed" -eq 1 ] || return 0
  echo "REFUSED: landing $BRANCH would delete ${#REMOVED_PATHS[@]} path(s) that $DEFAULT has:" >&2
  printf '  %q\n' "${REMOVED_PATHS[@]}" >&2
  echo "If the branch's content came from an older base, these may be files a commit already on $DEFAULT added; have the crewmate restore them and report ready again." >&2
  retry="$SCRIPT_DIR/fm-merge-local.sh $ID"
  for path in "${REMOVED_PATHS[@]}"; do
    retry="$retry --confirm-deletion $(printf '%q' "$path")"
  done
  echo "If the branch deleted them on purpose, state that by retrying with:" >&2
  echo "  $retry" >&2
  exit 1
}
refuse_unconfirmed_deletions
# Even a fast-forward snapshot must not silently delete shared record content.
python3 "$SCRIPT_DIR/fm-local-record-replay.py" "$PROJ" "$ID" "$MERGE_LAND" "$before" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/local-landing-records.json" --validate-records || exit 1

hold_status=0
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
case "$hold_status" in
  0)
    echo "error: task $ID is still held for the captain; release it before merging" >&2
    exit 1
    ;;
  1|3) ;;
  *)
    echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
    exit 1
    ;;
esac
# Recheck after the approval read. Git's ref transaction below verifies and
# locks the worker head together with the landing-branch update.
if ! merge_recorded_head_unchanged || ! local_head_matches; then
  echo "error: local done head or branch changed during approval check; refusing" >&2
  exit 1
fi
merge_status=0
# Stage the fast-forward with Git's two-tree checkout, which preserves local
# changes made since the clean-tree check and refuses obstructing files.
git -C "$PROJ" read-tree -m -u "$before" "$MERGE_LAND" || exit $?
git -C "$PROJ" update-ref -m "merge $BRANCH: Fast-forward" --stdin >/dev/null <<EOF || merge_status=$?
start
verify refs/heads/$BRANCH ${MERGE_BRANCH_HEAD:-$MERGE_LAND}
update refs/heads/$DEFAULT $MERGE_LAND $before
prepare
commit
EOF
if [ "$merge_status" -ne 0 ]; then
  # The transaction left the landing branch untouched. Undo only the staged fast-forward;
  # the two-tree checkout also protects any intervening local edits here.
  git -C "$PROJ" read-tree -m -u "$MERGE_LAND" "$before" || {
    echo "error: local merge refused and checkout restoration failed in $PROJ" >&2
    exit 1
  }
fi
if [ "$merge_status" -eq 0 ] && [ -n "$MERGE_PIN_AT" ] \
  && ! merge_pin_reason=$(fm_dod_pin_local_done_head "$STATE" "$ID" "$META" "$MERGE_HEAD" "$(cat "$META")" "$MERGE_PIN_AT" meta-locked); then
  echo "warning: landed $MERGE_LAND, but could not record local_done_head=$MERGE_HEAD for task $ID: $merge_pin_reason" >&2
fi
fm_lock_release "$MERGE_META_LOCK" || true
MERGE_META_LOCK=
fm_lock_release "$MERGE_CONTROL_LOCK" || true
MERGE_CONTROL_LOCK=
[ "$merge_status" -eq 0 ] || exit "$merge_status"
after=$(git -C "$PROJ" rev-parse --short "refs/heads/$DEFAULT")
fm_lock_release "$MERGE_PROJECT_LOCK" || true
MERGE_PROJECT_LOCK=
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true
[ "${#REMOVED_PATHS[@]}" -eq 0 ] \
  || echo "note: landing deleted ${#REMOVED_PATHS[@]} path(s) the operator confirmed as deliberate" >&2
[ "$MERGE_REPLAY" -eq 0 ] || echo "proof: replay preserved every line and task object belonging to other tasks"
if [ "$MERGE_REPLAY" -eq 1 ]; then
  echo "note: replayed $BRANCH at $MERGE_LAND, preserving records from $DEFAULT and entry from recorded done head $MERGE_HEAD" >&2
elif [ "$MERGE_LAND" != "$MERGE_HEAD" ]; then
  echo "note: landed $BRANCH at $MERGE_LAND, whose tree equals recorded done head $MERGE_HEAD applied to $DEFAULT" >&2
fi
# A content-equal landing proves both directions from the landed state: the
# checkout and index are byte-identical to the landed branch tip, and every path
# the default branch had before is still there unless confirmed as deleted.
content_equal_landing_proof() {
  local files before_paths path proof_target="branch $BRANCH at $MERGE_LAND" lost=()
  if [ "$(git -C "$PROJ" rev-parse --verify --quiet "refs/heads/$DEFAULT^{tree}")" != "$(git -C "$PROJ" rev-parse --verify --quiet "$MERGE_LAND^{tree}")" ] \
    || ! git -C "$PROJ" diff --quiet --no-ext-diff --no-textconv "$MERGE_LAND" -- \
    || ! git -C "$PROJ" diff --cached --quiet --no-ext-diff "$MERGE_LAND" --; then
    echo "error: landed $MERGE_LAND on $DEFAULT, but the checkout in $PROJ is not byte-identical to branch $BRANCH; inspect it before anything else lands" >&2
    return 1
  fi
  files=$(git -C "$PROJ" ls-tree -r -z --name-only "$MERGE_LAND" | tr -cd '\0' | wc -c | tr -d ' ')
  [ "$MERGE_REPLAY" -eq 0 ] || proof_target="record replay $MERGE_LAND for branch $BRANCH"
  echo "proof: all $files file(s) in the landed $DEFAULT index and checkout are byte-identical to $proof_target"
  before_paths=$(git -C "$PROJ" ls-tree -r -z --name-only "$before" | tr -cd '\0' | wc -c | tr -d ' ')
  while IFS= read -r -d '' path; do
    path_listed "$path" ${REMOVED_PATHS[@]+"${REMOVED_PATHS[@]}"} || lost+=("$path")
  done < <(git -C "$PROJ" diff-tree -r -z --no-renames --diff-filter=D --name-only "$before" "refs/heads/$DEFAULT")
  if [ "${#lost[@]}" -gt 0 ]; then
    echo "error: landed $MERGE_LAND on $DEFAULT, but ${#lost[@]} path(s) present before the landing are missing:" >&2
    printf '  %q\n' "${lost[@]}" >&2
    return 1
  fi
  echo "proof: all $before_paths path(s) on $DEFAULT before the landing ($before) are present after it except ${#REMOVED_PATHS[@]} confirmed deletion(s); none missing"
}
proof_status=0
[ "$MERGE_LAND" = "$MERGE_HEAD" ] || content_equal_landing_proof || proof_status=$?
echo "merged $BRANCH into local $DEFAULT ($before -> $after) in $PROJ"
exit "$proof_status"
