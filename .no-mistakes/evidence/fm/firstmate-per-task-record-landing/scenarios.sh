#!/usr/bin/env bash
# Drives bin/fm-local-record-replay.py against disposable git fixtures.
# Usage: scenarios.sh REPLAY_SCRIPT
set -u
R=$1; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
NC="$T/none.json"   # absent config -> default records (HANDOFF.md, orchestrator/tasks.json)
run() { local d=$1 b=$2 l=$3 m=${4:-}; out=$(python3 "$R" "$d" t1 "$b" "$l" "$NC" $m 2>&1); rc=$?; printf '  [%s] exit=%s %s\n' "${m:-land}" "$rc" "$(printf '%s' "$out" | head -c 300 | tr '\n' ' ')"; }
g() { git -C "$d" "$@"; }
mk() { d="$T/$1"; git init -q -b main "$d"; g config user.email t@t; g config user.name t
  mkdir -p "$d/orchestrator/tasks"; printf '{"id":"old"}\n' > "$d/orchestrator/tasks/old.json"
  printf '# h\n' > "$d/HANDOFF.md"; printf '{"tasks":[{"id":"old"}]}\n' > "$d/orchestrator/tasks.json"
  g add -A; g commit -qm base
  g checkout -qb fm/t1; printf '{"id":"t1"}\n' > "$d/orchestrator/tasks/t1.json"; printf 'entry t1\n' >> "$d/HANDOFF.md"
  g add -A; g commit -qm work; g checkout -q main; }

echo "S1 per-task project: line dropped untouched tasks.json, carries t1.json + handover byte-identical"
mk s1; g checkout -q fm/t1 -- orchestrator/tasks/t1.json HANDOFF.md; g rm -q orchestrator/tasks.json; g commit -qm 'one file per task'
for m in --contained --file-proof --validate-records; do run "$d" fm/t1 main $m; done

echo "S2 per-task project: line has t1.json byte-identical but not the handover entry -> landing replays the handover"
mk s2; g checkout -q fm/t1 -- orchestrator/tasks/t1.json; g rm -q orchestrator/tasks.json; g commit -qm 'one file per task'
run "$d" fm/t1 main; [ $rc = 0 ] && { echo "  landing tree HANDOFF.md:"; git -C "$d" show "$out:HANDOFF.md" | sed 's/^/    /'; echo "  landing tree has tasks.json? $(git -C "$d" ls-tree --name-only -r "$out" | grep -c '^orchestrator/tasks.json$')"; }

echo "S3 ADVERSARIAL per-task file on line differs from branch bytes"
mk s3; printf '{"id":"t1","x":1}\n' > "$d/orchestrator/tasks/t1.json"; g checkout -q fm/t1 -- HANDOFF.md; g rm -q orchestrator/tasks.json; g add -A; g commit -qm diverge
for m in "" --contained --file-proof; do run "$d" fm/t1 main $m; done

echo "S4 ADVERSARIAL per-task file missing on line (line deleted/never got it)"
mk s4; g checkout -q fm/t1 -- HANDOFF.md; g rm -q orchestrator/tasks.json; g commit -qm drop
for m in "" --contained --file-proof; do run "$d" fm/t1 main $m; done

echo "S5 ADVERSARIAL branch edits the index the line dropped"
mk s5; g checkout -q fm/t1 -- orchestrator/tasks/t1.json HANDOFF.md; g rm -q orchestrator/tasks.json; g commit -qm drop
g checkout -q fm/t1; printf '{"tasks":[{"id":"old"},{"id":"t1"}]}\n' > "$d/orchestrator/tasks.json"; g commit -qam 'edit index'; g checkout -q main
for m in "" --contained --file-proof; do run "$d" fm/t1 main $m; done

echo "S6 ADVERSARIAL branch deletes the index the line also dropped"
mk s6; g checkout -q fm/t1 -- orchestrator/tasks/t1.json HANDOFF.md; g rm -q orchestrator/tasks.json; g commit -qm drop
g checkout -q fm/t1; g rm -q orchestrator/tasks.json; g commit -qm 'rm index'; g checkout -q main
for m in "" --contained --file-proof; do run "$d" fm/t1 main $m; done

echo "S7 monolithic index still used: branch adds its entry, line moved on (other task entry added)"
d="$T/s7"; git init -q -b main "$d"; g config user.email t@t; g config user.name t; mkdir -p "$d/orchestrator"
printf '# h\n' > "$d/HANDOFF.md"; printf '{"tasks":[{"id":"old"}]}\n' > "$d/orchestrator/tasks.json"; g add -A; g commit -qm base
g checkout -qb fm/t1; printf 'code\n' > "$d/f.txt"; printf '{"tasks":[{"id":"old"},{"id":"t1"}]}\n' > "$d/orchestrator/tasks.json"; printf 'entry t1\n' >> "$d/HANDOFF.md"; g add -A; g commit -qm work
g checkout -q main; g checkout -q fm/t1 -- f.txt; printf '{"tasks":[{"id":"old"},{"id":"t2"}]}\n' > "$d/orchestrator/tasks.json"; g add -A; g commit -qm other
run "$d" fm/t1 main; [ $rc = 0 ] && { echo "  landing tree tasks.json:"; git -C "$d" show "$out:orchestrator/tasks.json" | sed 's/^/    /'; }

echo "S8 ADVERSARIAL monolithic: line still has index, branch loses another entry"
d="$T/s8"; git init -q -b main "$d"; g config user.email t@t; g config user.name t; mkdir -p "$d/orchestrator"
printf '# h\n' > "$d/HANDOFF.md"; printf '{"tasks":[{"id":"old"},{"id":"keep"}]}\n' > "$d/orchestrator/tasks.json"; g add -A; g commit -qm base
g checkout -qb fm/t1; printf '{"tasks":[{"id":"old"},{"id":"t1"}]}\n' > "$d/orchestrator/tasks.json"; g commit -qam work; g checkout -q main; printf 'x\n' > "$d/y"; g add -A; g commit -qm other
for m in "" --validate-records; do run "$d" fm/t1 main $m; done
