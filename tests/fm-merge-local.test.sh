#!/usr/bin/env bash
# Local-only landing must use the durable done head, including across races.
# Once main moves past that head, a branch tip lands only when its content
# equals the recorded change applied to the current main.
# A landing that removes paths main has refuses unless each is confirmed.
# A newer report may move the recorded head only to a rebase, a continuation,
# a re-application through a resolved conflict, or identical task-changed files.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-merge-local)

# fm-merge-local.sh refuses the supervision branch actor, because local-only
# landing is main-owned; tests/lib.sh pins the main actor, and the branch-actor
# case below sets it per call.
fm_git_identity fmtest fmtest@example.invalid

make_case() {
  local name=$1
  assert_no_record_violation
  CASE="$TMP_ROOT/$name"
  PROJ="$CASE/project"
  WT="$CASE/worker"
  HOME_DIR="$CASE/home"
  META="$HOME_DIR/state/local-task.meta"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$HOME_DIR/bin"
  printf '#!/bin/sh\nexit 0\n' > "$HOME_DIR/bin/fm-guard.sh"
  chmod +x "$HOME_DIR/bin/fm-guard.sh"
  fm_git_worktree "$PROJ" "$WT" fm/local-task
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" commit -q -m X
  X=$(git -C "$WT" rev-parse HEAD)
  printf 'kind=ship\nmode=local-only\nbranch=fm/local-task\nproject=%s\nworktree=%s\nspawn_gen=fixture-1\n' \
    "$PROJ" "$WT" > "$META"
}

# record_done [<at-epoch>|-]: report ready at that stamp (default 1790000000);
# "-" sends a report with no at= stamp.
record_done() {
  local line='done [at=1790000000]: ready in branch fm/local-task'
  case "${1:-}" in
    '') ;;
    -) line='done: ready in branch fm/local-task' ;;
    *) line="done [at=$1]: ready in branch fm/local-task" ;;
  esac
  FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
    "$line" "$HOME_DIR/state" local-task "$META"
}

# run_landing <task> [args...]: one landing attempt. Whatever the reason, a
# refused landing must leave the task record byte-identical (or still absent);
# only a fixture that writes the record itself mid-landing sets
# FIXTURE_WRITES_RECORD=1. Callers often run this in a command substitution,
# where fail cannot end the suite, so a violation is also written to
# $RECORD_VIOLATIONS and checked by assert_no_record_violation.
RECORD_VIOLATIONS="$TMP_ROOT/record-violations"
record_violation() {
  printf '%s: %s\n' "${CASE##*/}" "$1" >> "$RECORD_VIOLATIONS"
  fail "$1"
}
assert_no_record_violation() {
  [ ! -s "$RECORD_VIOLATIONS" ] || fail "a refused landing changed its task record: $(cat "$RECORD_VIOLATIONS")"
}
run_landing() {
  local task=$1 meta="$HOME_DIR/state/$1.meta" before="$CASE/record-before-landing" rc=0
  shift
  rm -f -- "$before"
  [ ! -e "$meta" ] || cp -p -- "$meta" "$before"
  FM_ROOT_OVERRIDE="$HOME_DIR" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "${MERGE_SCRIPT:-$ROOT/bin/fm-merge-local.sh}" "$task" "$@" || rc=$?
  if [ "$rc" -ne 0 ] && [ "${FIXTURE_WRITES_RECORD:-0}" != 1 ]; then
    if [ -e "$before" ]; then
      cmp -s -- "$before" "$meta" || record_violation "a refused landing (exit $rc) changed the task record"
    else
      [ ! -e "$meta" ] || record_violation "a refused landing (exit $rc) created a task record"
    fi
  fi
  return "$rc"
}

land() {
  run_landing "${1:-local-task}"
}

assert_refused() {
  local out rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "landing unexpectedly succeeded: $out"
  assert_no_record_violation
  assert_contains "$out" 'comparison: recorded readiness' 'refusal omitted comparison context'
  if [ -f "$META" ]; then
    assert_contains "$out" "$(git -C "$PROJ" rev-parse refs/heads/fm/local-task)" 'refusal omitted candidate head'
    assert_contains "$out" "$BASE" 'refusal omitted local line head'
  fi
  assert_contains "$out" 'retry after configured approval' 'refusal omitted recovery action'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refusal moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'refusal left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'refusal left approved files behind'
}

test_branch_advance_does_not_change_approval() {
  make_case advanced
  record_done || fail 'done head was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  assert_refused
  # Re-reading the old done report must not silently approve Y.
  record_done >/dev/null 2>&1 && fail 'stale done report was rebound to Y'
  git -C "$WT" reset -q --hard "$X"
  land >/dev/null || fail 'approved X did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'landing did not use X'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'landing left a dirty checkout'
  pass 'branch advance refuses, and restoring the reported X lands exactly X'
}

# Ready, then main moves, then the worker rebases and reports ready again.
move_main_and_rebase() {
  printf 'other\n' > "$PROJ/other.txt"
  git -C "$PROJ" add other.txt
  git -C "$PROJ" commit -q -m 'main moves'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" rebase -q main
  Y=$(git -C "$WT" rev-parse HEAD)
}

test_rebased_same_change_replaces_recorded_head() {
  make_case rebased
  record_done 1790000100 || fail 'first ready report was not accepted'
  move_main_and_rebase
  record_done 1790000200 || fail 'ready report after a rebase of the same change was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'the record still names the pre-rebase head'
  [ "$(fm_dod_local_done_at "$META")" = 1790000200 ] || fail 'the record did not take the newer stamp'
  land >/dev/null || fail 'the rebased head did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$Y" ] || fail 'landing did not use the rebased head'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not bring the change'
  [ "$(cat "$PROJ/other.txt")" = 'other' ] || fail 'landing lost the newer main'
  pass 'a ready report after rebasing the same change re-records the head and lands it'
}

# Ready at X, then main moves and the worker rebases without reporting again.
# Re-reading the bound report, or an unstamped one, must not move the record to
# the rebased head; the content check still lands the rebase as approved X.
test_rereading_a_bound_report_cannot_take_a_rebase() {
  local line
  make_case rebased-reread
  record_done 1790000100 || fail 'first ready report was not accepted'
  move_main_and_rebase
  cp -p -- "$META" "$CASE/record-before-reread"
  for line in 1790000100 1790000050 -; do
    record_done "$line" >/dev/null 2>&1 && fail "re-reading report $line moved the record to the rebase"
    cmp -s -- "$CASE/record-before-reread" "$META" || fail "refused report $line changed the task record"
  done
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail 'the record no longer names the reported head'
  land >/dev/null 2>&1 || fail 'the content check did not land the rebase of the recorded change'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$Y" ] || fail 'landing did not use the rebased branch tip'
  cmp -s -- "$CASE/record-before-reread" "$META" || fail 'landing rewrote the task record'
  pass 'a re-read or unstamped report never moves the record to an unreported rebase'
}

test_rebased_revision_or_unbranched_head_refuses() {
  make_case rebased-changed
  record_done || fail 'first ready report was not accepted'
  move_main_and_rebase
  printf 'revised\n' > "$WT/approved.txt"
  git -C "$WT" commit -q -a --amend -m 'X revised'
  record_done >/dev/null 2>&1 && fail 'a rebase that changed the content replaced the record'
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail 'changed content moved the record'
  assert_refused

  make_case rebased-off-branch
  record_done || fail 'first ready report was not accepted'
  move_main_and_rebase
  git -C "$WT" checkout -q --detach "$Y"
  git -C "$PROJ" branch -q side "$Y"
  git -C "$PROJ" branch -q -f fm/local-task "$X"
  record_done >/dev/null 2>&1 && fail 'a head the ship branch does not point at replaced the record'
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail 'an off-branch head moved the record'
  assert_refused
  pass 'a rebase with different content, or a head off the ship branch, keeps the recorded head and refuses'
}

test_missing_and_malformed_head_refuse() {
  local value
  for value in missing empty abbreviated expression duplicate; do
    make_case "$value"
    case "$value" in
      missing) ;;
      empty) printf 'local_done_head=\n' >> "$META" ;;
      abbreviated) printf 'local_done_head=%s\n' "${X:0:8}" >> "$META" ;;
      expression) printf 'local_done_head=refs/heads/fm/local-task\n' >> "$META" ;;
      duplicate) printf 'local_done_head=%s\nlocal_done_head=%s\n' "$X" "$X" >> "$META" ;;
    esac
    assert_refused
  done
  pass 'missing, malformed and ambiguous done heads refuse without moving main'
}

# A refusal and the accepted retry both keep the whole record, spawn
# generation included, so cleanup can still identify this incarnation.
test_refused_then_accepted_landing_keeps_whole_record() {
  local before="$TMP_ROOT/kept-record"
  make_case kept
  record_done || fail 'done head was not accepted'
  [ "$(grep -c '^spawn_gen=fixture-1$' "$META")" = 1 ] || fail 'fixture record lacks its spawn generation'
  cp -p -- "$META" "$before"
  printf 'dirty\n' > "$PROJ/untracked.txt"
  land >/dev/null 2>&1 && fail 'landing into a dirty checkout succeeded'
  assert_no_record_violation
  rm -f -- "$PROJ/untracked.txt"
  land >/dev/null || fail 'the retry after the refusal did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the retry did not land X'
  cmp -s -- "$before" "$META" || fail 'a successful landing changed the task record'
  [ "$(grep -c '^spawn_gen=fixture-1$' "$META")" = 1 ] || fail 'the landed record lost its spawn generation'
  pass 'a refused landing and its accepted retry both leave the whole record, spawn generation included'
}

# A Git shim moves the branch inside the final ref-changing Git invocation.
# It is a scheduling seam only: every Git operation still uses the real binary.
test_change_after_hold_check_refuses() {
  local real_git out rc
  real_git=$(command -v git)
  make_case race-branch
  record_done || fail 'race fixture done was not accepted'
  git -C "$WT" commit -q --allow-empty -m Y
  Y=$(git -C "$WT" rev-parse HEAD)
  git -C "$WT" reset -q --hard "$X"
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *' merge --ff-only '*|*' update-ref '*' --stdin')
    "$REAL_GIT" -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y" || exit $?
    printf 'moved\n' > "$RACE_MARKER"
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$CASE/fakebin/git"
  rc=0
  out=$(PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" RACE_MARKER="$CASE/moved" \
    RACE_PROJ="$PROJ" RACE_Y="$Y" land 2>&1) || rc=$?
  [ -f "$CASE/moved" ] || fail 'branch race was not exercised'
  [ "$(git -C "$PROJ" rev-parse refs/heads/fm/local-task)" = "$Y" ] || fail 'worker branch did not move'
  [ "$rc" -ne 0 ] || fail "branch race unexpectedly landed: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'branch race moved main'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'branch race left a dirty checkout'
  [ ! -e "$PROJ/approved.txt" ] || fail 'branch race left approved files behind'
  pass 'a branch move inside the final Git invocation refuses without changing main or its checkout'
}

test_diverged_default_refuses() {
  make_case diverged
  record_done || fail 'diverged fixture done was not accepted'
  git -C "$PROJ" commit -q --allow-empty -m diverged
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  assert_refused
  pass 'a diverged default branch refuses without changing main or its checkout'
}

test_change_during_approval_check_refuses() {
  local mode out rc
  for mode in branch approval; do
    make_case "approval-$mode"
    record_done || fail 'approval race fixture done was not accepted'
    git -C "$WT" commit -q --allow-empty -m Y
    Y=$(git -C "$WT" rev-parse HEAD)
    git -C "$WT" reset -q --hard "$X"
    cp -R "$ROOT/bin" "$CASE/toolbin"
    cat > "$CASE/toolbin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
if [ "$RACE_MODE" = branch ]; then
  git -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y"
else
  printf 'local_done_head=%s\n' "$RACE_Y" >> "$RACE_META"
fi
exit 3
SH
    rc=0
    out=$(MERGE_SCRIPT="$CASE/toolbin/fm-merge-local.sh" RACE_MODE="$mode" FIXTURE_WRITES_RECORD=1 \
      RACE_PROJ="$PROJ" RACE_Y="$Y" RACE_META="$META" land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "approval race succeeded: $out"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'approval race moved main'
  done
  pass 'approval and branch changes during the hold read refuse without moving main'
}

test_snapshot_cannot_pin_a_replacement_task() {
  local captured
  make_case stale-snapshot
  captured="$CASE/local-task.meta"
  cp "$META" "$captured"
  printf 'spawn_gen=replacement\n' >> "$META"
  FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
    'done: ready' "$HOME_DIR/state" local-task "$captured" >/dev/null 2>&1 \
    && fail 'a stale snapshot pinned a replacement task'
  assert_no_regex '^local_done_head=' "$META" 'stale snapshot changed live readiness'
  pass 'captured metadata cannot pin a replacement task generation'
}

test_done_recording_preserves_caller_locks() {
  local caller
  for caller in ledger teardown; do
    make_case "locked-$caller"
    (
      # shellcheck disable=SC2030 # The fixture environment stays inside this isolated subshell.
      local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      # shellcheck disable=SC2030 # The fixture control lock is subshell-local by design.
      local lock control='' owner
      lock=$(fm_meta_lock_path "$META") || exit 1
      if [ "$caller" = teardown ]; then
        control="$HOME_DIR/state/.control-local-task.lock"
        fm_lock_try_acquire "$control" || exit 1
      fi
      fm_lock_try_acquire "$lock" || exit 1
      fm_current_pid owner || exit 1
      trap 'fm_lock_release "$lock"; [ -z "$control" ] || fm_lock_release "$control"' EXIT
      FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: ready' "$HOME_DIR/state" local-task "$META" meta-locked || exit 1
      [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
      FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: ready again' "$HOME_DIR/state" local-task "$META" meta-locked || exit 1
      git -C "$WT" commit -q --allow-empty -m Y || exit 1
      if FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
        'done: changed' "$HOME_DIR/state" local-task "$META" meta-locked >/dev/null; then
        exit 1
      fi
      [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
      [ "$(cat "$lock/pid")" = "$owner" ] || exit 1
      [ -z "$control" ] || [ "$(cat "$control/pid")" = "$owner" ] || exit 1
    ) || fail "$caller: done recording failed or changed the caller's locks"
  done
  pass 'ledger and teardown record the first done head without reacquiring or releasing caller locks'
}

test_control_locked_done_recording_takes_metadata_lock() {
  (
    local holder i control lock
    make_case control-locked
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
    (
      local FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state"
      # shellcheck source=bin/fm-wake-lib.sh
      . "$ROOT/bin/fm-wake-lib.sh"
      lock=$(fm_meta_lock_path "$META") || exit 1
      fm_lock_try_acquire "$lock" || exit 1
      trap 'fm_lock_release "$lock"' EXIT
      : > "$CASE/meta-held"
      i=0
      while [ ! -e "$CASE/release-meta" ] && [ "$i" -lt 600 ]; do
        sleep 0.05
        i=$((i + 1))
      done
      [ -e "$CASE/release-meta" ] || exit 1
      fm_lock_release "$lock" || exit 1
      : > "$CASE/meta-released"
    ) &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    holder=$!
    # shellcheck disable=SC2031 # The cleanup releases the control lock this shell acquired.
    trap 'kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; [ -z "$control" ] || fm_lock_release "$control" || true' EXIT
    i=0
    while [ ! -e "$CASE/meta-held" ] && [ "$i" -lt 600 ]; do
      sleep 0.05
      i=$((i + 1))
    done
    [ -e "$CASE/meta-held" ] || exit 1
    control="$HOME_DIR/state/.control-local-task.lock"
    fm_lock_try_acquire "$control" || exit 1
    FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
      'done: ready' "$HOME_DIR/state" local-task "$META" control-locked >/dev/null 2>&1 && exit 1
    assert_no_regex '^local_done_head=' "$META" 'the pin published while another process held the metadata lock'
    : > "$CASE/release-meta"
    wait "$holder" || exit 1
    holder=''
    [ -e "$CASE/meta-released" ] || exit 1
    FM_HOME="$HOME_DIR" fm_dod_accept_ship_done ship local-only "$WT" "$PROJ" \
      'done: ready' "$HOME_DIR/state" local-task "$META" control-locked || exit 1
    [ "$(fm_dod_local_done_head "$META")" = "$X" ] || exit 1
    [ "$(grep -c '^local_done_head=' "$META")" = 1 ] || exit 1
    fm_lock_release "$control" || exit 1
    control=''
    trap - EXIT
  ) || fail 'control-locked done recording did not take and honour the metadata lock'
  pass 'control-locked done recording skips only the control lock and publishes the head once'
}

test_two_tasks_cannot_undo_a_same_tree_landing() {
  local real_git real_sleep other first_pid second_pid first_rc=0 second_rc=0 i project_lock
  make_case same-tree
  record_done || fail 'first task readiness was not accepted'
  other=$(printf 'second task\n' | git -C "$PROJ" commit-tree "$X^{tree}" -p "$BASE")
  git -C "$PROJ" update-ref refs/heads/fm/other-task "$other"
  printf 'kind=ship\nmode=local-only\nbranch=fm/other-task\nproject=%s\nspawn_gen=fixture-2\nlocal_done_head=%s\n' \
    "$PROJ" "$other" > "$HOME_DIR/state/other-task.meta"
  [ "$other" != "$X" ] || fail 'same-tree commits were not distinct'
  [ "$(git -C "$PROJ" rev-parse "$other^{tree}")" = "$(git -C "$PROJ" rev-parse "$X^{tree}")" ] \
    || fail 'the two approved commits have different trees'
  real_git=$(command -v git)
  real_sleep=$(command -v sleep)
  project_lock="$(git -C "$PROJ" rev-parse --absolute-git-dir)/fm-local-landing.lock"
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
wait_for() {
  local i=0
  while [ ! -f "$RACE_DIR/$1" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$RACE_DIR/$1" ]
}
case "$*" in
  *' read-tree -m -u '*)
    if [ ! -f "$RACE_DIR/$RACE_ROLE.staged" ]; then
      : > "$RACE_DIR/$RACE_ROLE.ready"
      if [ "$RACE_ROLE" = first ]; then
        wait_for release-first || exit 90
      else
        wait_for first.staged || exit 91
      fi
      "$REAL_GIT" "$@" || exit $?
      : > "$RACE_DIR/$RACE_ROLE.staged"
      exit 0
    fi
    ;;
  *' update-ref '*' --stdin')
    if [ "$RACE_ROLE" = first ]; then
      if [ -f "$RACE_DIR/second.ready" ]; then
        wait_for second.staged || exit 92
      fi
    else
      wait_for first.updated || exit 93
    fi
    "$REAL_GIT" "$@" || exit $?
    : > "$RACE_DIR/$RACE_ROLE.updated"
    exit 0
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  cat > "$CASE/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "$RACE_ROLE" = second ] && [ -d "$RACE_PROJECT_LOCK" ] \
  && [ -d "$RACE_CONTROL_LOCK" ] && [ ! -f "$RACE_DIR/second.ready" ]; then
  : > "$RACE_DIR/second.waiting"
fi
exec "$REAL_SLEEP" "$@"
SH
  chmod +x "$CASE/fakebin/git" "$CASE/fakebin/sleep"
  (
    first_pid='' second_pid=''
    trap ': > "$CASE/release-first"; [ -z "$first_pid" ] || { kill "$first_pid" 2>/dev/null || true; wait "$first_pid" 2>/dev/null || true; }; [ -z "$second_pid" ] || { kill "$second_pid" 2>/dev/null || true; wait "$second_pid" 2>/dev/null || true; }' EXIT
    PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" REAL_SLEEP="$real_sleep" RACE_DIR="$CASE" RACE_ROLE=first \
      RACE_PROJECT_LOCK="$project_lock" RACE_CONTROL_LOCK="$HOME_DIR/state/.control-other-task.lock" \
      land > "$CASE/first.out" 2>&1 &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    first_pid=$!
    i=0
    # A first landing that exits before its checkout update was refused, not
    # raced; name its own output so a refusal cannot read as corruption.
    while [ ! -f "$CASE/first.ready" ] && [ "$i" -lt 300 ]; do
      kill -0 "$first_pid" 2>/dev/null || break
      sleep 0.1
      i=$((i + 1))
    done
    [ -f "$CASE/first.ready" ] || fail "first landing never reached its checkout update: $(cat "$CASE/first.out")"
    PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" REAL_SLEEP="$real_sleep" RACE_DIR="$CASE" RACE_ROLE=second \
      RACE_PROJECT_LOCK="$project_lock" RACE_CONTROL_LOCK="$HOME_DIR/state/.control-other-task.lock" \
      land other-task > "$CASE/second.out" 2>&1 &
    # shellcheck disable=SC2031 # The background PID is captured immediately in this shell.
    second_pid=$!
    i=0
    while [ "$i" -lt 300 ]; do
      [ ! -f "$CASE/second.ready" ] || break
      if [ -f "$CASE/second.waiting" ]; then
        [ -d "$project_lock" ] || fail 'the contended project lock disappeared'
        kill -0 "$second_pid" 2>/dev/null || fail 'second landing exited before contending'
        break
      fi
      sleep 0.1
      i=$((i + 1))
    done
    [ "$i" -lt 300 ] || fail 'second landing neither prepared nor contended for the checkout'
    : > "$CASE/release-first"
    wait "$first_pid" || first_rc=$?
    wait "$second_pid" || second_rc=$?
    first_pid='' second_pid=''
    [ "$first_rc" -eq 0 ] || fail "first landing failed: $(cat "$CASE/first.out")"
    [ "$second_rc" -ne 0 ] || fail "second landing unexpectedly succeeded: $(cat "$CASE/second.out")"
    [ -f "$CASE/first.updated" ] || fail 'the first ref transaction did not run'
    if [ -f "$CASE/second.ready" ]; then
      [ -f "$CASE/second.staged" ] || fail 'the competing checkout was never staged'
    fi
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the competing task moved the landed head'
    [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'the competing task reverted the landed files'
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'the competing task dirtied the landed checkout'
  ) || fail 'two-task same-tree landing case failed; the line above names the broken expectation'
  pass 'two approved tasks with the same tree cannot roll back a successful landing'
}

# Move main past the recorded head with an unrelated commit, as another landing would.
advance_main() {
  printf 'other work\n' > "$PROJ/other.txt"
  git -C "$PROJ" add other.txt
  git -C "$PROJ" commit -q -m other
  BASE=$(git -C "$PROJ" rev-parse HEAD)
}

assert_moved_main_refused() {
  local out rc=0 label=$1
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "$label: landing unexpectedly succeeded: $out"
  assert_no_record_violation
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "$label: refusal moved main"
  [ "$(git -C "$PROJ" rev-parse "refs/heads/fm/local-task")" = "$(git -C "$WT" rev-parse HEAD)" ] \
    || fail "$label: refusal moved the ship branch"
  LAST_OUT=$out
}

assert_landed_tip() {
  local tip out label=$1
  tip=$(git -C "$WT" rev-parse HEAD)
  out=$(land 2>&1) || fail "$label: landing refused: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$tip" ] || fail "$label: main is not the branch tip"
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail "$label: approved content missing"
  [ "$(cat "$PROJ/other.txt")" = 'other work' ] || fail "$label: main's newer content missing"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "$label: landing left a dirty checkout"
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail "$label: landing changed the recorded head"
  assert_contains "$out" "whose tree equals recorded done head $X" "$label: landing did not name the recorded head"
  assert_contains "$out" "file(s) in the landed main index and checkout are byte-identical to branch fm/local-task at $tip" "$label: no landed-files proof"
  assert_contains "$out" "are present after it except 0 confirmed deletion(s); none missing" "$label: no main-paths proof"
}

test_stale_commit_name_lands_rebased_branch() {
  make_case stale-name
  record_done || fail 'stale-name fixture done was not accepted'
  advance_main
  git -C "$WT" -c advice.skippedCherryPicks=false rebase -q main
  [ "$(git -C "$WT" rev-parse HEAD)" != "$X" ] || fail 'rebase kept the recorded commit name'
  assert_landed_tip 'stale name'
  pass 'a rebase of the recorded head onto a moved main lands under its new commit name'
}

test_content_equal_branch_lands() {
  make_case content-equal
  record_done || fail 'content-equal fixture done was not accepted'
  advance_main
  # Rebuild the same change as two commits with different messages.
  git -C "$WT" reset -q --hard main
  printf 'approved' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" commit -q -m 'first half'
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" commit -q -am 'second half'
  [ -z "$(git -C "$WT" diff "$X" HEAD -- approved.txt)" ] || fail 'rebuilt change differs from X'
  assert_landed_tip 'content equal'
  pass 'a branch rebuilt with different history but the same content as the recorded change lands'
}

test_differing_tree_refuses_after_main_moves() {
  make_case differing
  record_done || fail 'differing fixture done was not accepted'
  advance_main
  git -C "$WT" -c advice.skippedCherryPicks=false rebase -q main
  printf 'unapproved\n' > "$WT/extra.txt"
  git -C "$WT" add extra.txt
  git -C "$WT" commit -q -m extra
  assert_moved_main_refused 'differing tree'
  assert_contains "$LAST_OUT" 'content differs from the recorded local done head' 'differing tree refusal reason'
  [ ! -e "$PROJ/extra.txt" ] || fail 'differing tree left unapproved files behind'
  [ ! -e "$PROJ/approved.txt" ] || fail 'differing tree left approved files behind'
  pass 'a rebased branch whose content differs from the recorded change refuses'
}

test_conflicting_change_refuses_after_main_moves() {
  make_case conflict
  record_done || fail 'conflict fixture done was not accepted'
  printf 'main version\n' > "$PROJ/approved.txt"
  git -C "$PROJ" add approved.txt
  git -C "$PROJ" commit -q -m 'main edits the same file'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  # A worker's resolution that keeps X's text is still new, unreviewed content.
  git -C "$WT" reset -q --hard main
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" commit -q -am resolved
  assert_moved_main_refused 'conflict'
  assert_contains "$LAST_OUT" 'conflicts with the current main' 'conflict refusal reason'
  assert_contains "$LAST_OUT" "$X conflicts with the current main ($BASE)" 'conflict refusal omitted the compared heads'
  assert_contains "$LAST_OUT" 'carrier proof failed before approval' 'conflict refusal blamed the approval recheck'
  assert_contains "$LAST_OUT" "FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$HOME_DIR/state $ROOT/bin/fm-crew-state.sh local-task" 'conflict refusal omitted the readiness reconciliation command'
  [ "$(cat "$PROJ/approved.txt")" = 'main version' ] || fail 'conflict refusal changed main content'
  pass 'a recorded change that conflicts with the moved main refuses even after a resolution'
}

test_uncommitted_work_refuses_after_main_moves() {
  local kind
  for kind in tracked untracked; do
    make_case "dirty-$kind"
    record_done || fail 'dirty fixture done was not accepted'
    advance_main
    git -C "$WT" -c advice.skippedCherryPicks=false rebase -q main
    if [ "$kind" = tracked ]; then
      printf 'local edit\n' >> "$PROJ/other.txt"
    else
      printf 'stray\n' > "$PROJ/stray.txt"
    fi
    assert_moved_main_refused "uncommitted $kind"
    assert_contains "$LAST_OUT" 'dirty working tree' "uncommitted $kind refusal reason"
    [ ! -e "$PROJ/approved.txt" ] || fail "uncommitted $kind left approved files behind"
  done
  pass 'uncommitted work in the project checkout refuses a content-equal landing'
}

test_already_landed_content_not_landed_twice() {
  local twin mode
  for mode in recorded rebased; do
    make_case "landed-$mode"
    record_done || fail 'already-landed fixture done was not accepted'
    # Another task already landed the same content under a different commit.
    twin=$(printf 'twin task\n' | git -C "$PROJ" commit-tree "$X^{tree}" -p "$(git -C "$PROJ" rev-parse main)")
    git -C "$PROJ" merge -q --ff-only "$twin"
    BASE=$twin
    [ "$mode" = recorded ] || git -C "$WT" -c advice.skippedCherryPicks=false rebase -q main
    assert_moved_main_refused "already landed ($mode)"
    assert_contains "$LAST_OUT" 'already on main; nothing to land' "already landed ($mode) refusal reason"
    [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail "already landed ($mode) changed main content"
  done
  pass 'content already on main is refused rather than landed a second time'
}

test_merge_history_refuses_after_main_moves() {
  make_case merge-history
  record_done || fail 'merge-history fixture done was not accepted'
  advance_main
  git -C "$WT" merge -q --no-edit main
  [ "$(git -C "$WT" rev-parse 'HEAD^{tree}')" = "$(git -C "$PROJ" merge-tree --write-tree main "$X" | head -1)" ] \
    || fail 'merge fixture does not carry the recorded change'
  assert_moved_main_refused 'merge history'
  assert_contains "$LAST_OUT" 'merge commits above main' 'merge history refusal reason'
  pass 'a branch that merged main instead of rebasing refuses even with matching content'
}

test_missing_recorded_commit_refuses() {
  make_case missing-commit
  printf 'local_done_head=%s\n' "$(printf '%040d' 0 | tr 0 a)" >> "$META"
  assert_refused
  pass 'a well-formed recorded head that names no commit refuses'
}

land_confirming() {
  MERGE_SCRIPT='' run_landing local-task "$@"
}

# Main gains files after the worker started, as an earlier landing would.
main_adds_files() {
  local path
  for path in "$@"; do
    printf 'landed %s\n' "$path" > "$PROJ/$path"
    git -C "$PROJ" add -- "$path"
  done
  git -C "$PROJ" commit -q -m 'earlier landing adds files'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
}

assert_deletion_refused() {
  local label=$1 out rc=0
  shift
  out=$(land_confirming "$@" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "$label: landing unexpectedly succeeded: $out"
  assert_no_record_violation
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "$label: refusal moved main"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "$label: refusal left a dirty checkout"
  [ ! -e "$PROJ/approved.txt" ] || fail "$label: refusal left approved files behind"
  LAST_OUT=$out
}

test_landing_that_drops_landed_files_refuses_by_name() {
  local stale tip
  make_case drops-landed
  main_adds_files kept.txt 'lost two.txt'
  # The worker's commit sits on main but its content came from the older base.
  stale=$(printf 'stale content\n' | git -C "$PROJ" commit-tree "$X^{tree}" -p "$BASE")
  git -C "$WT" reset -q --hard "$stale"
  record_done || fail 'stale-content fixture done was not accepted'
  assert_deletion_refused 'unconfirmed'
  assert_contains "$LAST_OUT" 'would delete 2 path(s) that main has' 'refusal did not count the paths'
  assert_contains "$LAST_OUT" '  kept.txt' 'refusal did not name kept.txt'
  assert_contains "$LAST_OUT" '  lost\ two.txt' 'refusal did not name lost two.txt'
  assert_contains "$LAST_OUT" "--confirm-deletion kept.txt --confirm-deletion lost\\ two.txt" \
    'refusal did not show how to confirm a deliberate deletion'
  [ "$(cat "$PROJ/lost two.txt")" = 'landed lost two.txt' ] || fail 'refusal lost the landed file'
  assert_deletion_refused 'partly confirmed' --confirm-deletion kept.txt
  assert_contains "$LAST_OUT" 'would delete 2 path(s)' 'a partial confirmation was accepted'
  assert_deletion_refused 'extra confirmation' --confirm-deletion kept.txt \
    --confirm-deletion 'lost two.txt' --confirm-deletion approved.txt
  assert_contains "$LAST_OUT" 'does not remove from main' 'an extra confirmation was accepted'
  assert_contains "$LAST_OUT" '  approved.txt' 'the extra confirmation was not named'

  make_case carries-landed
  main_adds_files kept.txt 'lost two.txt'
  git -C "$WT" -c advice.skippedCherryPicks=false rebase -q main
  tip=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'carrying fixture done was not accepted'
  land_confirming >/dev/null 2>&1 || fail 'a branch that carries the landed files was refused'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$tip" ] || fail 'the carrying branch did not land'
  [ "$(cat "$PROJ/lost two.txt")" = 'landed lost two.txt' ] || fail 'the carrying landing lost a file'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'the carrying landing lost the change'
  pass 'a landing that drops files main has refuses by name, and lands once the branch carries them'
}

test_deliberate_deletion_lands_when_confirmed() {
  local tip out
  make_case deliberate
  main_adds_files doomed.txt
  git -C "$WT" reset -q --hard main
  git -C "$WT" rm -q doomed.txt
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" commit -q -m 'X deletes doomed.txt'
  tip=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'deliberate-deletion fixture done was not accepted'
  assert_deletion_refused 'unconfirmed deliberate deletion'
  assert_contains "$LAST_OUT" '--confirm-deletion doomed.txt' 'refusal did not offer the confirmation'
  out=$(land_confirming --confirm-deletion doomed.txt 2>&1) || fail "confirmed deletion refused: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$tip" ] || fail 'confirmed deletion did not land the branch'
  [ ! -e "$PROJ/doomed.txt" ] || fail 'confirmed deletion left the deleted file'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'confirmed deletion lost the change'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'confirmed deletion left a dirty checkout'
  assert_contains "$out" 'deleted 1 path(s) the operator confirmed' 'landing did not report the deletion'
  pass 'a branch that deliberately deletes a file lands once the operator confirms it by name'
}

test_content_equal_rebase_with_deletion_needs_confirmation() {
  make_case content-equal-delete
  main_adds_files doomed.txt
  git -C "$WT" reset -q --hard main
  git -C "$WT" rm -q doomed.txt
  git -C "$WT" commit -q -m 'X deletes doomed.txt'
  X=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'content-equal deletion fixture done was not accepted'
  advance_main
  git -C "$WT" -c advice.skippedCherryPicks=false rebase -q main
  assert_moved_main_refused 'unconfirmed rebased deletion'
  assert_contains "$LAST_OUT" '  doomed.txt' 'rebased deletion refusal did not name the path'
  LAST_OUT=$(land_confirming --confirm-deletion doomed.txt 2>&1) || fail "confirmed rebased deletion refused: $LAST_OUT"
  assert_contains "$LAST_OUT" 'except 1 confirmed deletion(s); none missing' 'rebased deletion proof did not count the confirmed deletion'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$(git -C "$WT" rev-parse HEAD)" ] || fail 'rebased deletion did not land'
  [ ! -e "$PROJ/doomed.txt" ] || fail 'rebased deletion kept the file'
  [ "$(cat "$PROJ/other.txt")" = 'other work' ] || fail "rebased deletion lost main's newer content"
  pass 'a content-equal rebase that deletes a file needs the same confirmation, then lands'
}

test_branch_actor_is_refused_by_the_tool() {
  local out rc=0
  make_case branch-actor
  record_done || fail 'branch-actor fixture done was not accepted'
  out=$(FM_SUPERVISION_ACTOR=branch land 2>&1) || rc=$?
  [ "$rc" -eq 6 ] || fail "the branch actor was not refused by the tool: $rc $out"
  assert_contains "$out" 'local-only landing (fm-merge-local) refused - the supervision branch never performs this action' \
    'the branch-actor refusal did not name the role partition'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'the branch-actor refusal moved main'
  [ ! -e "$PROJ/approved.txt" ] || fail 'the branch-actor refusal left approved files behind'
  FM_SUPERVISION_ACTOR=main land >/dev/null 2>&1 || fail 'the main actor could not land after the branch refusal'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'the main actor did not land the recorded head'
  pass 'the supervision branch actor is refused by the landing tool itself, and main then lands'
}

test_bad_confirmation_arguments_refuse() {
  local out rc args
  make_case bad-args
  record_done || fail 'bad-args fixture done was not accepted'
  for args in '--confirm-deletion' '--confirm-deletion=' '--unknown'; do
    rc=0
    # shellcheck disable=SC2086 # Each case is one deliberately unquoted word.
    out=$(land_confirming $args 2>&1) || rc=$?
    [ "$rc" -eq 2 ] || fail "'$args' did not refuse as a usage error: $rc $out"
  done
  rc=0
  out=$(land_confirming --confirm-deletion '' 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "an empty confirmation did not refuse as a usage error: $rc $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'a usage error moved main'
  pass 'malformed confirmation arguments refuse without landing'
}

# A follow-up commit on top of the reported X: it adds a file and edits the line
# X added, the shape of a second commit that finishes a two-commit change.
commit_follow_up() {
  printf 'approved X\nfollow-up\n' > "$WT/approved.txt"
  printf 'second half\n' > "$WT/second.txt"
  git -C "$WT" add approved.txt second.txt
  git -C "$WT" commit -q -m 'second half of the change'
  Y=$(git -C "$WT" rev-parse HEAD)
}

assert_head_kept() {  # <label>
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail "$1: the recorded head moved"
}

assert_landed_whole() {  # <label> <head>
  land >/dev/null 2>&1 || fail "$1: the newer reported head did not land"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$2" ] || fail "$1: landing did not use the newer reported head"
  [ "$(cat "$PROJ/second.txt")" = 'second half' ] || fail "$1: landing lost the second commit"
  [ "$(cat "$PROJ/approved.txt")" = "$(printf 'approved X\nfollow-up')" ] || fail "$1: landing lost the follow-up edit"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "$1: landing left a dirty checkout"
}

test_newer_report_of_continued_branch_replaces_head() {
  make_case continued
  record_done 1790000100 || fail 'first ready report was not accepted'
  commit_follow_up
  record_done 1790000200 || fail 'a newer ready report whose branch carries X was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'the record still names the first reported head'
  [ "$(fm_dod_local_done_at "$META")" = 1790000200 ] || fail 'the record did not bind the newer report'
  assert_landed_whole continued "$Y"

  make_case continued-rebased
  record_done 1790000100 || fail 'first ready report was not accepted'
  commit_follow_up
  move_main_and_rebase
  record_done 1790000200 || fail 'a newer report of the rebased two-commit branch was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'the record still names the pre-rebase head'
  assert_landed_whole continued-rebased "$Y"
  [ "$(cat "$PROJ/other.txt")" = 'other' ] || fail 'landing lost the newer main'
  pass 'a newer ready report whose branch passed through the recorded tree and went forward replaces the head and lands whole'
}

test_two_commit_change_is_never_half_landed() {
  make_case half
  record_done 1790000100 || fail 'first ready report was not accepted'
  commit_follow_up
  # No newer report: the record keeps X, and neither X nor Y lands.
  assert_refused
  move_main_and_rebase
  assert_refused
  assert_head_kept 'unreported second commit'
  [ ! -e "$PROJ/second.txt" ] || fail 'a refusal left the second commit behind'
  record_done 1790000200 || fail 'the newer report of the whole change was refused'
  assert_landed_whole half "$Y"
  pass 'a branch carrying a second, unreported commit refuses rather than landing half, and lands whole once reported'
}

test_rereading_a_bound_report_cannot_take_later_work() {
  make_case reread
  record_done 1790000100 || fail 'first ready report was not accepted'
  record_done 1790000200 || fail 'a newer report of the same head was refused'
  [ "$(fm_dod_local_done_at "$META")" = 1790000200 ] || fail 'the newer report of the same head was not bound'
  commit_follow_up
  record_done 1790000200 >/dev/null 2>&1 && fail 're-reading the bound report moved the head to unreported work'
  record_done 1790000100 >/dev/null 2>&1 && fail 'an older report moved the head'
  record_done - >/dev/null 2>&1 && fail 'an unstamped report moved the head'
  assert_head_kept reread
  assert_refused
  pass 'a report already bound, an older one, or an unstamped one never moves the head to later work'
}

test_newer_report_with_changed_tree_refuses() {
  local label
  for label in amended rewritten reverted conflict-resolved; do
    make_case "changed-$label"
    record_done 1790000100 || fail "$label: first ready report was not accepted"
    case "$label" in
      amended)
        printf 'approved X, revised\n' > "$WT/approved.txt"
        git -C "$WT" commit -q -a --amend -m 'X revised'
        ;;
      rewritten)
        # The idle-fleet shape: the same base, a replacement commit, not a continuation.
        git -C "$WT" reset -q --hard "$BASE"
        printf 'approved X\nmore\n' > "$WT/approved.txt"
        git -C "$WT" add approved.txt
        git -C "$WT" commit -q -m 'X rewritten'
        ;;
      reverted)
        commit_follow_up
        git -C "$WT" rm -q approved.txt
        git -C "$WT" commit -q -m 'drop the recorded file again'
        ;;
      conflict-resolved)
        printf 'main version\n' > "$PROJ/approved.txt"
        git -C "$PROJ" add approved.txt
        git -C "$PROJ" commit -q -m 'main edits the same file'
        BASE=$(git -C "$PROJ" rev-parse HEAD)
        git -C "$WT" reset -q --hard main
        printf 'approved X, revised\n' > "$WT/approved.txt"
        git -C "$WT" commit -q -am resolved
        ;;
    esac
    record_done 1790000200 >/dev/null 2>&1 && fail "$label: a newer report with a changed tree replaced the record"
    assert_head_kept "$label"
    if [ "$label" = conflict-resolved ]; then
      local out rc=0
      out=$(land 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "conflict-resolved: landing succeeded: $out"
      [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'conflict-resolved: refusal moved main'
    else
      assert_refused
    fi
  done
  pass 'an amended, rewritten, partly reverted, or conflict-resolved change keeps the recorded head even on a newer report'
}

test_newer_report_off_fast_forward_refuses() {
  local older
  make_case merge-commit
  record_done 1790000100 || fail 'first ready report was not accepted'
  commit_follow_up
  printf 'other\n' > "$PROJ/other.txt"
  git -C "$PROJ" add other.txt
  git -C "$PROJ" commit -q -m 'main moves'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" merge -q --no-edit main
  record_done 1790000200 >/dev/null 2>&1 && fail 'a newer report over merge history replaced the record'
  assert_head_kept merge-commit

  make_case older-base
  older=$BASE
  move_main_and_rebase
  record_done 1790000100 || fail 'first ready report was not accepted'
  X=$(git -C "$WT" rev-parse HEAD)
  # The newer head forks from the older main: not a fast-forward of the record's base.
  git -C "$WT" reset -q --hard "$older"
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add approved.txt
  git -C "$WT" commit -q -m 'X on the older main'
  commit_follow_up
  record_done 1790000200 >/dev/null 2>&1 && fail 'a newer report from an older fork point replaced the record'
  assert_head_kept older-base
  pass 'a newer report over merge history or from an older fork point keeps the recorded head'
}

test_missing_record_or_report_refuses() {
  make_case legacy
  # A record kept before stamps: it may adopt a stamp for its own head only.
  printf 'local_done_head=%s\n' "$X" >> "$META"
  commit_follow_up
  record_done 1790000200 >/dev/null 2>&1 && fail 'a stampless record moved to a newer head'
  assert_head_kept legacy
  git -C "$WT" reset -q --hard "$X"
  record_done 1790000200 || fail 'a stampless record refused its own head'
  [ "$(fm_dod_local_done_at "$META")" = 1790000200 ] || fail 'the stampless record did not adopt the stamp'

  make_case no-report
  commit_follow_up
  assert_refused

  make_case no-record
  rm -f "$META"
  record_done 1790000200 >/dev/null 2>&1 && fail 'a task with no record accepted a report'
  [ ! -e "$META" ] || fail 'a report created a task record'
  assert_refused
  pass 'a stampless record never moves, and a task with no report or no record refuses'
}

# The re-application shape: main and the change both append to a shared ledger,
# so once main moves the recorded change conflicts and the worker resolves it
# by hand. Main also holds doomed.txt for the deletion case.
write_ledger() {  # <dir> <row>...
  local dir=$1 row sep=''
  shift
  {
    printf '[\n'
    for row in "$@"; do
      printf '%b  {"row": "%s"}' "$sep" "$row"
      sep=',\n'
    done
    printf '\n]\n'
  } > "$dir/ledger.json"
}

make_ledger_case() {  # <name>
  make_case "$1"
  write_ledger "$PROJ" base
  printf 'kept\n' > "$PROJ/doomed.txt"
  git -C "$PROJ" add ledger.json doomed.txt
  git -C "$PROJ" commit -q -m 'main keeps a ledger'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" reset -q --hard main
  printf 'approved X\n' > "$WT/approved.txt"
  write_ledger "$WT" base X
  git -C "$WT" add approved.txt ledger.json
  git -C "$WT" commit -q -m X
  X=$(git -C "$WT" rev-parse HEAD)
}

main_ledger() {  # <row>...: main moves with its own ledger rows
  write_ledger "$PROJ" "$@"
  git -C "$PROJ" commit -q -am 'main records a row'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
}

# reapply <row>...: rebuild the change by hand on the current main, resolving
# the ledger to the given rows; REAPPLY_DELETES names a file the change removes.
reapply() {
  git -C "$WT" reset -q --hard main
  printf 'approved X\n' > "$WT/approved.txt"
  write_ledger "$WT" "$@"
  git -C "$WT" add approved.txt ledger.json
  [ -z "${REAPPLY_DELETES:-}" ] || git -C "$WT" rm -q -- "$REAPPLY_DELETES"
  git -C "$WT" commit -q -m 'X re-applied'
  Y=$(git -C "$WT" rev-parse HEAD)
}

# Proves a case is the conflicted shape the older checks cannot accept, so the
# acceptance or refusal below is the re-application rule's own verdict.
assert_conflicting_reapplication() {  # <label> <recorded>
  git -C "$PROJ" merge-tree --write-tree "$BASE" "$2" >/dev/null 2>&1 \
    && fail "$1: the recorded change does not conflict with main"
  fm_dod_local_done_head_rebased "$META" local-task "$2" "$Y" \
    && fail "$1: the rebase check already accepts this head"
  fm_dod_local_done_head_continues "$META" local-task "$2" "$Y" \
    && fail "$1: the continuation check already accepts this head"
  return 0
}

assert_ledger() {  # <label> <row>...
  local label=$1
  shift
  write_ledger "$CASE" "$@"
  cmp -s -- "$CASE/ledger.json" "$PROJ/ledger.json" || fail "$label: landed ledger differs: $(cat "$PROJ/ledger.json")"
}

test_newer_report_of_reapplied_change_replaces_head() {
  local first
  make_ledger_case reapplied
  record_done 1790000100 || fail 'first ready report was not accepted'
  main_ledger base main1
  reapply base main1 X
  assert_conflicting_reapplication reapplied "$X"
  record_done 1790000200 || fail 'a newer report of the change re-applied through a resolved conflict was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'the record still names the superseded head'
  [ "$(fm_dod_local_done_at "$META")" = 1790000200 ] || fail 'the record did not bind the newer report'
  # The worker then records its replay in the ledger, and main moves again:
  # the second re-application supersedes the first one in turn.
  write_ledger "$WT" base main1 X 'X replay'
  git -C "$WT" commit -q -am 'record the replay'
  first=$(git -C "$WT" rev-parse HEAD)
  record_done 1790000300 || fail 'a newer report with a ledger note on the re-application was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$first" ] || fail 'the ledger note did not replace the head'
  main_ledger base main1 main2
  reapply base main1 main2 X 'X replay'
  assert_conflicting_reapplication 'second reapplication' "$first"
  record_done 1790000400 || fail 'a second re-application was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'the second re-application did not replace the head'
  land >/dev/null || fail 'the re-applied head did not land'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$Y" ] || fail 'landing did not use the re-applied head'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not bring the change'
  assert_ledger reapplied base main1 main2 X 'X replay'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'landing left a dirty checkout'
  pass 'a newer report of the change re-applied through a resolved conflict replaces the head, twice, and lands exactly it'
}

test_newer_report_of_reapplication_refusals() {
  local label mid side
  for label in revised extra-path dropped-main-row dropped-change-row older-fork merge-commit; do
    make_ledger_case "reapplied-$label"
    record_done 1790000100 || fail "$label: first ready report was not accepted"
    main_ledger base main1
    case "$label" in
      revised)
        reapply base main1 X
        printf 'approved X, revised\n' > "$WT/approved.txt"
        git -C "$WT" commit -q -a --amend -m 'X revised'
        ;;
      extra-path)
        reapply base main1 X
        printf 'unapproved\n' > "$WT/extra.txt"
        git -C "$WT" add extra.txt
        git -C "$WT" commit -q -m extra
        ;;
      dropped-main-row) reapply base X 'different task content' ;;
      dropped-change-row) reapply base main1 ;;
      older-fork)
        mid=$BASE
        main_ledger base main1 main2
        git -C "$WT" reset -q --hard "$mid"
        # The content equals a re-application on the current main; only the
        # fork point differs, so landing it would not be a fast-forward.
        printf 'approved X\n' > "$WT/approved.txt"
        write_ledger "$WT" base main1 main2 X
        git -C "$WT" add approved.txt ledger.json
        git -C "$WT" commit -q -m 'X re-applied on an older main'
        ;;
      merge-commit)
        side=$(git -C "$WT" commit-tree "main^{tree}" -p main -m side)
        reapply base main1 X
        git -C "$WT" merge -q --no-ff --no-edit "$side"
        [ "$(git -C "$WT" rev-parse 'HEAD^{tree}')" = "$(git -C "$WT" rev-parse "$Y^{tree}")" ] \
          || fail 'merge-commit: the merge changed the re-applied content'
        ;;
    esac
    Y=$(git -C "$WT" rev-parse HEAD)
    record_done 1790000200 >/dev/null 2>&1 && fail "$label: a newer report replaced the record"
    assert_head_kept "$label"
    assert_refused
  done
  pass 'a re-application that revises a path, adds one, drops a row from either side, forks from an older main, or merges keeps the recorded head and refuses'
}

# Line-shaped blobs holding NUL bytes would pass the line rule, so only the
# text-file rule refuses a hand resolution of a conflict git cannot merge as text.
test_reapplied_binary_conflict_refuses() {
  make_case reapplied-binary
  printf 'A\0\n' > "$PROJ/blob.bin"
  git -C "$PROJ" add blob.bin
  git -C "$PROJ" commit -q -m 'main keeps a blob'
  git -C "$WT" reset -q --hard main
  printf 'A\0\nB\0\n' > "$WT/blob.bin"
  git -C "$WT" commit -q -am 'X edits the blob'
  X=$(git -C "$WT" rev-parse HEAD)
  record_done 1790000100 || fail 'first ready report was not accepted'
  printf 'A\0\nC\0\n' > "$PROJ/blob.bin"
  git -C "$PROJ" commit -q -am 'main edits the blob'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" reset -q --hard main
  printf 'A\0\nB\0\nC\0\n' > "$WT/blob.bin"
  git -C "$WT" commit -q -am 'blob resolved by hand'
  Y=$(git -C "$WT" rev-parse HEAD)
  assert_conflicting_reapplication binary "$X"
  record_done 1790000200 >/dev/null 2>&1 && fail 'binary: a hand-resolved binary conflict replaced the record'
  assert_head_kept binary
  assert_refused
  pass 'a re-application through a hand-resolved binary conflict keeps the recorded head and refuses'
}

test_reapplied_deletion_needs_confirmation() {
  make_ledger_case reapplied-delete
  git -C "$WT" rm -q doomed.txt
  git -C "$WT" commit -q --amend -m 'X deletes doomed.txt'
  X=$(git -C "$WT" rev-parse HEAD)
  record_done 1790000100 || fail 'first ready report was not accepted'
  main_ledger base main1
  REAPPLY_DELETES=doomed.txt reapply base main1 X
  record_done 1790000200 || fail 'a newer report of the re-applied deletion was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'the re-applied deletion did not replace the head'
  assert_deletion_refused 'unconfirmed re-applied deletion'
  assert_contains "$LAST_OUT" '--confirm-deletion doomed.txt' 'the refusal did not offer the confirmation'
  LAST_OUT=$(land_confirming --confirm-deletion doomed.txt 2>&1) || fail "confirmed re-applied deletion refused: $LAST_OUT"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$Y" ] || fail 'the confirmed deletion did not land the re-applied head'
  [ ! -e "$PROJ/doomed.txt" ] || fail 'the confirmed deletion kept the file'
  pass 'a re-application that deletes a path main has replaces the head, then lands only once the deletion is confirmed'
}

test_reapplication_without_a_movable_record_refuses() {
  local out rc
  make_ledger_case reapplied-stampless
  printf 'local_done_head=%s\n' "$X" >> "$META"
  main_ledger base main1
  reapply base main1 X
  record_done 1790000200 >/dev/null 2>&1 && fail 'a stampless record moved to a re-application'
  assert_head_kept stampless
  assert_refused

  make_ledger_case reapplied-no-head
  main_ledger base main1
  reapply base main1 X
  assert_refused

  make_ledger_case reapplied-already-on-main
  record_done 1790000100 || fail 'first ready report was not accepted'
  printf 'approved X\n' > "$PROJ/approved.txt"
  write_ledger "$PROJ" base main1 X
  git -C "$PROJ" add approved.txt ledger.json
  git -C "$PROJ" commit -q -m 'the same change lands another way'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" reset -q --hard main
  record_done 1790000200 >/dev/null 2>&1 && fail 'a report whose content is already on main replaced the record'
  assert_head_kept already-on-main
  rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "already-on-main: landing succeeded: $out"
  assert_no_record_violation
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'already-on-main: refusal moved main'
  # The change only removes a row main replaced, so main already holds it and a
  # branch at main passes every line check; only its equal tree refuses.
  make_ledger_case reapplied-absorbed
  write_ledger "$PROJ" base a b
  git -C "$PROJ" commit -q -am 'main adds rows a and b'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" reset -q --hard main
  write_ledger "$WT" base b
  git -C "$WT" commit -q -am 'X drops row a'
  X=$(git -C "$WT" rev-parse HEAD)
  record_done 1790000100 || fail 'absorbed: first ready report was not accepted'
  main_ledger base a2 b
  git -C "$WT" reset -q --hard main
  Y=$BASE
  assert_conflicting_reapplication absorbed "$X"
  record_done 1790000200 >/dev/null 2>&1 && fail 'absorbed: a branch at main replaced the record'
  assert_head_kept absorbed
  rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "absorbed: landing succeeded: $out"
  assert_no_record_violation
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'absorbed: refusal moved main'
  pass 'a stampless record, a task with no head, or a report whose content main already has never takes a re-application'
}

test_newer_report_of_already_landed_rebase() {
  local replay newer out rc=0
  make_case already-landed-rebase
  record_done || fail 'initial report refused'
  replay=$(git -C "$PROJ" -c user.email=t@t -c user.name=t commit-tree "$X^{tree}" -p main -m replay)
  git -C "$PROJ" merge -q --ff-only "$replay"
  printf 'other lane\n' > "$PROJ/other.txt"
  git -C "$PROJ" add other.txt
  git -C "$PROJ" commit -q -m later
  git -C "$WT" rebase --reapply-cherry-picks --empty=keep main >/dev/null 2>&1 || fail 'landed rebase failed'
  newer=$(git -C "$WT" rev-parse HEAD)
  [ "$newer" != "$X" ] || fail 'landed rebase did not rewrite head'
  record_done 1790000001 || fail 'fresh report could not refresh already-landed content'
  [ "$(fm_dod_local_done_head "$META")" = "$newer" ] || fail 'fresh report did not record rewritten head'
  out=$(land 2>&1) || rc=$?
  # No task changes remain to land; a no-op commit may fast-forward normally.
  if [ "$rc" -ne 0 ]; then
    assert_contains "$out" 'already on main' 'already-landed report reached the wrong refusal'
  fi
  [ "$(cat "$PROJ/other.txt")" = 'other lane' ] || fail 'readiness or landing lost another lane'
  pass 'newer report refreshes a rebased head whose changed paths already landed under other names'
}

# Runs last: every refused landing above left its task record byte-identical.
test_no_refused_landing_changed_its_record() {
  assert_no_record_violation
  pass 'every refused landing in this suite left its task record byte-identical'
}

# Record replays use real repositories and the public landing/containment gates.
make_record_case() {
  make_case "$1"
  HOFF=${2:-HANDOFF.md}
  TINDEX=${3:-orchestrator/tasks.json}
  local shape=${4:-wrapped} action=${5:-append}
  git -C "$WT" reset -q --hard "$BASE"
  mkdir -p "$PROJ/$(dirname "$TINDEX")"
  printf '# Handover\n\n## lane-one\nKept first lane line.\n' > "$PROJ/$HOFF"
  python3 - "$PROJ/$TINDEX" "$shape" "$action" <<'PYFIX'
import pathlib, sys
path, shape, action = sys.argv[1:]
if shape == 'wrapped':
    text = '{"version":1,"tasks":[{ "id" : "lane-one", "value" : "\\u0061" }] }'
else:
    one = '{ "task" : "lane-one", "value" : "\\u0061", "number": 1.00 }'
    own = '{"task":"local-task","id":"not-the-task-name","value":"old"}'
    entries = [one] if action == 'append' else [own, one]
    if shape == 'object':
        entries = ([('"record-own" : ' + own)] if action != 'append' else []) + ['"record-one" : ' + one]
        entries += ['"revision" : 1.00', '"reports":[{"id":"report-a"}]',
                    '"slices":["a","b"]', '"historical":{"status":"kept"}',
                    '"record-one-history":{"task":"lane-one","value":"history"}']
    text = ('{' if shape == 'object' else '[') + ','.join(entries) + ('}' if shape == 'object' else ']')
pathlib.Path(path).write_text(text + '\n')
PYFIX
  git -C "$PROJ" add .
  git -C "$PROJ" commit -qm records
  git -C "$WT" reset -q --hard main
  cp "$PROJ/$HOFF" "$CASE/base-note"
  printf 'approved X\n' > "$WT/approved.txt"
  printf '\n## local-task\nOnly this task entry.\n' >> "$WT/$HOFF"
  python3 - "$WT/$TINDEX" "$shape" "$action" <<'PYFIX'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
shape, action = sys.argv[2:]
text = p.read_text()
if shape == 'wrapped':
    text = text.replace('] }', ',{"id":"local-task","value":"own"}] }')
elif action == 'replace':
    text = text.replace('"value":"old"', '"value":"own"')
else:
    own = '{"task":"local-task","id":"not-the-task-name","value":"own"}'
    entry = '"record-own" : ' + own if shape == 'object' else own
    text = text.rstrip()[:-1] + ',' + entry + ('}' if shape == 'object' else ']') + '\n'
p.write_text(text)
PYFIX
  git -C "$WT" add .
  git -C "$WT" commit -qm task
  X=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'record fixture readiness refused'
  printf 'approved X\n' > "$PROJ/approved.txt"
  printf '\n## lane-two\nKeep second lane exactly.\n' >> "$PROJ/$HOFF"
  python3 - "$PROJ/$TINDEX" "$shape" <<'PYFIX'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
shape = sys.argv[2]
text = p.read_text()
if shape == 'wrapped':
    text = text.replace('] }', ',{ "id": "lane-two", "value": 2.00 }] }')
else:
    two = '{ "task": "lane-two", "value": 2.00 }'
    entry = '"record-two" : ' + two if shape == 'object' else two
    # Prepend the new lane so the own entry has a different position on the line.
    text = text[0] + entry + ',' + text[1:]
p.write_text(text)
PYFIX
  git -C "$PROJ" add .
  git -C "$PROJ" commit -qm other-lane
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  cp "$PROJ/$HOFF" "$CASE/line-note"
  cp "$PROJ/$TINDEX" "$CASE/line-index"
}


# Replay the finished files verbatim, rather than resolve the shared records.
# Readiness and landing must both reject the lost main-line records.
replay_identical_record_files() {
  printf 'unrelated landed content\n' > "$PROJ/unrelated.txt"
  git -C "$PROJ" add unrelated.txt
  git -C "$PROJ" commit -qm 'line moves again'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" reset -q --hard main
  git -C "$WT" restore --source="$X" --staged --worktree -- approved.txt "$HOFF" "$TINDEX"
  git -C "$WT" commit -qm 'replay identical finished files'
  Y=$(git -C "$WT" rev-parse HEAD)
  git -C "$PROJ" diff --quiet "$X" "$Y" -- approved.txt "$HOFF" "$TINDEX" \
    || fail 'fixture did not replay identical task files'
  [ "$(git -C "$PROJ" rev-parse "$X^{tree}")" != "$(git -C "$PROJ" rev-parse "$Y^{tree}")" ] \
    || fail 'fixture did not retain unrelated line changes'
}

test_identical_record_replay_losing_main_refuses() {
  local shape out rc
  for shape in object array wrapped; do
    make_record_case "identical-$shape" HANDOFF.md orchestrator/tasks.json "$shape"
    replay_identical_record_files
    fm_dod_local_done_head_rebased "$META" local-task "$X" "$Y" && fail 'fixture already passes rebase proof'
    fm_dod_local_done_head_continues "$META" local-task "$X" "$Y" && fail 'fixture already passes continuation proof'
    fm_dod_local_done_head_reapplied "$META" local-task "$X" "$Y" && fail 'fixture already passes re-application proof'
    cp "$META" "$CASE/before-report"
    out=$(record_done 1790000200) && fail "$shape: identical replay lost main records but read ready"
    assert_contains "$out" "HANDOFF.md drops main line '## lane-two'" 'readiness did not name the missing main line'
    assert_contains "$out" 'readiness cannot claim the local line is preserved' 'readiness did not explain the refused claim'
    cmp "$CASE/before-report" "$META" || fail "$shape: refused replay changed readiness"
    rc=0
    out=$(land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$shape: landing lost shared records"
    assert_contains "$out" 'conflicts with the current main' 'landing did not retain the earlier readiness head'
    cmp "$CASE/line-note" "$PROJ/$HOFF" || fail 'landing changed shared handover'
    cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail 'landing changed shared index'
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'refused landing moved line'
    [ "$(cat "$WT/unrelated.txt")" = 'unrelated landed content' ] || fail 'replay lost unrelated path'
  done
  pass 'identical file replays losing main lines refuse readiness and landing for all index shapes'
}

test_identical_replay_preserving_main_is_ready() {
  make_case identical-preserved
  record_done || fail 'first identical replay report refused'
  printf 'other lane\n' > "$PROJ/other.txt"
  git -C "$PROJ" add other.txt
  git -C "$PROJ" commit -qm 'main adds unrelated content'
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" reset -q --hard main
  git -C "$WT" restore --source="$X" --staged --worktree -- approved.txt
  git -C "$WT" commit -qm 'replay identical finished file preserving main'
  Y=$(git -C "$WT" rev-parse HEAD)
  git -C "$PROJ" diff --quiet "$X" "$Y" -- approved.txt || fail 'finished file differs'
  record_done 1790000200 || fail 'identical replay preserving main was refused'
  [ "$(fm_dod_local_done_head "$META")" = "$Y" ] || fail 'preserved replay head not recorded'
  land >/dev/null || fail 'preserved identical replay did not land'
  [ "$(cat "$PROJ/other.txt")" = 'other lane' ] || fail 'identical replay lost main content'
  pass 'a genuinely identical replay preserving main still refreshes readiness and lands'
}

test_identical_record_replay_requires_newer_report() {
  local stamp out
  make_record_case identical-stale
  replay_identical_record_files
  cp "$META" "$CASE/before-report"
  for stamp in 1790000000 1789999999 -; do
    out=$(record_done "$stamp") && fail "report $stamp accepted identical replay"
    assert_contains "$out" 'not newer than' 'stale refusal omitted stamp reason'
    cmp "$CASE/before-report" "$META" || fail 'stale report changed readiness'
  done
  pass 'equal, older and unstamped reports cannot accept an identical replay'
}

test_different_record_replay_keeps_head() {
  local path out
  for path in approved.txt HANDOFF.md orchestrator/tasks.json extra.txt mode binary deletion; do
    make_record_case "different-${path//\//-}" HANDOFF.md orchestrator/tasks.json object
    replay_identical_record_files
    case "$path" in
      mode) chmod +x "$WT/approved.txt" ;;
      binary) printf '\000changed bytes' >> "$WT/approved.txt" ;;
      deletion) git -C "$WT" rm -q approved.txt ;;
      orchestrator/tasks.json) perl -pi -e 's/"value":"own"/"value":"different"/' "$WT/$path" ;;
      *) printf '\nchanged content\n' >> "$WT/$path" ;;
    esac
    git -C "$WT" add -A
    git -C "$WT" commit -qm 'genuinely different replay'
    cp "$META" "$CASE/before-report"
    out=$(record_done 1790000200) && fail "$path: different replay accepted"
    assert_contains "$out" 'carries it forward by none of the accepted ways' 'refusal lost existing diagnostic'
    cmp "$CASE/before-report" "$META" || fail "$path: refused report changed readiness"
  done
  pass 'changed product files, handover, task index, extra paths, modes, binary bytes and deletions still refuse and preserve readiness'
}

test_identical_record_replay_missing_heads_refuse() {
  local missing=0123456789abcdef0123456789abcdef01234567 out captured
  make_record_case identical-missing
  replay_identical_record_files
  git -C "$PROJ" cat-file -e "$missing^{commit}" 2>/dev/null && fail 'fixture missing head exists'
  cp "$META" "$CASE/before-report"
  captured=$(cat "$META")
  out=$(fm_dod_pin_local_done_head "$HOME_DIR/state" local-task "$META" "$missing" "$captured" 1790000200) \
    && fail 'missing named head accepted'
  cmp "$CASE/before-report" "$META" || fail 'missing named head changed readiness'
  perl -pi -e "s/^local_done_head=.*/local_done_head=$missing/" "$META"
  cp "$META" "$CASE/before-report"
  out=$(record_done 1790000200) && fail 'missing recorded head accepted'
  cmp "$CASE/before-report" "$META" || fail 'missing recorded head changed readiness'
  pass 'missing named or recorded commits cannot refresh readiness'
}

test_record_index_shapes_preserve_other_lanes() {
  local shape action out
  for shape in object array; do
    for action in append replace; do
      make_record_case "shape-$shape-$action" HANDOFF.md orchestrator/tasks.json "$shape" "$action"
      out=$(land 2>&1) || fail "$shape $action replay refused: $out"
      python3 - "$CASE/line-index" "$WT/$TINDEX" "$PROJ/$TINDEX" "$shape" <<'PYFIX' || fail "$shape $action changed another entry"
import json, pathlib, sys
old, worker, new = [pathlib.Path(p).read_bytes() for p in sys.argv[1:4]]
shape = sys.argv[4]
own = b'{"task":"local-task","id":"not-the-task-name","value":"own"}'
assert own in worker and own in new
# Exact expected bytes: only the task's own span is replaced or appended.
entry = b'"record-own" : ' + own if shape == 'object' else own
previous = entry.replace(b'"value":"own"', b'"value":"old"')
if previous in old:
    expected = old.replace(previous, entry)
else:
    pos = old.rfind(b'}' if shape == 'object' else b']')
    expected = old[:pos] + b',\n' + entry + b'\n' + old[pos:]
assert new == expected, (new, expected)
values = json.loads(new)
values = [v for v in values.values() if isinstance(v, dict) and 'task' in v] if shape == 'object' else values
assert {v['task'] for v in values} == {'lane-one', 'lane-two', 'local-task'}
assert next(v for v in values if v['task'] == 'local-task')['value'] == 'own'
PYFIX
      ID=local-task FM_HOME="$HOME_DIR" fm_dod_local_content_in_line "$WT" "$PROJ" "$X" "$(git -C "$PROJ" rev-parse HEAD)" \
        || fail "$shape $action containment proof refused"
    done
  done
  pass 'keyed objects and plain arrays append or replace by task name, preserving every other byte and proving containment'
}

test_record_index_shapes_refuse_bad_entries() {
  local shape mode out rc expected
  for shape in object array; do
    for mode in drop rewrite reformat missing-name empty-name non-string-name duplicate duplicate-key syntax invalid-root invalid metadata-drop metadata-rewrite collision conflict; do
      case "$shape:$mode" in array:metadata-*|array:collision) continue ;; esac
      make_record_case "shape-bad-$shape-$mode" HANDOFF.md orchestrator/tasks.json "$shape"
      python3 - "$WT/$TINDEX" "$shape" "$mode" <<'PYFIX'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
shape, mode = sys.argv[2:]
text = p.read_text()
one = '{ "task" : "lane-one", "value" : "\\u0061", "number": 1.00 }'
own = '{"task":"local-task","id":"not-the-task-name","value":"own"}'
if mode == 'invalid-root':
    text = '7'
elif mode == 'syntax':
    text = text[:-3]
elif mode == 'duplicate-key':
    text = text.replace('"task":"local-task"', '"task":"local-task","task":"local-task"')
elif mode == 'drop':
    entry = '"record-one" : ' + one if shape == 'object' else one
    assert entry + ',' in text
    text = text.replace(entry + ',', '')
elif mode == 'rewrite':
    text = text.replace('"number": 1.00', '"number": 9.00')
elif mode == 'reformat':
    text = text.replace('1.00', '1.0')
elif mode == 'missing-name':
    text = text.replace('"task":"local-task",', '')
elif mode == 'empty-name':
    text = text.replace('"task":"local-task"', '"task":""')
elif mode == 'non-string-name':
    text = text.replace('"task":"local-task"', '"task":7')
elif mode == 'duplicate':
    if shape == 'object':
        text = text.rstrip()[:-1] + ',"duplicate-own":' + own + '}\n'
    else:
        text = text.replace('"task":"local-task"', '"task":"lane-one"')
elif mode == 'invalid':
    text = text.replace(own, '7')
elif mode == 'metadata-drop':
    text = text.replace(',"reports":[{"id":"report-a"}]', '')
elif mode == 'metadata-rewrite':
    text = text.replace('"reports":[{"id":"report-a"}]', '"reports":[{"id":"other-report"}]')
elif mode == 'collision':
    text = text.replace('"record-own"', '"record-one"')
elif mode == 'conflict':
    text = text.replace('"value":"own"', '"value":"conflicting own"')
p.write_text(text)
PYFIX
      if [ "$mode" = conflict ]; then
        # The line independently acquired a different version of this task.
        cp "$WT/$TINDEX" "$PROJ/$TINDEX"
        git -C "$PROJ" add .
        git -C "$PROJ" commit -qm conflict
        BASE=$(git -C "$PROJ" rev-parse HEAD)
        cp "$PROJ/$TINDEX" "$CASE/line-index"
        git -C "$WT" checkout "$X" -- "$TINDEX"
      else
        git -C "$WT" add .
        git -C "$WT" commit -qm bad-index
        X=$(git -C "$WT" rev-parse HEAD)
        perl -pi -e "s/^local_done_head=.*/local_done_head=$X/" "$META"
      fi
      rc=0
      out=$(land 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "$shape $mode landed"
      case "$mode" in
        drop|rewrite|reformat) expected='lane-one' ;;
        missing-name) expected='branch has no entry for task local-task' ;;
        empty-name|non-string-name) expected="$TINDEX: task entry" ;;
        duplicate)
          if [ "$shape" = object ]; then expected="duplicate task id(s) in task index: 'local-task'"; else expected="duplicate task id(s) in task index: 'lane-one'"; fi
          ;;
        duplicate-key|collision) expected='duplicate JSON key' ;;
        metadata-drop|metadata-rewrite) expected='reports' ;;
        syntax) expected='malformed task index' ;;
        invalid-root) expected='task index must be a JSON object or array' ;;
        invalid)
          if [ "$shape" = object ]; then expected='branch has no entry for task local-task'; else expected='must be an object'; fi
          ;;
        conflict) expected='conflicting entry for task local-task' ;;
      esac
      assert_contains "$out" "$expected" "$shape $mode refusal omitted reason"
      case "$mode" in
        empty-name|non-string-name)
          assert_contains "$out" 'has no non-empty string task field' "$shape $mode refusal did not name the missing task field"
          assert_contains "$out" '"value": "own"' "$shape $mode refusal did not show the offending entry"
          if [ "$shape" = object ]; then expected="task entry (entry 'record-own')"; else expected='task entry (entry 2)'; fi
          assert_contains "$out" "$expected" "$shape $mode refusal did not name the offending entry's place in the file"
          ;;
      esac
      [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "$shape $mode moved line"
      cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail "$shape $mode changed line index"
      cmp "$CASE/line-note" "$PROJ/$HOFF" || fail "$shape $mode changed line handover"
      [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "$shape $mode dirtied line"
    done
  done
  pass 'both task-index shapes refuse foreign loss, rewriting, malformed entries, duplicate task names and conflicting own entries with reasons'
}

test_fast_forward_index_shapes_preserve_other_lanes() {
  local shape mode out rc
  for shape in object array; do
    for mode in own drop malformed; do
      make_record_case "shape-ff-$shape-$mode" HANDOFF.md orchestrator/tasks.json "$shape"
      git -C "$WT" reset -q --hard main
      python3 - "$WT/$TINDEX" "$mode" <<'PYFIX'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text()
mode = sys.argv[2]
if mode == 'own':
    # Add an approved own entry without touching any existing bytes.
    own = '{"task":"local-task","value":"own"}'
    entry = '"record-own" : ' + own if text.startswith('{') else own
    pos = len(text.rstrip()) - 1
    text = text[:pos] + ',' + entry + text[pos:]
elif mode == 'drop':
    text = text.replace('"task" : "lane-one"', '"task" : "local-task"')
else:
    text = text[:-3]
p.write_text(text)
PYFIX
      git -C "$WT" add .
      git -C "$WT" commit -qm fast-forward-index
      X=$(git -C "$WT" rev-parse HEAD)
      perl -pi -e "s/^local_done_head=.*/local_done_head=$X/" "$META"
      rc=0
      out=$(land 2>&1) || rc=$?
      if [ "$mode" = own ]; then
        [ "$rc" -eq 0 ] || fail "$shape own fast-forward refused: $out"
        cmp "$WT/$TINDEX" "$PROJ/$TINDEX" || fail "$shape fast-forward changed approved bytes"
      else
        [ "$rc" -ne 0 ] || fail "$shape $mode fast-forward landed"
        if [ "$mode" = drop ]; then
          assert_contains "$out" 'lane-one' "$shape fast-forward omitted lost identity"
        else
          assert_contains "$out" 'malformed task index' "$shape fast-forward omitted malformed reason"
        fi
        cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail "$shape fast-forward changed index on refusal"
        [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "$shape fast-forward refusal moved line"
      fi
    done
  done
  pass 'both index shapes allow approved own-entry fast-forwards and refuse foreign loss or malformed records'
}

# The refusal must print one exact command that repeats the same check without
# moving any ref, index or checkout; run it and compare the repeated refusal.
assert_reproduction_command() {  # <label> <output>
  local cmd before after rerun rc=0
  cmd=$(printf '%s\n' "$2" | sed -n 's/^Re-run this check (changes no ref, index or checkout): //p')
  [ -n "$cmd" ] || fail "$1: refusal printed no reproduction command: $2"
  assert_contains "$cmd" local-task "$1: reproduction command omits the task id"
  assert_contains "$cmd" "$PROJ" "$1: reproduction command omits the project path"
  before=$(git -C "$PROJ" for-each-ref; git -C "$PROJ" rev-parse HEAD; git -C "$PROJ" status --porcelain)
  rerun=$(eval "$cmd" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "$1: reproduction command did not repeat the refusal"
  assert_contains "$rerun" 'REFUSED: record replay' "$1: reproduction command gave a different verdict"
  after=$(git -C "$PROJ" for-each-ref; git -C "$PROJ" rev-parse HEAD; git -C "$PROJ" status --porcelain)
  [ "$before" = "$after" ] || fail "$1: reproduction command changed refs or checkout"
}

test_stale_record_replay_lands_and_contains() {
  local out
  make_record_case replay-records
  out=$(land 2>&1) || fail "record replay refused: $out"
  cat "$CASE/line-note" > "$CASE/expected-note"
  printf '\n## local-task\nOnly this task entry.\n' >> "$CASE/expected-note"
  cmp "$CASE/expected-note" "$PROJ/$HOFF" || fail 'handover was not an exact append to the line'
  python3 - "$CASE/line-index" "$PROJ/$TINDEX" <<'PYFIX' || fail 'replay rewrote or lost task objects'
import json, pathlib, sys
old, new = [pathlib.Path(p).read_text() for p in sys.argv[1:]]
assert '{ "id" : "lane-one", "value" : "\\u0061" }' in new
assert '{ "id": "lane-two", "value": 2.00 }' in new
obj = json.loads(new)
assert [t['id'] for t in obj['tasks']] == ['lane-one', 'lane-two', 'local-task']
assert obj['version'] == 1
PYFIX
  [ "$(git -C "$WT" rev-parse HEAD)" = "$X" ] || fail 'replay moved worker branch'
  [ -z "$(git -C "$WT" status --porcelain)" ] || fail 'replay changed worker checkout'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'replay left dirty line'
  [ "$(git -C "$PROJ" rev-parse HEAD^)" = "$BASE" ] || fail 'replay is not linear above current line'
  ID=local-task FM_HOME="$HOME_DIR" fm_dod_local_content_in_line "$WT" "$PROJ" "$X" "$(git -C "$PROJ" rev-parse HEAD)" \
    || fail 'cleanup cannot prove replayed original head is contained'
  git clone -q --no-local --single-branch --branch fm/local-task "$PROJ" "$CASE/pool"
  git -C "$CASE/pool" cat-file -e "$(git -C "$PROJ" rev-parse HEAD)^{commit}" 2>/dev/null \
    && fail 'pool unexpectedly has the landed commit'
  ID=local-task FM_HOME="$HOME_DIR" fm_dod_local_content_in_line "$CASE/pool" "$PROJ" "$X" "$(git -C "$PROJ" rev-parse HEAD)" \
    || fail 'independent pool cannot prove replay containment through owning objects'
  land > "$CASE/repeat.out" 2>&1 && fail 'same records landed twice'
  assert_contains "$out" 'replay preserved every line' 'replay did not report preservation proof'
  pass 'stale proven records replay line bytes, preserve other objects, leave worker intact, and pass cleanup proof'
}

test_record_replay_refuses_lost_lines_and_objects() {
  local kind out rc
  for kind in note note-extra index content; do
    make_record_case "replay-loss-$kind"
    case "$kind" in
      note) printf '# Handover\n\n## local-task\nOnly this task entry.\n' > "$WT/$HOFF" ;;
      note-extra) printf '\nAlso lane-two.\n' >> "$WT/$HOFF" ;;
      index) printf '{"tasks":[{"id":"local-task"}]}\n' > "$WT/$TINDEX" ;;
      content) printf 'would remove real content\n' > "$WT/approved.txt" ;;
    esac
    git -C "$WT" add .
    git -C "$WT" commit -qm bad
    X=$(git -C "$WT" rev-parse HEAD)
    # This fixture deliberately approves the bad snapshot to exercise landing.
    perl -pi -e "s/^local_done_head=.*/local_done_head=$X/" "$META"
    rc=0
    out=$(land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$kind deletion replay landed"
    case "$kind" in
      note) assert_contains "$out" 'Kept first lane line.' 'refusal omitted lost handover line' ;;
      note-extra) assert_contains "$out" 'lane-two' 'refusal omitted foreign task identity' ;;
      index) assert_contains "$out" 'lane-one' 'refusal omitted lost task identity' ;;
      content) assert_contains "$out" 'approved X' 'refusal omitted lost non-record line' ;;
    esac
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'bad replay moved line'
    cmp "$CASE/line-note" "$PROJ/$HOFF" || fail 'bad replay changed handover'
    cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail 'bad replay changed task index'
  done
  pass 'replay refuses lost handover lines, other task objects and real content, naming the loss'
}

test_record_replay_configuration_and_bad_records() {
  local mode out rc
  make_record_case replay-config NOTES.md tasks.json
  printf '[{"path":"NOTES.md","kind":"handover"},{"path":"tasks.json","kind":"task-index"}]\n' \
    > "$HOME_DIR/config/local-landing-records.json"
  land >/dev/null || fail 'configured record paths did not replay'
  for mode in malformed duplicate conflict config; do
    make_record_case "replay-invalid-$mode"
    case "$mode" in
      malformed) printf '{bad\n' > "$PROJ/$TINDEX" ;;
      duplicate) printf '{"tasks":[{"id":"lane-one"},{"id":"lane-one"}]}\n' > "$PROJ/$TINDEX" ;;
      conflict) printf '\n## local-task\nConflicting entry.\n' >> "$PROJ/$HOFF" ;;
      config) printf '[{"path":"../HANDOFF.md","kind":"handover"}]' > "$HOME_DIR/config/local-landing-records.json" ;;
    esac
    git -C "$PROJ" add .
    git -C "$PROJ" commit -qm invalid --allow-empty
    BASE=$(git -C "$PROJ" rev-parse HEAD)
    rc=0
    out=$(land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "invalid $mode records landed: $out"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'invalid records moved line'
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'invalid records dirtied checkout'
  done
  pass 'configured paths replay; malformed JSON, duplicate ids, own-entry conflicts and invalid configuration refuse'
}

test_fast_forward_record_loss_refuses() {
  local out rc=0
  make_record_case replay-ff-loss
  git -C "$WT" reset -q --hard main
  cat "$CASE/base-note" > "$WT/$HOFF"
  printf '\n## local-task\nOnly this task entry.\n' >> "$WT/$HOFF"
  git -C "$WT" add .
  git -C "$WT" commit -qm stale-snapshot
  X=$(git -C "$WT" rev-parse HEAD)
  perl -pi -e "s/^local_done_head=.*/local_done_head=$X/" "$META"
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'fast-forward lost another lane handover'
  assert_contains "$out" 'Keep second lane exactly.' 'fast-forward refusal omitted lost line'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'fast-forward refusal moved line'
  pass 'even an approved fast-forward snapshot cannot drop another lane handover line'
}

test_record_replay_preserves_new_line_only_index() {
  local out
  make_record_case replay-line-only-index
  printf '[{"path":"later.json","kind":"task-index"},{"path":"HANDOFF.md","kind":"handover"},{"path":"orchestrator/tasks.json","kind":"task-index"}]\n' > "$HOME_DIR/config/local-landing-records.json"
  cp "$CASE/line-index" "$PROJ/later.json"
  git -C "$PROJ" add later.json
  git -C "$PROJ" commit -qm later-index
  BASE=$(git -C "$PROJ" rev-parse HEAD)
  out=$(land 2>&1) || fail "line-only record refused: $out"
  cmp "$CASE/line-index" "$PROJ/later.json" || fail 'line-only index changed'
  pass 'a configured index absent in the task base and head preserves the line file byte-for-byte'
}

test_string_only_manifest_index_lands() {
  local manifest='{"index_schema":"pokemodz-task-directory-v1","project":"p","read_first":"a","records":"r/","record_glob":"r/*.json","job_logs":"j/","instructions":"i","legacy_proof":"l","write_contract":"w"}'
  local out two='{"index_schema":"s","tasks":[{"id":"a"}],"labels":[]}'
  make_case manifest-index
  git -C "$WT" reset -q --hard "$BASE"
  mkdir -p "$PROJ/orchestrator"
  printf '%s\n' "$manifest" > "$PROJ/orchestrator/tasks.json"
  git -C "$PROJ" add .
  git -C "$PROJ" commit -qm manifest
  git -C "$WT" reset -q --hard main
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add .
  git -C "$WT" commit -qm task
  X=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'manifest fixture not approved'
  out=$(land 2>&1) || fail "unchanged string-only manifest index refused: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'manifest landing did not fast-forward'
  # Two list-valued fields stay ambiguous and refuse.
  make_case manifest-two-arrays
  git -C "$WT" reset -q --hard "$BASE"
  mkdir -p "$PROJ/orchestrator"
  printf '%s\n' "$two" > "$PROJ/orchestrator/tasks.json"
  git -C "$PROJ" add .
  git -C "$PROJ" commit -qm two
  git -C "$WT" reset -q --hard main
  printf 'approved X\n' > "$WT/approved.txt"
  git -C "$WT" add .
  git -C "$WT" commit -qm task
  X=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'two-array fixture not approved'
  out=$(land 2>&1) && fail "two-array index landed: $out"
  assert_contains "$out" 'must have exactly one task array' 'two arrays must still refuse'
  pass 'a manifest index of only string values lands unchanged; two task arrays still refuse'
}

test_new_shared_files_fast_forward() {
  make_case new-records
  mkdir -p "$WT/orchestrator"
  printf '# Initial handover\n' > "$WT/HANDOFF.md"
  printf '{"tasks":[{"id":"initial-task"}]}' > "$WT/orchestrator/tasks.json"
  git -C "$WT" add .
  git -C "$WT" commit -qm initial-records
  X=$(git -C "$WT" rev-parse HEAD)
  record_done || fail 'new record fixture not approved'
  land >/dev/null || fail 'new approved shared files could not fast-forward'
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'new record landing changed approved head'
  pass 'absent shared files have nothing to preserve in an ordinary approved fast-forward'
}

test_record_replay_branch_race_refuses() {
  local real_git out rc=0
  make_record_case replay-branch-race
  real_git=$(command -v git)
  Y=$(printf 'racing branch\n' | git -C "$PROJ" commit-tree "$X^{tree}" -p "$X")
  mkdir -p "$CASE/fakebin"
  cat > "$CASE/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *' update-ref '*' --stdin')
    "$REAL_GIT" -C "$RACE_PROJ" update-ref refs/heads/fm/local-task "$RACE_Y" || exit $?
    printf 'moved\n' > "$RACE_MARKER"
    ;;
esac
exec "$REAL_GIT" "$@"
SH
  chmod +x "$CASE/fakebin/git"
  out=$(PATH="$CASE/fakebin:$PATH" REAL_GIT="$real_git" RACE_PROJ="$PROJ" RACE_Y="$Y" RACE_MARKER="$CASE/moved" land 2>&1) || rc=$?
  [ -f "$CASE/moved" ] || fail 'replay race did not reach ref transaction'
  [ "$rc" -ne 0 ] || fail "racing replay landed: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail 'racing replay moved main'
  [ "$(git -C "$PROJ" rev-parse refs/heads/fm/local-task)" = "$Y" ] || fail 'racing replay overwrote newer worker head'
  cmp "$CASE/line-note" "$PROJ/$HOFF" || fail 'racing replay lost handover'
  cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail 'racing replay lost index'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'racing replay left dirty checkout'
  pass 'a worker ref race rolls back only the staged record replay and retains the newer branch'
}

add_own_record_file() {
  mkdir -p "$WT/docs/records"
  printf '# Verification\n\nDocumentation-only task record.\n' > "$WT/docs/records/local-task.md"
  printf '\nRecord: docs/records/local-task.md\n' >> "$WT/$HOFF"
  # Match the actual entry value in keyed, plain-array and legacy indexes.
  perl -pi -e 's/"value":"own"/"value":"own","record":"docs\/records\/local-task.md"/' "$WT/$TINDEX"
}

commit_record_fixture() {
  git -C "$WT" add .
  git -C "$WT" commit -qm record-file
  X=$(git -C "$WT" rev-parse HEAD)
  perl -pi -e "s/^local_done_head=.*/local_done_head=$X/" "$META"
}

test_new_record_files_do_not_relax_refusals() {
  local mode out rc expected path
  for mode in shared-note shared-index foreign unreferenced handover-reference outside-docs empty executable binary invalid-utf8 source changed-file collision; do
    make_record_case "own-record-bad-$mode" HANDOFF.md orchestrator/tasks.json object
    add_own_record_file
    path=docs/records/local-task.md
    case "$mode" in
      shared-note)
        perl -pi -e 's/Kept first lane line\./Rewritten shared line./' "$WT/$HOFF"
        expected='Kept first lane line.'; path=$HOFF ;;
      shared-index)
        perl -pi -e 's/1.00/9.00/' "$WT/$TINDEX"
        expected='lane-one'; path=$TINDEX ;;
      foreign) printf '\nAlso lane-two.\n' >> "$WT/$path"; expected='lane-two' ;;
      unreferenced)
        perl -pi -e 's/,"record":"docs\/records\/local-task.md"//' "$WT/$TINDEX"
        expected='Documentation-only task record.' ;;
      handover-reference)
        perl -pi -e 's/^Record: docs\/records\/local-task.md/Record: docs\/records\/local-task.md.backup/' "$WT/$HOFF"
        expected='Documentation-only task record.' ;;
      outside-docs)
        mv "$WT/$path" "$WT/record.md"
        perl -pi -e 's/docs\/records\/local-task.md/record.md/g' "$WT/$HOFF" "$WT/$TINDEX"
        path=record.md; expected='Documentation-only task record.' ;;
      empty) : > "$WT/$path"; expected='empty record' ;;
      executable) chmod +x "$WT/$path"; expected='regular non-executable file' ;;
      binary) printf '\000binary record\n' >> "$WT/$path"; expected='binary record' ;;
      invalid-utf8) printf '\377invalid encoding\n' >> "$WT/$path"; expected='invalid encoding' ;;
      source)
        path=docs/records/local-task.py
        printf 'print("runtime behaviour")\n' > "$WT/$path"
        expected='runtime behaviour' ;;
      changed-file)
        path=approved.txt
        printf 'changed shared content\n' > "$WT/$path"
        expected='approved X' ;;
      collision)
        mkdir -p "$PROJ/docs/records"
        printf '# local-task\nLine gained this different record.\n' > "$PROJ/$path"
        git -C "$PROJ" add .
        git -C "$PROJ" commit -qm line-record
        BASE=$(git -C "$PROJ" rev-parse HEAD)
        expected='Line gained this different record.' ;;
    esac
    commit_record_fixture
    rc=0
    out=$(land 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$mode: unsafe record replay landed"
    assert_contains "$out" "$path" "$mode: refusal omitted examined file"
    assert_contains "$out" "$expected" "$mode: refusal omitted examined content"
    assert_reproduction_command "$mode" "$out"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "$mode: refusal moved line"
    cmp "$CASE/line-note" "$PROJ/$HOFF" || fail "$mode: refusal changed handover"
    cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail "$mode: refusal changed index"
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "$mode: refusal dirtied line"
  done
  pass 'new task records do not authorize shared edits, foreign content, unowned records, source files or line record loss'
}

test_record_replay_carries_own_new_files() {
  local shape out
  for shape in object array wrapped; do
    make_record_case "own-record-$shape" HANDOFF.md orchestrator/tasks.json "$shape"
    add_own_record_file
    commit_record_fixture
    out=$(land 2>&1) || fail "$shape: own new record refused: $out"
    cmp "$WT/docs/records/local-task.md" "$PROJ/docs/records/local-task.md" || fail "$shape: new record changed bytes"
    assert_contains "$(cat "$PROJ/$HOFF")" 'Keep second lane exactly.' 'new record replay lost line note'
    assert_contains "$(cat "$PROJ/$TINDEX")" 'lane-two' 'new record replay lost line index entry'
    [ "$(git -C "$PROJ" rev-parse HEAD^)" = "$BASE" ] || fail 'new record replay was not linear'
    [ "$(git -C "$WT" rev-parse HEAD)" = "$X" ] || fail 'new record replay moved worker'
    ID=local-task FM_HOME="$HOME_DIR" fm_dod_local_content_in_line "$WT" "$PROJ" "$X" "$(git -C "$PROJ" rev-parse HEAD)" \
      || fail "$shape: cleanup did not recognize own new record"
    land > "$CASE/repeat.out" 2>&1 && fail "$shape: own new record landed twice"
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail 'new record replay dirtied line'
  done
  pass 'new Markdown records referenced by own handover and real task-index shapes replay and pass cleanup containment'
}

test_project_record_directory() {
  local shape out path=orchestrator/records/local-task-findings.md
  for shape in object array wrapped; do
    make_record_case "project-record-$shape" HANDOFF.md orchestrator/tasks.json "$shape"
    add_own_record_file
    mkdir -p "$WT/orchestrator/records"
    mv "$WT/docs/records/local-task.md" "$WT/$path"
    perl -pi -e 's,docs/records/local-task.md,orchestrator/records/local-task-findings.md,g' "$WT/$HOFF" "$WT/$TINDEX"
    commit_record_fixture
    out=$(land 2>&1) && fail 'undeclared project record landed'
    assert_contains "$out" "$path" 'undeclared refusal omitted findings path'
    assert_contains "$out" 'changes bytes outside this task entry' 'did not reproduce current findings refusal'
    assert_contains "$out" 'Documentation-only task record.' 'refusal omitted examined lines'
    printf '[{"path":"HANDOFF.md","kind":"handover"},{"path":"orchestrator/tasks.json","kind":"task-index"},{"path":"orchestrator/records","kind":"record-directory"}]\n' > "$HOME_DIR/config/local-landing-records.json"
    out=$(land 2>&1) || fail "$shape: project findings refused: $out"
    cmp "$WT/$path" "$PROJ/$path" || fail 'project findings changed bytes'
    cmp "$CASE/line-note" <(head -c "$(wc -c < "$CASE/line-note")" "$PROJ/$HOFF") || fail 'project findings lost line handover'
    assert_contains "$(cat "$PROJ/$TINDEX")" 'lane-two' 'project findings lost another task'
    ID=local-task FM_HOME="$HOME_DIR" fm_dod_local_content_in_line "$WT" "$PROJ" "$X" "$(git -C "$PROJ" rev-parse HEAD)" \
      || fail "$shape: cleanup did not recognize project findings"
  done
  pass 'declared project findings replay with all real index shapes and cleanup containment'
}

test_project_record_directory_refusals() {
  local mode path out expected
  for mode in source test config outside prefix foreign executable existing collision shared-note shared-index unreferenced malformed duplicate; do
    make_record_case "project-record-bad-$mode" HANDOFF.md orchestrator/tasks.json object
    add_own_record_file
    path=orchestrator/records/local-task-findings.md
    mkdir -p "$WT/orchestrator/records"
    mv "$WT/docs/records/local-task.md" "$WT/$path"
    perl -pi -e 's,docs/records/local-task.md,orchestrator/records/local-task-findings.md,g' "$WT/$HOFF" "$WT/$TINDEX"
    printf '[{"path":"HANDOFF.md","kind":"handover"},{"path":"orchestrator/tasks.json","kind":"task-index"},{"path":"orchestrator/records","kind":"record-directory"}]\n' > "$HOME_DIR/config/local-landing-records.json"
    expected='Documentation-only task record.'
    case "$mode" in
      source|test|config|outside|prefix)
        case "$mode" in
          source) path=orchestrator/records/source.py ;;
          test) path=orchestrator/records/check.test.sh ;;
          config) path=orchestrator/records/settings.json ;;
          outside) path=tests/findings.md ;;
          prefix) path=orchestrator/records-other/findings.md ;;
        esac
        mkdir -p "$WT/$(dirname "$path")"
        mv "$WT/orchestrator/records/local-task-findings.md" "$WT/$path"
        python3 - "$WT/$HOFF" "$WT/$TINDEX" "$path" <<'PYFIX'
import pathlib, sys
for name in sys.argv[1:3]:
    p = pathlib.Path(name)
    p.write_text(p.read_text().replace('orchestrator/records/local-task-findings.md', sys.argv[3]))
PYFIX
        ;;
      foreign) printf '\nAlso lane-two.\n' >> "$WT/$path"; expected='lane-two' ;;
      executable) chmod +x "$WT/$path"; expected='regular non-executable file' ;;
      existing)
        path=approved.txt
        printf 'changed content\n' > "$WT/$path"
        expected='approved X' ;;
      collision)
        mkdir -p "$PROJ/orchestrator/records"
        printf '# Findings\nLine gained this record.\n' > "$PROJ/$path"
        git -C "$PROJ" add .
        git -C "$PROJ" commit -qm line-record
        BASE=$(git -C "$PROJ" rev-parse HEAD)
        expected='Line gained this record.' ;;
      shared-note)
        perl -pi -e 's/Kept first lane line\./Changed shared line./' "$WT/$HOFF"
        path=$HOFF; expected='Kept first lane line.' ;;
      shared-index)
        perl -pi -e 's/1.00/9.00/' "$WT/$TINDEX"
        path=$TINDEX; expected='lane-one' ;;
      unreferenced)
        perl -pi -e 's/,"record":"orchestrator\/records\/local-task-findings.md"//' "$WT/$TINDEX" ;;
      malformed)
        perl -pi -e 's,orchestrator/records,../records,' "$HOME_DIR/config/local-landing-records.json"
        path='record configuration'; expected='invalid or duplicate' ;;
      duplicate)
        python3 - "$HOME_DIR/config/local-landing-records.json" <<'PYFIX'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
items = json.loads(p.read_text())
p.write_text(json.dumps(items + [items[-1]]))
PYFIX
        path='record configuration'; expected='invalid or duplicate' ;;
    esac
    commit_record_fixture
    out=$(land 2>&1) && fail "$mode: unsafe project record landed"
    assert_contains "$out" "$path" "$mode: refusal omitted examined path"
    assert_contains "$out" "$expected" "$mode: refusal omitted examined content"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$BASE" ] || fail "$mode: refusal moved line"
    cmp "$CASE/line-note" "$PROJ/$HOFF" || fail "$mode: refusal changed handover"
    cmp "$CASE/line-index" "$PROJ/$TINDEX" || fail "$mode: refusal changed task index"
    [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "$mode: refusal dirtied line"
  done
  pass 'declared directories keep source, tests, config, foreign content, shared edits and gained-line loss refused'
}

test_record_replay_freeform_markdown() {
  local out
  make_record_case replay-freeform
  cat "$CASE/base-note" > "$WT/$HOFF"
  printf '\nFinished local-task.\n\nMore than one paragraph.\n\n### Verification\nChecks passed.\n\n### Notes\nFree-form markdown stays intact.\n' >> "$WT/$HOFF"
  git -C "$WT" add .
  git -C "$WT" commit -qm freeform
  X=$(git -C "$WT" rev-parse HEAD)
  perl -pi -e "s/^local_done_head=.*/local_done_head=$X/" "$META"
  out=$(land 2>&1) || fail "free-form note refused: $out"
  cat "$CASE/line-note" > "$CASE/freeform-expected"
  printf '\nFinished local-task.\n\nMore than one paragraph.\n\n### Verification\nChecks passed.\n\n### Notes\nFree-form markdown stays intact.\n' >> "$CASE/freeform-expected"
  cmp "$CASE/freeform-expected" "$PROJ/$HOFF" || fail 'free-form note changed bytes'
  pass 'free-form task notes replay paragraphs and subheadings without requiring a heading format'
}

# A project that replaced its monolithic task index with one file per task:
# the line dropped the index the branch never touched, and already carries the
# branch's per-task file and handover entry byte for byte.
test_per_task_records_replace_monolithic_index() {
  local d="$TMP_ROOT/per-task" replay="$ROOT/bin/fm-local-record-replay.py" mode out
  git init -q -b main "$d"
  mkdir -p "$d/orchestrator/tasks"
  printf '{"id":"old"}\n' > "$d/orchestrator/tasks/old.json"
  printf '# h\n' > "$d/HANDOFF.md"
  printf '{"tasks":[{"id":"old"}]}\n' > "$d/orchestrator/tasks.json"
  git -C "$d" add -A
  git -C "$d" commit -qm base
  git -C "$d" checkout -qb fm/t1
  printf '{"id":"t1"}\n' > "$d/orchestrator/tasks/t1.json"
  printf 'entry t1\n' >> "$d/HANDOFF.md"
  git -C "$d" add -A
  git -C "$d" commit -qm work
  git -C "$d" checkout -q main
  git -C "$d" checkout -q fm/t1 -- orchestrator/tasks/t1.json HANDOFF.md
  git -C "$d" rm -q orchestrator/tasks.json
  git -C "$d" commit -qm 'one file per task'
  for mode in --contained --file-proof --validate-records; do
    out=$(python3 "$replay" "$d" t1 fm/t1 main "$TMP_ROOT/none.json" "$mode" 2>&1) \
      || fail "per-task records refused with $mode: $out"
  done
  # A branch that edits the index the line dropped is still refused.
  git -C "$d" checkout -q fm/t1
  printf '{"tasks":[{"id":"old"},{"id":"t1"}]}\n' > "$d/orchestrator/tasks.json"
  git -C "$d" commit -qam 'edit index'
  git -C "$d" checkout -q main
  out=$(python3 "$replay" "$d" t1 fm/t1 main "$TMP_ROOT/none.json" --contained 2>&1) \
    && fail 'branch edit of a dropped index was accepted'
  assert_contains "$out" 'orchestrator/tasks.json' 'refusal did not name the index'
  pass 'per-task records land when the line dropped an untouched monolithic index, and a branch edit of it still refuses'
}

# A record with no local_done_head= field (written before that field existed,
# or a done report the readiness gate never evaluated) carries readiness only
# as the stamped done line in the status log. Landing puts that line through
# the readiness gate and lands exactly the reported head, which must predate
# the stamp; it records that head and stamp only once the landing succeeds. A
# refused report never lands the branch tip and leaves the record untouched.
unpinned_done() {  # <at-epoch>
  printf 'done [at=%s]: ready in branch fm/local-task\n' "$1" > "$HOME_DIR/state/local-task.status"
}
unpinned_case() {  # <name> <commit-epoch>: X committed at that time
  make_case "$1"
  GIT_COMMITTER_DATE="@$2" git -C "$WT" commit -q --amend --no-edit
  X=$(git -C "$WT" rev-parse HEAD)
}
test_unpinned_readiness_goes_through_gate() {
  local at out now
  now=$(date +%s)
  for at in 1780000000 "$now"; do
    unpinned_case "unpinned-ready-$at" "$((at - 60))"
    unpinned_done "$at"
    land >/dev/null || fail "an unpinned ready report at=$at did not land"
    [ "$(git -C "$PROJ" rev-parse HEAD)" = "$X" ] || fail 'unpinned landing did not use the reported head'
    [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail 'the landing did not record the reported head'
    [ "$(fm_dod_local_done_at "$META")" = "$at" ] || fail 'the landing did not record the report stamp'
  done

  unpinned_case unpinned-no-status "$((now - 60))"
  assert_refused
  unpinned_case unpinned-not-done "$((now - 60))"
  printf 'working [at=%s]: busy\n' "$now" > "$HOME_DIR/state/local-task.status"
  assert_refused
  unpinned_case unpinned-unstamped "$((now - 60))"
  printf 'done: ready in branch fm/local-task\n' > "$HOME_DIR/state/local-task.status"
  assert_refused
  # A present but malformed head field is never re-derived from the status log.
  unpinned_case unpinned-malformed "$((now - 60))"
  unpinned_done "$now"
  printf 'local_done_head=%s\n' "${X:0:8}" >> "$META"
  assert_refused
  # Reported on X, then Y was committed on the branch: Y was never reported.
  unpinned_case unpinned-later-commit "$((now - 120))"
  unpinned_done "$((now - 60))"
  GIT_COMMITTER_DATE="@$now" git -C "$WT" commit -q --allow-empty -m Y
  out=$(land 2>&1) && fail "a commit made after the report landed: $out"
  assert_contains "$out" 'committed after the done report' 'refusal omitted the late commit'
  assert_refused
  # The worker reported Y from a detached HEAD: the gate refuses it as
  # unreachable outside the worker copy, so neither Y nor the branch tip X lands.
  unpinned_case unpinned-gate-refused "$((now - 120))"
  git -C "$WT" checkout -q --detach
  GIT_COMMITTER_DATE="@$((now - 90))" git -C "$WT" commit -q --allow-empty -m Y
  unpinned_done "$((now - 60))"
  out=$(land 2>&1) && fail "a gate-refused report landed: $out"
  assert_contains "$out" 'unreachable outside the worker copy' 'refusal omitted the gate reason'
  assert_refused
  # An accepted report for a task still held for the captain refuses, and the
  # record stays unpinned.
  unpinned_case unpinned-held "$((now - 120))"
  unpinned_done "$((now - 60))"
  cp -R "$ROOT/bin" "$CASE/toolbin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CASE/toolbin/fm-captain-hold.sh"
  out=$(MERGE_SCRIPT="$CASE/toolbin/fm-merge-local.sh" land 2>&1) && fail "a held task landed: $out"
  assert_contains "$out" 'still held for the captain' 'refusal omitted the captain hold'
  grep -q '^local_done_' "$META" && fail 'a held landing recorded readiness'
  MERGE_SCRIPT="$CASE/toolbin/fm-merge-local.sh" assert_refused
  # The current shape still names its own head, whatever the status says.
  make_case unpinned-current
  printf 'working: busy\n' > "$HOME_DIR/state/local-task.status"
  record_done || fail 'done head was not accepted'
  land >/dev/null || fail 'current-shape record did not land'
  pass 'an unpinned ready report lands its reported head and records it; no, non-done, unstamped, malformed, later-commit, gate-refused and held readiness refuse untouched'
}

# A task with a recorded base lands its accepted done head on that local
# branch: a checkout on another branch refuses, a ship branch advanced past the
# done head still refuses there, and the default branch never moves.
test_recorded_base_lands_the_done_head_on_that_branch() {
  local main out rc
  make_case based
  main=$(git -C "$PROJ" branch --show-current)
  git -C "$PROJ" branch feature "$BASE"
  printf 'base_branch=feature\n' >> "$META"
  record_done || fail 'based done head was not accepted'
  [ "$(fm_dod_local_done_head "$META")" = "$X" ] || fail 'based readiness did not pin X'

  rc=0
  out=$(land 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a based task landed while the checkout was on $main: $out"
  assert_contains "$out" "recorded base branch 'feature'" 'the wrong-branch refusal did not name the recorded base'
  [ "$(git -C "$PROJ" rev-parse "$main")" = "$BASE" ] || fail 'the wrong-branch refusal moved the default branch'
  [ "$(git -C "$PROJ" rev-parse feature)" = "$BASE" ] || fail 'the wrong-branch refusal moved the base branch'

  git -C "$PROJ" checkout -q feature || fail 'could not check out the base branch'
  git -C "$WT" commit -q --allow-empty -m Y
  assert_refused
  [ "$(git -C "$PROJ" rev-parse feature)" = "$BASE" ] || fail 'an advanced ship branch moved the base branch'

  git -C "$WT" reset -q --hard "$X"
  out=$(land 2>&1) || fail "the accepted done head did not land on the recorded base: $out"
  assert_contains "$out" 'into local feature' 'the landing did not report the base branch'
  [ "$(git -C "$PROJ" rev-parse feature)" = "$X" ] || fail 'the base branch was not fast-forwarded to X'
  [ "$(git -C "$PROJ" rev-parse "$main")" = "$BASE" ] || fail 'landing on the base branch moved the default branch'
  [ "$(cat "$PROJ/approved.txt")" = 'approved X' ] || fail 'landing did not update the checkout'
  pass 'a recorded base lands exactly the accepted done head there and refuses any other checkout branch'
}

# A tag that shares the recorded base's name must not stand in for the branch:
# the fast-forward starts from the branch tip and leaves a clean checkout.
test_recorded_base_shadowed_by_a_tag_lands_on_the_branch() {
  local out tip
  make_case based-tag
  git -C "$PROJ" checkout -q -b feature
  printf 'on the base\n' > "$PROJ/base.txt"
  git -C "$PROJ" add base.txt
  git -C "$PROJ" commit -q -m B
  tip=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$WT" rebase -q "$tip" >/dev/null || fail 'could not rebase the ship onto the base branch'
  X=$(git -C "$WT" rev-parse HEAD)
  git -C "$PROJ" tag feature "$BASE"
  printf 'base_branch=feature\n' >> "$META"
  record_done || fail 'based done head was not accepted'

  out=$(land 2>&1) || fail "a tag named like the base blocked the landing: $out"
  assert_contains "$out" "into local feature ($tip -> " 'the landing did not start from the base branch tip'
  [ "$(git -C "$PROJ" rev-parse refs/heads/feature)" = "$X" ] || fail 'the base branch was not fast-forwarded to X'
  [ "$(git -C "$PROJ" rev-parse refs/tags/feature)" = "$BASE" ] || fail 'the landing moved the tag'
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "the landing left a dirty checkout: $(git -C "$PROJ" status --porcelain)"
  [ "$(cat "$PROJ/base.txt")" = 'on the base' ] || fail 'the landing dropped the base branch content'
  pass 'a same-named tag does not displace the recorded base branch it lands on'
}

fm_test_run test_unpinned_readiness_goes_through_gate test_per_task_records_replace_monolithic_index test_project_record_directory test_project_record_directory_refusals test_record_replay_carries_own_new_files test_new_record_files_do_not_relax_refusals \
  test_identical_record_replay_losing_main_refuses test_identical_replay_preserving_main_is_ready test_identical_record_replay_requires_newer_report \
  test_different_record_replay_keeps_head test_identical_record_replay_missing_heads_refuse \
  test_fast_forward_index_shapes_preserve_other_lanes test_record_index_shapes_preserve_other_lanes test_record_index_shapes_refuse_bad_entries test_record_replay_freeform_markdown test_record_replay_branch_race_refuses test_string_only_manifest_index_lands test_new_shared_files_fast_forward test_record_replay_preserves_new_line_only_index test_fast_forward_record_loss_refuses test_stale_record_replay_lands_and_contains test_record_replay_refuses_lost_lines_and_objects \
  test_record_replay_configuration_and_bad_records test_newer_report_of_already_landed_rebase test_two_tasks_cannot_undo_a_same_tree_landing test_branch_advance_does_not_change_approval \
  test_missing_and_malformed_head_refuse test_refused_then_accepted_landing_keeps_whole_record \
  test_change_after_hold_check_refuses \
  test_diverged_default_refuses test_change_during_approval_check_refuses \
  test_snapshot_cannot_pin_a_replacement_task test_done_recording_preserves_caller_locks \
  test_control_locked_done_recording_takes_metadata_lock \
  test_rebased_same_change_replaces_recorded_head test_rereading_a_bound_report_cannot_take_a_rebase \
  test_rebased_revision_or_unbranched_head_refuses \
  test_stale_commit_name_lands_rebased_branch test_content_equal_branch_lands \
  test_differing_tree_refuses_after_main_moves test_conflicting_change_refuses_after_main_moves \
  test_uncommitted_work_refuses_after_main_moves test_already_landed_content_not_landed_twice \
  test_merge_history_refuses_after_main_moves test_missing_recorded_commit_refuses \
  test_landing_that_drops_landed_files_refuses_by_name test_deliberate_deletion_lands_when_confirmed \
  test_content_equal_rebase_with_deletion_needs_confirmation test_bad_confirmation_arguments_refuse \
  test_branch_actor_is_refused_by_the_tool \
  test_newer_report_of_continued_branch_replaces_head test_two_commit_change_is_never_half_landed \
  test_rereading_a_bound_report_cannot_take_later_work test_newer_report_with_changed_tree_refuses \
  test_newer_report_off_fast_forward_refuses test_missing_record_or_report_refuses \
  test_newer_report_of_reapplied_change_replaces_head test_newer_report_of_reapplication_refusals \
  test_reapplied_binary_conflict_refuses test_reapplied_deletion_needs_confirmation \
  test_reapplication_without_a_movable_record_refuses \
  test_no_refused_landing_changed_its_record \
  test_recorded_base_lands_the_done_head_on_that_branch test_recorded_base_shadowed_by_a_tag_lands_on_the_branch
