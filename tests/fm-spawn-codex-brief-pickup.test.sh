#!/usr/bin/env bash
# Regression for the codex launch that comes up at its idle prompt with the
# positional brief never consumed (no transcript, no status line, a pane that
# still looks alive). bin/fm-spawn.sh's post-launch pickup gate must confirm the
# worker took the brief, deliver the brief pointer once into a proven-idle
# composer, refuse when that also fails, and never type into anything it cannot
# prove is codex's own empty composer.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-codex-brief-pickup)

# make_fakebin <dir>: the spawn tmux stub with a scripted codex pane. The scene
# comes from FM_FAKE_CODEX_SCENE and flips to its post-pointer form once the
# recovery pointer has been typed. Every send-keys literal is logged.
make_fakebin() {
  local fakebin
  fakebin=$(fm_test_make_spawn_fakebin "$1")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
esc=$(printf '\033')
window_file="$(dirname "$0")/.spawn-window"
pointer_sent=no
[ ! -e "$FM_FAKE_CODEX_DIR/pointer.sent" ] || pointer_sent=yes
scene=${FM_FAKE_CODEX_SCENE:-idle-forever}
if [ "$pointer_sent" = yes ] && [ "$scene" = idle-until-pointer ]; then
  scene=working
fi
styled=no
for a in "$@"; do [ "$a" != -e ] || styled=yes; done
screen() {
  case "$scene" in
    working)
      printf '>_ OpenAI Codex (v0.167.2)\n\n› Read the brief\n\n• Working (3s • esc to interrupt)\n\n'
      if [ "$styled" = yes ]; then printf '%s[1m›%s[0m %s[2mAsk Codex to do anything%s[0m\n' "$esc" "$esc" "$esc" "$esc"
      else printf '› Ask Codex to do anything\n'; fi
      printf '  gpt-5 low · ~/work\n'
      ;;
    finished-fast)
      # The turn already ended: the brief is in the transcript above an idle composer.
      printf '>_ OpenAI Codex (v0.167.2)\n\n› ## Captain'"'"'s intent\n  brief for %s\n\n• Done.\n\n' "$FM_FAKE_CODEX_ID"
      if [ "$styled" = yes ]; then printf '%s[1m›%s[0m %s[2mAsk Codex to do anything%s[0m\n' "$esc" "$esc" "$esc" "$esc"
      else printf '› Ask Codex to do anything\n'; fi
      printf '  gpt-5 low · ~/work\n'
      ;;
    idle-forever|idle-until-pointer)
      placeholder=${FM_FAKE_CODEX_PLACEHOLDER:-Ask Codex to do anything}
      printf '>_ OpenAI Codex (v0.167.2)\n\n'
      if [ "$styled" = yes ]; then printf '%s[1m›%s[0m %s[2m%s%s[0m\n' "$esc" "$esc" "$esc" "$placeholder" "$esc"
      else printf '› %s\n' "$placeholder"; fi
      printf '  gpt-5 low · ~/work\n'
      ;;
    shell-after-codex)
      # codex drew its banner and exited; the login shell's `❯` prompt sits below.
      printf '>_ OpenAI Codex (v0.167.2)\n\nToken usage: total=0\n❯ \n'
      ;;
    working-quotes-signin)
      # A live session whose transcript quotes both sign-in screen lines.
      printf ">_ OpenAI Codex (v0.167.2)\n\n› Read the brief\n\n  Welcome to Codex, OpenAI's command-line coding agent\n  1. Sign in with ChatGPT\n\n• Working (3s • esc to interrupt)\n\n› Ask Codex to do anything\n  gpt-5 low · ~/work\n"
      ;;
    modal)
      printf '  Update available · 0.167.2 → 0.174.0\n\n› 1. Update now (runs the installer)\n  2. Skip\n  3. Skip until next version\n'
      ;;
    signin)
      # Real capture of codex's welcome/sign-in onboarding screen (no banner).
      printf "  Welcome to Codex, OpenAI's command-line coding agent\n\n  Choose how you want to use Codex.\n\n> 1. Sign in with ChatGPT\n     Usage included with Plus, Pro, Business, and Enterprise plans\n\n  2. Sign in with Device Code\n     Sign in from another device with a one-time code\n\n  3. Sign in another way\n     Use an API key or another provider\n\n  Press enter to continue\n"
      ;;
    shell-died)
      printf 'zsh: command not found: codex\n❯ \n'
      ;;
    blank) ;;
  esac
}
cursor_row() {
  case "$scene" in
    idle-forever|idle-until-pointer) printf '2\n' ;;
    working) printf '6\n' ;;
    working-quotes-signin) printf '9\n' ;;
    finished-fast) printf '7\n' ;;
    modal|signin) printf '2\n' ;;
    shell-died) printf '1\n' ;;
    shell-after-codex) printf '3\n' ;;
    *) printf '0\n' ;;
  esac
}
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{cursor_y}"*) cursor_row; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  capture-pane) screen; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    name=; previous=
    for arg in "$@"; do [ "$previous" = -n ] && name=$arg; previous=$arg; done
    printf '%s\n' "$name" > "$window_file"; exit 0 ;;
  kill-window) : > "$window_file"; printf 'kill\n' >> "$FM_FAKE_CODEX_DIR/keys.log"; exit 0 ;;
  has-session|new-session|set-window-option) exit 0 ;;
  send-keys)
    prev=
    for a in "$@"; do
      if [ "$prev" = -l ]; then
        case "$a" in
          *'Read the brief at'*)
            printf 'pointer\n' >> "$FM_FAKE_CODEX_DIR/pointer.log"
            : > "$FM_FAKE_CODEX_DIR/pointer.sent"
            ;;
        esac
      fi
      prev=$a
    done
    for a in "$@"; do
      case "$a" in Enter|C-m|Escape|Down|Up) printf '%s\n' "$a" >> "$FM_FAKE_CODEX_DIR/keys.log" ;; esac
    done
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# run_case <name> <scene> [extra env as VAR=value...] -> sets OUT, RC, CASE_DIR, HOME_DIR
run_case() {
  local name=$1 scene=$2 id proj wt fakebin
  shift 2
  id="codex-pickup-$name"
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  proj="$CASE_DIR/project"
  wt="$CASE_DIR/wt"
  CASE_ID=$id
  mkdir -p "$CASE_DIR/fakestate"
  fakebin=$(make_fakebin "$CASE_DIR/fake")
  fm_test_spawn_home "$HOME_DIR" codex
  fm_test_spawn_brief "$HOME_DIR" "$id"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  # shellcheck disable=SC2016 # single quotes intentional: $1/$@ expand inside the bash -c script
  OUT=$(env \
    FM_FAKE_CODEX_DIR="$CASE_DIR/fakestate" FM_FAKE_CODEX_SCENE="$scene" FM_FAKE_CODEX_ID="$id" \
    FM_CODEX_PICKUP_POLLS=12 FM_CODEX_PICKUP_IDLE_POLLS=3 FM_CODEX_POLL_INTERVAL=0 \
    FM_CODEX_SUBMIT_SLEEP=0 "$@" \
    bash -c '. "$1/tests/fixtures.sh"; shift; fm_test_run_spawn "$@"' _ "$ROOT" \
      "$HOME_DIR" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off)
  RC=$?
}

pointer_count() {
  if [ -f "$CASE_DIR/fakestate/pointer.log" ]; then
    wc -l < "$CASE_DIR/fakestate/pointer.log" | tr -d '[:space:]'
  else
    printf '0'
  fi
}

test_a_worker_already_processing_its_brief_is_left_alone() {
  run_case working working
  [ "$RC" -eq 0 ] || fail "a worker showing a busy turn must spawn cleanly (rc=$RC): $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a busy worker received a brief pointer"
  pass "a busy codex worker is confirmed without any typing"
}

test_a_worker_that_finished_its_turn_fast_is_not_mistaken_for_a_dropped_brief() {
  run_case finished finished-fast
  [ "$RC" -eq 0 ] || fail "an idle composer holding the brief in its transcript must spawn cleanly (rc=$RC): $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a worker whose transcript holds the brief received a pointer"
  pass "an idle composer above a brief-bearing transcript is not a dropped brief"
}

test_a_worker_with_a_status_line_is_not_mistaken_for_a_dropped_brief() {
  # The status file gains a worker line while the gate polls; the composer is idle.
  local id=codex-pickup-status-line
  CASE_DIR="$TMP_ROOT/status-line"
  mkdir -p "$CASE_DIR/fakestate"
  local fakebin proj wt
  fakebin=$(make_fakebin "$CASE_DIR/fake")
  HOME_DIR="$CASE_DIR/home"; proj="$CASE_DIR/project"; wt="$CASE_DIR/wt"
  fm_test_spawn_home "$HOME_DIR" codex
  fm_test_spawn_brief "$HOME_DIR" "$id"
  fm_git_worktree "$proj" "$wt" wt-status
  # A worker line already written before the gate starts is the baseline; the
  # fake appends another through the pane read, as a live worker would.
  mkdir -p "$fakebin"
  mv "$fakebin/tmux" "$fakebin/tmux.real"
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$1" in capture-pane) printf 'working [at=1]: setup done\n' >> "$HOME_DIR/state/$id.status" ;; esac
exec "$fakebin/tmux.real" "\$@"
SH
  chmod +x "$fakebin/tmux"
  OUT=$(FM_FAKE_CODEX_DIR="$CASE_DIR/fakestate" FM_FAKE_CODEX_SCENE=idle-forever FM_FAKE_CODEX_ID="$id" \
    FM_CODEX_PICKUP_POLLS=12 FM_CODEX_PICKUP_IDLE_POLLS=3 FM_CODEX_POLL_INTERVAL=0 \
    fm_test_run_spawn "$HOME_DIR" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off)
  RC=$?
  [ "$RC" -eq 0 ] || fail "a worker that wrote its own status line must spawn cleanly (rc=$RC): $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a worker with a status line received a pointer"
  pass "a worker-written status line proves pickup even at an idle composer"
}

test_a_dropped_brief_is_redelivered_once_and_the_spawn_succeeds() {
  run_case dropped idle-until-pointer
  [ "$RC" -eq 0 ] || fail "a recoverable dropped brief must spawn cleanly after one redelivery (rc=$RC): $OUT"
  [ "$(pointer_count)" = 1 ] || fail "expected exactly one brief pointer, saw $(pointer_count)"
  grep -Fq "came up at its idle prompt without taking its brief" <<<"$OUT" || fail "the redelivery was not announced: $OUT"
  grep -Fq "spawned $CASE_ID" <<<"$OUT" || fail "the spawn did not report success: $OUT"
  pass "a dropped brief gets one pointer and the spawn then succeeds"
}

test_a_dropped_brief_is_recovered_under_any_codex_placeholder() {
  local placeholder name
  for placeholder in 'Use /skills to list available skills' 'Explain this codebase'; do
    name=placeholder-${placeholder%% *}
    run_case "$name" idle-until-pointer FM_FAKE_CODEX_PLACEHOLDER="$placeholder"
    [ "$RC" -eq 0 ] || fail "a dropped brief under placeholder '$placeholder' must recover (rc=$RC): $OUT"
    [ "$(pointer_count)" = 1 ] || fail "placeholder '$placeholder': expected exactly one brief pointer, saw $(pointer_count)"
  done
  pass "the dropped brief is recovered whichever placeholder codex rotates in"
}

test_a_brief_dropped_twice_refuses_the_spawn_after_exactly_one_retry() {
  run_case stuck idle-forever
  [ "$RC" -ne 0 ] || fail "a worker that never takes its brief must refuse the spawn: $OUT"
  [ "$(pointer_count)" = 1 ] || fail "the retry must be one pointer only, saw $(pointer_count)"
  grep -Fq "stayed at its idle prompt after its brief was delivered a second time" <<<"$OUT" || fail "the refusal did not name the failure: $OUT"
  sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$CASE_ID.status" | grep -Fq "failed: codex stayed at its idle prompt" || fail "no failed status line recorded"
  pass "a second failure refuses with a failed status after one retry"
}

enter_count() {
  if [ -f "$CASE_DIR/fakestate/keys.log" ]; then
    grep -c -x 'Enter' "$CASE_DIR/fakestate/keys.log" || true
  else
    printf '0'
  fi
}

test_a_startup_dialog_is_never_typed_into() {
  local baseline
  # The spawn's own launch Enter is the baseline every scene shares.
  run_case enter-baseline working
  baseline=$(enter_count)
  run_case modal modal
  [ "$(pointer_count)" = 0 ] || fail "a pointer was typed into a dialog"
  [ "$(enter_count)" = "$baseline" ] || fail "Enter was sent while a startup dialog was showing ($(enter_count) vs launch-only $baseline)"
  pass "an unprovable pane (startup dialog) receives no keys"
}

test_the_sign_in_screen_refuses_the_spawn_without_typing() {
  local baseline
  run_case signin-baseline working
  baseline=$(enter_count)
  run_case signin signin
  [ "$RC" -ne 0 ] || fail "a worker parked on the sign-in screen must refuse the spawn: $OUT"
  grep -Fq "welcome/sign-in screen" <<<"$OUT" || fail "the refusal did not name the sign-in screen: $OUT"
  grep -Fq "spawned $CASE_ID" <<<"$OUT" && fail "the spawn reported success on the sign-in screen: $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a pointer was typed into the sign-in screen"
  [ "$(enter_count)" = "$baseline" ] || fail "Enter was sent to the sign-in screen"
  sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$CASE_ID.status" | grep -Fq "failed: codex is parked on its welcome/sign-in screen" || fail "no failed status line recorded"
  pass "the codex sign-in screen refuses the spawn loudly and receives no keys"
}

test_a_working_session_quoting_the_sign_in_screen_spawns_cleanly() {
  run_case signin-quoted working-quotes-signin
  [ "$RC" -eq 0 ] || fail "a working session whose transcript quotes the sign-in lines must spawn cleanly (rc=$RC): $OUT"
  grep -Fq "welcome/sign-in screen" <<<"$OUT" && fail "a working session was refused as the sign-in screen: $OUT"
  grep -Fq "spawned $CASE_ID" <<<"$OUT" || fail "the spawn did not report success: $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a working session received a pointer"
  pass "a working session that quotes the sign-in lines is not mistaken for the sign-in screen"
}

test_a_launch_that_died_to_a_shell_prompt_is_never_typed_into() {
  run_case shell shell-died
  [ "$(pointer_count)" = 0 ] || fail "a pointer was typed into a bare shell prompt"
  run_case shell-after shell-after-codex
  [ "$(pointer_count)" = 0 ] || fail "a pointer was typed into a shell prompt left below codex's banner"
  pass "a bare shell prompt, with or without codex's banner above it, receives no pointer"
}

test_a_blank_capture_is_inconclusive_and_does_not_block_the_spawn() {
  run_case blank blank
  [ "$RC" -eq 0 ] || fail "a backend that cannot show the pane must not fail the spawn (rc=$RC): $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a pointer was typed with no pane to judge"
  pass "a blank capture leaves the spawn exactly as before"
}

test_a_raw_launch_command_is_not_gated() {
  local id=codex-pickup-raw proj wt fakebin
  CASE_DIR="$TMP_ROOT/raw"
  mkdir -p "$CASE_DIR/fakestate"
  fakebin=$(make_fakebin "$CASE_DIR/fake")
  HOME_DIR="$CASE_DIR/home"; proj="$CASE_DIR/project"; wt="$CASE_DIR/wt"
  fm_test_spawn_home "$HOME_DIR" codex
  fm_test_spawn_brief "$HOME_DIR" "$id"
  fm_git_worktree "$proj" "$wt" wt-raw
  OUT=$(FM_FAKE_CODEX_DIR="$CASE_DIR/fakestate" FM_FAKE_CODEX_SCENE=idle-forever FM_FAKE_CODEX_ID="$id" \
    FM_CODEX_PICKUP_POLLS=12 FM_CODEX_PICKUP_IDLE_POLLS=3 FM_CODEX_POLL_INTERVAL=0 \
    fm_test_run_spawn "$HOME_DIR" "$wt" "$fakebin" "$id" "$proj" --mode no-mistakes --yolo off --harness 'codex --foo')
  RC=$?
  [ "$(pointer_count)" = 0 ] || fail "a raw launch command received a pointer"
  pass "a raw launch command bypasses the pickup gate"
}

test_a_worker_processing_its_brief_is_left_alone_when_the_gate_is_off() {
  run_case off idle-forever FM_CODEX_PICKUP_POLLS=0
  [ "$RC" -eq 0 ] || fail "the gate must be switchable off (rc=$RC): $OUT"
  [ "$(pointer_count)" = 0 ] || fail "a pointer was typed with the gate off"
  pass "FM_CODEX_PICKUP_POLLS=0 turns the gate off"
}

fm_test_run \
  test_a_worker_already_processing_its_brief_is_left_alone \
  test_a_worker_that_finished_its_turn_fast_is_not_mistaken_for_a_dropped_brief \
  test_a_worker_with_a_status_line_is_not_mistaken_for_a_dropped_brief \
  test_a_dropped_brief_is_redelivered_once_and_the_spawn_succeeds \
  test_a_dropped_brief_is_recovered_under_any_codex_placeholder \
  test_a_brief_dropped_twice_refuses_the_spawn_after_exactly_one_retry \
  test_a_startup_dialog_is_never_typed_into \
  test_the_sign_in_screen_refuses_the_spawn_without_typing \
  test_a_working_session_quoting_the_sign_in_screen_spawns_cleanly \
  test_a_launch_that_died_to_a_shell_prompt_is_never_typed_into \
  test_a_blank_capture_is_inconclusive_and_does_not_block_the_spawn \
  test_a_raw_launch_command_is_not_gated \
  test_a_worker_processing_its_brief_is_left_alone_when_the_gate_is_off
