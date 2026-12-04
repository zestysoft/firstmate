#!/usr/bin/env bash
# Live drive of bin/fm-merge-local.sh against a disposable lab FM_HOME.
set -u
REPO=$1
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$REPO/bin/fm-lab-home.sh" create "$LAB" >/dev/null
trap 'rm -rf "$LAB"' EXIT
export GIT_AUTHOR_NAME=fmtest GIT_AUTHOR_EMAIL=fmtest@example.invalid GIT_COMMITTER_NAME=fmtest GIT_COMMITTER_EMAIL=fmtest@example.invalid
NOW=$(date +%s)
setup() { # <name> <x-commit-epoch>
  C="$LAB/cases/$1"; P="$C/project"; W="$C/worker"; mkdir -p "$C"
  git init -q -b main "$P"; echo base > "$P/README"; git -C "$P" add README; git -C "$P" commit -q -m base
  git init -q --bare "$C/origin.git"; git -C "$P" remote add origin "$C/origin.git"; git -C "$P" push -q origin main
  git -C "$P" worktree add -q -b "fm/$1" "$W"
  BASE=$(git -C "$P" rev-parse HEAD)
  echo "approved X" > "$W/approved.txt"; git -C "$W" add approved.txt
  GIT_COMMITTER_DATE="@$2" git -C "$W" commit -q -m X; X=$(git -C "$W" rev-parse HEAD)
  printf 'kind=ship\nmode=local-only\nbranch=fm/%s\nproject=%s\nworktree=%s\nspawn_gen=lab-1\n' "$1" "$P" "$W" > "$LAB/state/$1.meta"
}
land() { # <id>
  local rc=0 before after
  before=$(shasum "$LAB/state/$1.meta" | cut -c1-12)
  echo "\$ FM_HOME=\$LAB bin/fm-merge-local.sh $1"
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
    FM_HOME="$LAB" "$REPO/bin/fm-merge-local.sh" "$1" 2>&1 | sed 's/^/  | /'; rc=${PIPESTATUS[0]}
  after=$(shasum "$LAB/state/$1.meta" | cut -c1-12)
  echo "  exit=$rc  main=$(git -C "$P" rev-parse --short HEAD) (base=${BASE:0:7} X=${X:0:7})  meta-changed=$([ "$before" = "$after" ] && echo no || echo yes)"
  echo "  meta local_done_*: $(grep '^local_done_' "$LAB/state/$1.meta" | tr '\n' ' ')"
}
echo "== S1: incident shape - local-only record with no local_done_head=, stamped done line, clean branch =="
setup incident-shape $((NOW-120))
printf 'working [at=%s]: building\ndone [at=%s]: ready in branch fm/incident-shape\n' $((NOW-300)) $((NOW-60)) > "$LAB/state/incident-shape.status"
land incident-shape
echo; echo "== S2: legacy pre-release record (done stamped 2026-05-28, before pinned-head field existed) =="
setup legacy-old 1779999000
printf 'done [at=1780000000]: ready in branch fm/legacy-old\n' > "$LAB/state/legacy-old.status"
land legacy-old
echo; echo "== S3 adversarial: reported X, then worker committed Y on the branch before approval =="
setup late-commit $((NOW-120))
printf 'done [at=%s]: ready in branch fm/late-commit\n' $((NOW-60)) > "$LAB/state/late-commit.status"
GIT_COMMITTER_DATE="@$NOW" git -C "$W" commit -q --allow-empty -m Y
land late-commit
echo; echo "== S4 adversarial: gate-refused report (worker reported a detached-HEAD commit) =="
setup gate-refused $((NOW-120))
git -C "$W" checkout -q --detach; GIT_COMMITTER_DATE="@$((NOW-90))" git -C "$W" commit -q --allow-empty -m Y
printf 'done [at=%s]: ready in branch fm/gate-refused\n' $((NOW-60)) > "$LAB/state/gate-refused.status"
land gate-refused
echo; echo "== S5 adversarial: unstamped done / non-done status =="
setup unstamped $((NOW-120))
printf 'done: ready in branch fm/unstamped\n' > "$LAB/state/unstamped.status"
land unstamped
setup not-done $((NOW-120))
printf 'working [at=%s]: busy\n' "$NOW" > "$LAB/state/not-done.status"
land not-done
echo; echo "== S6: current pinned shape still lands via its recorded head =="
setup pinned $((NOW-120))
printf 'done [at=%s]: ready in branch fm/pinned\n' $((NOW-60)) > "$LAB/state/pinned.status"
( . "$REPO/bin/fm-dod-lib.sh"; FM_HOME="$LAB" fm_dod_accept_ship_done ship local-only "$W" "$P" "done [at=$((NOW-60))]: ready in branch fm/pinned" "$LAB/state" pinned "$LAB/state/pinned.meta" ) && echo "  readiness gate pinned: $(grep '^local_done_' "$LAB/state/pinned.meta" | tr '\n' ' ')"
land pinned
