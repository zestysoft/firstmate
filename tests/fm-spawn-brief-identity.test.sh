#!/usr/bin/env bash
# Regression tests for fm-spawn's brief identity check.
#
# A brief copied from another task's file still names that task's status file,
# so the worker would deliver the wrong task and report success.
# These tests drive the real spawn path with a fake terminal and prove a
# scaffolded brief carrying another task id is refused before anything
# launches, while a matching brief spawns and prints the task id and title.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-brief-identity)

# Sets HOME_DIR, PROJECT_DIR, POOL_DIR, and FAKEBIN_DIR for one case.
make_case() {
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  HOME_DIR="$case_dir/home"
  PROJECT_DIR="$case_dir/project"
  POOL_DIR="$case_dir/pool"
  FAKEBIN_DIR=$(make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config"
  printf 'codex\n' > "$HOME_DIR/config/crew-harness"
  touch "$HOME_DIR/state/.last-watcher-beat"
  git init --quiet -b main "$PROJECT_DIR"
  printf 'base\n' > "$PROJECT_DIR/README.md"
  git -C "$PROJECT_DIR" add README.md
  git -C "$PROJECT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git -C "$PROJECT_DIR" worktree add --quiet --detach "$POOL_DIR" "$(git -C "$PROJECT_DIR" rev-parse HEAD)"
}

scaffold() { # <id>
  FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" "$ROOT/bin/fm-brief.sh" "$1" "$(basename "$PROJECT_DIR")" --scout >/dev/null \
    || fail "fm-brief.sh could not scaffold $1"
}

test_copied_brief_is_refused_and_launches_nothing() {
  local out status
  make_case "${1:-copied}"
  scaffold accessory-spin
  mkdir -p "$HOME_DIR/data/buddy-care"
  cp "$HOME_DIR/data/accessory-spin/brief.md" "$HOME_DIR/data/buddy-care/brief.md"
  out=$(fm_test_run_spawn "$HOME_DIR" "$POOL_DIR" "$FAKEBIN_DIR" buddy-care "$PROJECT_DIR" --scout)
  status=$?
  [ "$status" -ne 0 ] || fail "a brief carrying another task id was spawned: $out"
  assert_contains "$out" "brief/task id mismatch" "the refusal did not name the mismatch"
  assert_contains "$out" "accessory-spin" "the refusal did not name the brief's task id"
  assert_contains "$out" "$HOME_DIR/data/buddy-care/brief.md" "the refusal did not name the brief path"
  [ ! -e "$HOME_DIR/state/buddy-care.meta" ] || fail "a refused brief still published task metadata"
  pass "a copied brief carrying another task id is refused and launches nothing"
}

test_matching_brief_spawns_and_prints_the_title() {
  local out status
  make_case matching
  scaffold buddy-care
  sed -i.bak -e 's/{TASK}/Give the buddy a treat/' -e 's/{FIRSTMATE_SPEC}/Do it./' "$HOME_DIR/data/buddy-care/brief.md"
  out=$(fm_test_run_spawn "$HOME_DIR" "$POOL_DIR" "$FAKEBIN_DIR" buddy-care "$PROJECT_DIR" --scout)
  status=$?
  expect_code 0 "$status" "a matching brief should spawn"$'\n'"$out"
  assert_contains "$out" "spawning task buddy-care: Give the buddy a treat" \
    "the spawn did not print the task id and title"
  assert_contains "$out" "brief intent: Give the buddy a treat" \
    "the spawn did not print the brief's own intent line"
  pass "a matching brief spawns and prints the task id and title"
}

test_copied_brief_is_refused_and_launches_nothing
test_copied_brief_is_refused_and_launches_nothing "copied in John O'Doe home"
test_matching_brief_spawns_and_prints_the_title

echo "# all fm-spawn-brief-identity tests passed"
