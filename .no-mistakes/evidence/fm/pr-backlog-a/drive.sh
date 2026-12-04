#!/usr/bin/env bash
# Live drive of bin/fm-waiting-on-you.sh, bin/fm-fleet-snapshot.sh --captain-calls,
# and bin/fm-captain-hold.sh hold against a disposable primary-shaped home.
set -u
W=$1
H=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
trap 'rm -rf "$H"' EXIT
mkdir -p "$H/bin" "$H/state" "$H/data" "$H/config"
git init -q "$H"; git -C "$H" commit -q --allow-empty -m init
: > "$H/AGENTS.md"
printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\ndone_keep = 10\n' > "$H/.tasks.toml"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$H/data/backlog.md"
env_run() { env -u NO_MISTAKES_GATE FM_ROOT_OVERRIDE="$H" FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" "$@"; }
cap() { env -u NO_MISTAKES_GATE FM_HOME="$H" FM_STATE_OVERRIDE="$H/state" FM_DATA_OVERRIDE="$H/data" FM_CONFIG_OVERRIDE="$H/config" "$W/bin/fm-captain-hold.sh" "$@"; }
step() { echo; echo "\$ $*"; }

echo "=== Scenario A: present backlog, no holds ==="
step fm-waiting-on-you.sh; env_run "$W/bin/fm-waiting-on-you.sh"
step fm-fleet-snapshot.sh --captain-calls; env_run "$W/bin/fm-fleet-snapshot.sh" --captain-calls; echo "exit=$?"

echo; echo "=== Scenario B: multiline --class is refused and writes nothing ==="
cp "$H/data/backlog.md" "$H/before.md"
step "fm-captain-hold.sh hold sample-multi --class \$'design-pick\\nbogus-extra' --reason 'captain must decide'"
cap hold sample-multi --title "Multi" --class "$(printf 'design-pick\nbogus-extra')" --reason "captain must decide" --repo sample; echo "exit=$?"
step "fm-captain-hold.sh hold sample-cr --class \$'design-pick\\r'"
cap hold sample-cr --title "CR" --class "$(printf 'design-pick\r')" --reason "captain must decide" --repo sample; echo "exit=$?"
step "fm-captain-hold.sh hold sample-lead --class \$'bogus\\ndesign-pick'"
cap hold sample-lead --title "Lead" --class "$(printf 'bogus\ndesign-pick')" --reason "captain must decide" --repo sample; echo "exit=$?"
step "diff backlog before/after refused holds"; diff "$H/before.md" "$H/data/backlog.md" && echo "backlog unchanged"
step "grep for any sample-multi/sample-cr/sample-lead or bogus-extra in data/"; grep -rn 'sample-multi\|sample-cr\|sample-lead\|bogus' "$H/data" || echo "(none)"
step fm-waiting-on-you.sh; env_run "$W/bin/fm-waiting-on-you.sh"

echo; echo "=== Scenario C: a valid single-line class still records ==="
step "fm-captain-hold.sh hold sample-pick --class design-pick"
cap hold sample-pick --title "Pick the start state" --class design-pick --reason "captain must decide" --repo sample >/dev/null; echo "exit=$?"
grep -n 'Captain hold class' "$H/data/backlog.md"
step fm-waiting-on-you.sh; env_run "$W/bin/fm-waiting-on-you.sh"

echo; echo "=== Scenario D: missing backlog shows unknown, not 0 ==="
mv "$H/data/backlog.md" "$H/backlog.saved"
step fm-fleet-snapshot.sh --captain-calls; env_run "$W/bin/fm-fleet-snapshot.sh" --captain-calls; echo "exit=$?"
step fm-waiting-on-you.sh; env_run "$W/bin/fm-waiting-on-you.sh"; echo "exit=$?"
step "fm-waiting-on-you.sh --claude"; env_run "$W/bin/fm-waiting-on-you.sh" --claude; echo; echo "exit=$?"

echo; echo "=== Scenario E: dangling backlog symlink shows unknown, not 0 ==="
ln -s "$H/does-not-exist.md" "$H/data/backlog.md"
ls -l "$H/data/backlog.md" | sed "s#$H#<lab>#g"
step fm-fleet-snapshot.sh --captain-calls; env_run "$W/bin/fm-fleet-snapshot.sh" --captain-calls; echo "exit=$?"
step fm-waiting-on-you.sh; env_run "$W/bin/fm-waiting-on-you.sh"; echo "exit=$?"

echo; echo "=== Scenario F: restoring the backlog restores the count ==="
rm "$H/data/backlog.md"; mv "$H/backlog.saved" "$H/data/backlog.md"
step fm-waiting-on-you.sh; env_run "$W/bin/fm-waiting-on-you.sh"
