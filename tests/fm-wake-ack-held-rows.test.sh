#!/usr/bin/env bash
# tests/fm-wake-ack-held-rows.test.sh - a main acknowledgement must retire its
# recovery episode once every row main was presented is consumed, even while a
# live supervision-branch grant still holds other queued rows, and must never
# leave an episode open silently. Reproduction of the fault where the printed
# WAKE_ACK_REQUIRED command ran, printed nothing, and left state/.watcher-down
# at announced:handling so every later wake stayed held. A main acknowledgement
# that leaves rows no actor holds must hand them back to the watcher on the same
# generation, so the watcher's arm check delivers them instead of waiting.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-ack-held-rows-tests)
mkdir -p "$TMP_ROOT/config"
: > "$TMP_ROOT/config/supervision-host-off"
export FM_CONFIG_OVERRIDE="$TMP_ROOT/config"

# Queue one row for main and one row granted to a live branch, then drain as
# main so the marker is announced:handling with a printed acknowledgement.
setup_held_case() {  # <name>; sets state, GEN, ACK, HOLDER
  local dir
  dir=$(make_case "$1")
  state="$dir/state"
  append_wake "$state" check main-row p1
  append_wake "$state" check branch-row p2
  sleep 120 &
  HOLDER=$!
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$HOLDER" g1 >/dev/null || fail "grant activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish g1 2 >/dev/null || fail "grant publish failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ACK=$(sed -n 's/^WAKE_ACK_REQUIRED: after handling completes run bin\/fm-wake-drain.sh --ack-through \([0-9]*\) --recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  GEN=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  [ -n "$ACK" ] && [ -n "$GEN" ] || fail "drain printed no acknowledgement: $(cat "$dir/drain.err")"
  CASE_DIR=$dir
}

test_ack_retires_episode_while_branch_holds_other_rows() {
  local state ACK GEN HOLDER CASE_DIR
  setup_held_case held-retire
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ACK" --recovery-generation "$GEN" \
    > "$CASE_DIR/ack.out" 2> "$CASE_DIR/ack.err" || fail "ack failed"
  kill "$HOLDER" 2>/dev/null
  case "$(cat "$state/.watcher-down")" in
    acked:*) ;;
    *) fail "episode stayed open after main consumed everything it was presented: $(cat "$state/.watcher-down")" ;;
  esac
  grep -q 'branch-row' "$state/.wake-queue" || fail "the branch's row was consumed by main's ack"
  grep -q 'main-row' "$state/.wake-queue" && fail "main's presented row survived its ack"
  append_wake "$state" check later-row p3
  case "$(cat "$state/.watcher-down")" in
    pending:downtime:*) ;;
    *) fail "a later wake did not open a fresh episode: $(cat "$state/.watcher-down")" ;;
  esac
  pass "a main ack retires its episode while a live branch grant holds other rows"
}

test_ack_with_row_above_cutoff_keeps_episode_and_says_why() {
  local dir state out ack gen
  dir=$(make_case above-cutoff)
  state="$dir/state"
  append_wake "$state" check first p1
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ack=$(sed -n 's/.*--ack-through \([0-9]*\) .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/.*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  append_wake "$state" check second p2
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1) \
    || fail "ack failed"
  case "$(cat "$state/.watcher-down")" in
    pending:*) ;;
    *) fail "a row that arrived after presentation must keep an episode pending: $(cat "$state/.watcher-down")" ;;
  esac
  case "$out" in
    *"newer recovery episode"*|*"still queued"*) ;;
    *) fail "ack left rows queued without saying why: [$out]" ;;
  esac
  pass "a row arriving after presentation keeps the episode and the ack says so"
}

test_ack_consuming_nothing_is_never_silent() {
  local dir state ack gen out rc
  dir=$(make_case nothing-consumed)
  state="$dir/state"
  append_wake "$state" check first p1
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ack=$(sed -n 's/.*--ack-through \([0-9]*\) .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/.*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  # The presented row vanishes and an unpresented one arrives: the ack removes
  # nothing while its cutoff equals the highest presented row.
  : > "$state/.wake-queue"
  append_wake "$state" check second p2
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || fail "ack exited $rc"
  case "$out" in
    *"nothing was acknowledged"*|*"0 row(s) consumed"*) ;;
    *) fail "an ack that consumed nothing was silent: [$out]" ;;
  esac
  case "$out" in
    *WAKE_ACK_REQUIRED*) ;;
    *) fail "the no-op ack did not name the next command: [$out]" ;;
  esac
  # Replay with the queue empty: the ack retires the episode and says so.
  : > "$state/.wake-queue"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] || fail "replayed ack exited $rc"
  case "$(cat "$state/.watcher-down")" in
    acked:*) ;;
    *) fail "a replayed ack over an empty queue must retire the episode: $(cat "$state/.watcher-down")" ;;
  esac
  case "$out" in
    *"episode retired"*) ;;
    *) fail "a replayed ack over an empty queue did not report the retirement: [$out]" ;;
  esac
  case "$out" in
    *"nothing was acknowledged"*) fail "a successful ack was reported as a no-op: [$out]" ;;
  esac
  pass "an ack that consumes nothing prints why, and a retiring one says so"
}

test_branch_ack_with_main_rows_queued_is_not_told_to_rerun() {
  local dir state holder ack gen out rc
  dir=$(make_case branch-ack-main-rows)
  state="$dir/state"
  append_wake "$state" check main-row p1
  append_wake "$state" check branch-row p2
  sleep 120 &
  holder=$!
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$holder" g1 >/dev/null || fail "grant activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish g1 2 >/dev/null || fail "grant publish failed"
  FM_SUPERVISION_ACTOR=branch FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "branch drain failed: $(cat "$dir/drain.err")"
  ack=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--ack-through \([0-9]*\) .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  [ -n "$ack" ] && [ -n "$gen" ] || { kill "$holder" 2>/dev/null; fail "branch drain printed no acknowledgement: $(cat "$dir/drain.err")"; }
  out=$(FM_SUPERVISION_ACTOR=branch FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1)
  rc=$?
  kill "$holder" 2>/dev/null
  [ "$rc" -eq 0 ] || fail "branch ack exited $rc: [$out]"
  grep -q 'branch-row' "$state/.wake-queue" && fail "the branch's acknowledged row survived its ack"
  grep -q 'main-row' "$state/.wake-queue" || fail "the branch's ack consumed main's row"
  case "$out" in
    *"re-run bin/fm-wake-drain.sh"*) fail "a successful branch ack was told to drain again: [$out]" ;;
  esac
  pass "a branch ack that leaves main's rows queued is not told to drain again"
}

# The watcher's locked arm-check answer for <state>: wait (an episode is being
# handled, nothing is re-presented) or recover (a recovery wake is delivered).
arm_check_action() {  # <state>
  FM_STATE_OVERRIDE="$1" bash -c '. "$1"; fm_recovery_marker_arm_check "$STATE/.watcher-down" && printf "%s\n" "$FM_RECOVERY_MARKER_ACTION"' \
    _ "$ROOT/bin/fm-wake-lib.sh"
}

# Reproduction of the re-jam: main is presented its row while a live branch
# grant holds another; the branch turn ends without consuming its row and the
# grant is released; main then runs its printed acknowledgement. Before the
# fix the ack left the episode in handling with that row queued, so every
# watcher arm check answered wait and no wake ever reached main.
test_ack_hands_back_rows_a_released_grant_left() {
  local dir state ack gen out arm
  dir=$(make_case released-grant)
  state="$dir/state"
  append_wake "$state" check main-row p1
  append_wake "$state" signal task2.status p2
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" g1 >/dev/null || fail "grant activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish g1 2 >/dev/null || fail "grant publish failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ack=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--ack-through \([0-9]*\) .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  [ "$ack" = 1 ] && [ -n "$gen" ] || fail "fixture: main was not presented only its own row: $(cat "$dir/drain.err")"
  FM_STATE_OVERRIDE="$state" "$GRANT" release g1 >/dev/null || fail "grant release failed"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1) \
    || fail "ack failed: $out"
  grep -q 'main-row' "$state/.wake-queue" && fail "main's presented row survived its ack"
  grep -q 'task2.status' "$state/.wake-queue" || fail "the released row was consumed without being presented"
  [ "$(cat "$state/.watcher-down")" = "pending:downtime:$gen" ] \
    || fail "the ack left the released row behind a handling episode: $(cat "$state/.watcher-down")"
  arm=$(arm_check_action "$state") || fail "arm check failed"
  [ "$arm" = recover ] || fail "the watcher would not re-present the released row (arm check: $arm)"
  case "$out" in
    *"still queued (2)"*"run bin/fm-wake-drain.sh now"*) ;;
    *) fail "the ack did not name the uncovered row and the next step: [$out]" ;;
  esac
  # The re-presentation is an ordinary drain on the same generation, and its
  # acknowledgement retires the episode.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/again.out" 2> "$dir/again.err" || fail "re-drain failed"
  grep -q "^WAKE_ACK_REQUIRED: .*--ack-through 2 --recovery-generation $gen\$" "$dir/again.err" \
    || fail "the re-presentation did not keep the generation: $(cat "$dir/again.err")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 2 --recovery-generation "$gen" >/dev/null 2>&1 \
    || fail "re-presented ack failed"
  [ ! -s "$state/.wake-queue" ] || fail "the re-presented row survived its ack"
  [ "$(cat "$state/.watcher-down")" = "acked:handling:$gen" ] \
    || fail "the re-presented ack did not retire the episode: $(cat "$state/.watcher-down")"
  pass "an ack that leaves a row nobody holds hands it back to the watcher on the same generation"
}

# The released row sits below main's cutoff: the grant held row 1 while main
# was presented only row 2, so main's ack through 2 must not consume row 1 it
# never saw, and must hand it back to the watcher on the same generation.
test_ack_hands_back_released_row_below_cutoff() {
  local dir state ack gen out arm
  dir=$(make_case released-below-cutoff)
  state="$dir/state"
  append_wake "$state" signal task1.status p1
  append_wake "$state" check main-row p2
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" g1 >/dev/null || fail "grant activate failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish g1 1 >/dev/null || fail "grant publish failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ack=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--ack-through \([0-9]*\) .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  [ "$ack" = 2 ] && [ -n "$gen" ] || fail "fixture: main was not presented only row 2: $(cat "$dir/drain.err")"
  grep -q 'task1.status' "$dir/drain.out" && fail "fixture: main was presented the granted row"
  FM_STATE_OVERRIDE="$state" "$GRANT" release g1 >/dev/null || fail "grant release failed"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1) \
    || fail "ack failed: $out"
  grep -q 'main-row' "$state/.wake-queue" && fail "main's presented row survived its ack"
  grep -q 'task1.status' "$state/.wake-queue" || fail "the released row below the cutoff was consumed without being presented"
  [ "$(cat "$state/.watcher-down")" = "pending:downtime:$gen" ] \
    || fail "the ack did not hand the released row back on the same generation: $(cat "$state/.watcher-down")"
  arm=$(arm_check_action "$state") || fail "arm check failed"
  [ "$arm" = recover ] || fail "the watcher would not re-present the released row (arm check: $arm)"
  case "$out" in
    *"still queued (1)"*"run bin/fm-wake-drain.sh now"*) ;;
    *) fail "the ack did not name the unpresented row and the next step: [$out]" ;;
  esac
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/again.out" 2> "$dir/again.err" || fail "re-drain failed"
  grep -q 'task1.status' "$dir/again.out" || fail "the re-drain did not present the released row: $(cat "$dir/again.out")"
  grep -q "^WAKE_ACK_REQUIRED: .*--ack-through 1 --recovery-generation $gen\$" "$dir/again.err" \
    || fail "the re-presentation did not keep the generation: $(cat "$dir/again.err")"
  pass "an ack never consumes a released row below its cutoff that main was not presented"
}

test_ack_below_a_newer_presentation_keeps_handling_and_names_it() {
  local dir state ack gen out
  dir=$(make_case newer-presentation)
  state="$dir/state"
  append_wake "$state" check first p1
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail "drain failed"
  ack=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--ack-through \([0-9]*\) .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED: .*--recovery-generation \(.*\)$/\1/p' "$dir/drain.err")
  append_wake "$state" check second p2
  # Main drains again before acknowledging, so it is now handling row 2 too.
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "second drain failed"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$ack" --recovery-generation "$gen" 2>&1) \
    || fail "ack failed: $out"
  case "$(cat "$state/.watcher-down")" in
    pending:handling:"$gen") ;;
    *) fail "a row main is still handling reopened its episode: $(cat "$state/.watcher-down")" ;;
  esac
  case "$out" in
    *"above this cutoff are still queued (2)"*) ;;
    *) fail "the ack did not name the presented row it left: [$out]" ;;
  esac
  pass "an ack below main's newer presentation keeps that handling open and names the row"
}

test_ack_retires_episode_while_branch_holds_other_rows
test_ack_with_row_above_cutoff_keeps_episode_and_says_why
test_ack_consuming_nothing_is_never_silent
test_branch_ack_with_main_rows_queued_is_not_told_to_rerun
test_ack_hands_back_rows_a_released_grant_left
test_ack_below_a_newer_presentation_keeps_handling_and_names_it
test_ack_hands_back_released_row_below_cutoff
