#!/usr/bin/env bash
# Behavior tests for the opt-in Pi stow guard: the --pi-config gate read of
# bin/fm-stow-guard.sh and the extension's ask, hold-once, and scope rules.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GUARD="$ROOT/bin/fm-stow-guard.sh"
TMP_ROOT=$(fm_test_tmproot fm-pi-stow-guard)
PRIMARY="$TMP_ROOT/primary"
mkdir -p "$PRIMARY/bin" "$PRIMARY/state" "$PRIMARY/config"
printf '# fixture\n' > "$PRIMARY/AGENTS.md"
git -C "$PRIMARY" init -q

pi_config() {  # <config-body|-> [env...]
  local body=$1
  shift
  rm -f "$PRIMARY/config/stow-guard"
  [ "$body" = - ] || printf '%b' "$body" > "$PRIMARY/config/stow-guard"
  env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STOW_GUARD_NOW=1000 "$@" "$GUARD" --pi-config </dev/null 2>&1
}
pi_stow() {  # <now>
  env FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$PRIMARY" FM_STOW_GUARD_NOW="$1" "$GUARD" --pi-stow </dev/null 2>&1
}

out=$(pi_config -)
[ -z "$out" ] || fail "absent config must print nothing, got: $out"
pass "absent config/stow-guard leaves the Pi gate off"

out=$(pi_config '# c\n\n')
[ "$(jq -c . <<<"$out")" = '{"tokens":300000,"percent":null,"hours":24,"last_stow":1000}' ] || fail "defaults wrong: $out"
pass "an empty opt-in file yields the Claude guard's defaults"

out=$(pi_config 'tokens=5000\nhours=3\npercent=70\n')
[ "$(jq -c . <<<"$out")" = '{"tokens":5000,"percent":70,"hours":3,"last_stow":1000}' ] || fail "full config wrong: $out"
pass "tokens, hours, and percent lines are read by the shared parser"

out=$(pi_config 'percent=60\n')
[ "$(jq -c . <<<"$out")" = '{"tokens":null,"percent":60,"hours":24,"last_stow":1000}' ] || fail "percent-only wrong: $out"
pass "a percent-only file drops the default token line"

out=$(pi_config 'percent=100\ntokens=0\nhours=x\n')
[ "$(jq -c . <<<"$out")" = '{"tokens":300000,"percent":null,"hours":24,"last_stow":1000}' ] || fail "unusable values wrong: $out"
pass "unusable percent, tokens, and hours keep their defaults"

rm -f "$PRIMARY/state/.stow-guard.json"
out=$(pi_config 'hours=2\n')
[ "$(jq -c .last_stow <<<"$out")" = 1000 ] || fail "first opt-in read must start the clock at now: $out"
printf '{"last_stow":500,"asked":7,"fired":{"s1":true}}\n' > "$PRIMARY/state/.stow-guard.json"
out=$(pi_config 'hours=2\n')
[ "$(jq -c .last_stow <<<"$out")" = 500 ] || fail "a stored Claude last_stow must carry into Pi: $out"
pass "the Pi age clock reads the Claude guard's stored last_stow across sessions"

pi_stow 4000 >/dev/null
[ "$(jq -c . "$PRIMARY/state/.stow-guard.json")" = '{"last_stow":4000,"asked":7,"fired":{"s1":true}}' ] \
  || fail "--pi-stow must set last_stow and keep the rest: $(cat "$PRIMARY/state/.stow-guard.json")"
out=$(pi_config 'hours=2\n')
[ "$(jq -c .last_stow <<<"$out")" = 4000 ] || fail "a later session must see the Pi stow: $out"
pass "a Pi stow is recorded in the shared state and seen by the next session"

printf 'secondmate-1\n' > "$PRIMARY/.fm-secondmate-home"
out=$(pi_config 'tokens=5000\n')
[ -z "$out" ] || fail "secondmate home must stay silent, got: $out"
rm -f "$PRIMARY/.fm-secondmate-home"
pass "a marked secondmate home stays silent"

out=$(pi_config 'tokens=5000\n' FM_TASK_ID=t1)
[ -z "$out" ] || fail "task worker must stay silent, got: $out"
pass "a task worker environment stays silent"

if ! results=$(cd "$ROOT" && NODE_NO_WARNINGS=1 node --input-type=module-typescript <<'TS'
import assert from "node:assert/strict";
import { registerStowGuard, ASK_CONTEXT, ASK_HOLD, ASK_AGE } from "./.pi/extensions/fm-primary-stow-guard.ts";

function harness(gate: any, owns = true) {
  const handlers = new Map<string, Function>();
  const sent: string[] = [];
  const pi: any = {
    on: (name: string, fn: Function) => handlers.set(name, fn),
    sendUserMessage: async (text: string) => { sent.push(text); },
  };
  let clock = 1_000_000;
  let recorded = 0;
  registerStowGuard(pi, { gate: () => gate, owns: () => owns, now: () => clock, recordStow: () => { recorded++; } });
  let usage: any = { tokens: 100, contextWindow: 10000, percent: 1 };
  const ctx: any = { cwd: "/x", getContextUsage: () => usage };
  const use = (tokens: number) => { usage = { tokens, contextWindow: 10000, percent: tokens / 100 }; };
  const fire = (name: string, event: any = {}) => handlers.get(name)!(event, ctx);
  fire("session_start");
  return { sent, use, fire, tick: (s: number) => { clock += s; }, setUsage: (u: any) => { usage = u; }, recorded: () => recorded };
}
const check = (name: string, body: () => void) => { body(); console.log(`pass\t${name}`); };
const gate = { tokens: 5000, percent: null, hours: 24, last_stow: 1_000_000 };

check("asks once per crossing and re-arms below two-thirds", () => {
  const h = harness(gate);
  h.use(4000); h.fire("agent_settled"); assert.equal(h.sent.length, 0);
  h.use(5000); h.fire("agent_settled"); h.fire("agent_settled");
  assert.deepEqual(h.sent, [ASK_CONTEXT]);
  h.use(3500); h.fire("agent_settled"); h.use(5200); h.fire("agent_settled");
  assert.equal(h.sent.length, 1, "3500 is above two-thirds of 5000, so no re-arm");
  h.use(3000); h.fire("agent_settled"); h.use(5200); h.fire("agent_settled");
  assert.equal(h.sent.length, 2);
});

check("percent-of-window line triggers on a small window", () => {
  const h = harness({ tokens: null, percent: 60, hours: 24, last_stow: 1_000_000 });
  h.use(5900); h.fire("agent_settled"); assert.equal(h.sent.length, 0);
  h.use(6000); h.fire("agent_settled"); assert.deepEqual(h.sent, [ASK_CONTEXT]);
});

check("compaction is held once, then allowed", () => {
  const h = harness(gate);
  h.use(5500);
  assert.deepEqual(h.fire("session_before_compact"), { cancel: true });
  assert.deepEqual(h.sent, [ASK_HOLD]);
  assert.equal(h.fire("session_before_compact"), undefined, "never held twice");
});

check("compaction is not held after a stow ran in the crossing", () => {
  const h = harness(gate);
  h.use(5500); h.fire("agent_settled");
  h.fire("tool_call", { toolName: "read", input: { path: "/home/.agents/skills/stow/SKILL.md" } });
  assert.equal(h.fire("session_before_compact"), undefined);
  const g = harness(gate);
  g.use(5500); g.fire("input", { text: "/skill:stow" });
  assert.equal(g.fire("session_before_compact"), undefined);
});

check("compaction is never held at the hard limit or below the line", () => {
  const h = harness(gate);
  h.use(9500); assert.equal(h.fire("session_before_compact"), undefined);
  const g = harness(gate);
  g.use(1000); assert.equal(g.fire("session_before_compact"), undefined);
  const u = harness(gate);
  u.setUsage({ tokens: null, contextWindow: 10000, percent: null });
  assert.equal(u.fire("session_before_compact"), undefined, "unknown usage never holds");
  const w = harness(gate);
  w.setUsage({ tokens: 5500 });
  assert.equal(w.fire("session_before_compact"), undefined, "an unknown window never holds");
});

check("a stow before the crossing still gets the ask and the hold", () => {
  const h = harness({ tokens: null, percent: 60, hours: 24, last_stow: 1_000_000 });
  h.use(5000); h.fire("input", { text: "/skill:stow" }); h.fire("agent_settled");
  assert.equal(h.sent.length, 0);
  h.use(6000); h.fire("agent_settled");
  assert.deepEqual(h.sent, [ASK_CONTEXT], "a stow at 50% must not skip the 60% ask");
  assert.deepEqual(h.fire("session_before_compact"), { cancel: true });
  assert.deepEqual(h.sent, [ASK_CONTEXT, ASK_HOLD]);
});

check("a stow records the shared age clock", () => {
  const h = harness(gate);
  h.fire("input", { text: "/skill:stow" });
  assert.equal(h.recorded(), 1);
  const u = harness(gate, false);
  u.fire("input", { text: "/skill:stow" });
  assert.equal(u.recorded(), 0, "an unowned session records nothing");
});

check("a new crossing after compaction can hold again", () => {
  const h = harness(gate);
  h.use(5500); h.fire("session_before_compact");
  h.use(1000); h.fire("agent_settled");
  h.use(5500); assert.deepEqual(h.fire("session_before_compact"), { cancel: true });
});

check("an unowned session is silent", () => {
  const h = harness(gate, false);
  h.use(9000); h.fire("agent_settled");
  assert.equal(h.fire("session_before_compact"), undefined);
  assert.equal(h.sent.length, 0);
});

check("age ask fires after the hour line and not again within an hour", () => {
  const h = harness({ tokens: 5000, percent: null, hours: 1, last_stow: 1_000_000 });
  h.tick(3599); h.fire("agent_settled"); assert.equal(h.sent.length, 0);
  h.tick(1); h.fire("agent_settled"); assert.deepEqual(h.sent, [ASK_AGE(1)]);
  h.tick(60); h.fire("agent_settled"); assert.equal(h.sent.length, 1);
});

check("a restarted session asks from the stored stow age", () => {
  const h = harness({ tokens: 5000, percent: null, hours: 1, last_stow: 1_000_000 - 7200 });
  h.fire("agent_settled");
  assert.deepEqual(h.sent, [ASK_AGE(1)], "the age clock does not restart with the session");
});

{
  // Pi 1.5.2 refuses (and only logs) a prompt submitted while a manual /compact
  // is still in progress; the held compaction must still deliver its stow ask.
  const handlers = new Map<string, Function>();
  const sent: string[] = [];
  let compacting = true;
  const pi: any = {
    on: (name: string, fn: Function) => handlers.set(name, fn),
    sendUserMessage: (text: string) => { if (!compacting) sent.push(text); },
  };
  registerStowGuard(pi, { gate: () => gate, owns: () => true, now: () => 1_000_000 });
  const ctx: any = {
    cwd: "/x", isIdle: () => !compacting,
    getContextUsage: () => ({ tokens: 5500, contextWindow: 10000, percent: 55 }),
  };
  handlers.get("session_start")!({}, ctx);
  assert.deepEqual(handlers.get("session_before_compact")!({ reason: "manual" }, ctx), { cancel: true });
  await new Promise((r) => setTimeout(r, 250));
  compacting = false;
  await new Promise((r) => setTimeout(r, 500));
  assert.deepEqual(sent, [ASK_HOLD], "the hold ask is delivered after the manual compaction ends");
  console.log("pass\ta manual compaction hold still delivers its ask after the compaction ends");
}
TS
); then
  fail "stow guard extension assertions failed"
fi
while IFS=$'\t' read -r status name; do
  [ "$status" = pass ] && pass "$name"
done <<<"$results"
