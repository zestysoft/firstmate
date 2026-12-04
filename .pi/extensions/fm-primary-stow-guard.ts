// Pi counterpart of bin/fm-stow-guard.sh: asks a primary to run /stow before
// context compaction loses chat-only rules. Opt-in through config/stow-guard,
// whose parsing stays in the script (`--pi-config`); docs/configuration.md
// "Stow guard" owns the behavior. Inert outside a plain primary checkout, in a
// secondmate home, and in any task worker.
import { spawnSync } from "node:child_process";
import { realpathSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

export type StowGate = { tokens: number | null; percent: number | null; hours: number; last_stow: number };

// A compaction at or past this share of the window is never held: a stuck
// session is worse than a lost note.
export const HARD_LIMIT_PERCENT = 90;
const AGE_REASK_SECONDS = 3600;
const IDLE_WAIT_MS = 100;
const IDLE_WAIT_TRIES = 50;

export const ASK_CONTEXT =
  "fm-stow-guard: context is near auto-compaction. Run the /stow skill now (full pass), then continue the turn you were in.";
export const ASK_AGE = (hours: number): string =>
  `fm-stow-guard: the last /stow is older than ${hours}h. Run the /stow skill now (full pass), then continue the turn you were in.`;
export const ASK_HOLD =
  "fm-stow-guard: compaction is held once so you can stow first. Run the /stow skill now (full pass); compaction proceeds after it.";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");

type Usage = { tokens: number; percent: number | null };

function readUsage(ctx: ExtensionContext): Usage | undefined {
  try {
    const usage = (ctx as unknown as {
      getContextUsage?: () => { tokens?: number | null; contextWindow?: number; percent?: number | null } | undefined;
    }).getContextUsage?.();
    if (!usage || typeof usage.tokens !== "number" || !Number.isFinite(usage.tokens)) return undefined;
    let percent = typeof usage.percent === "number" && Number.isFinite(usage.percent) ? usage.percent : null;
    if (percent === null && typeof usage.contextWindow === "number" && usage.contextWindow > 0) {
      percent = (usage.tokens / usage.contextWindow) * 100;
    }
    return { tokens: usage.tokens, percent };
  } catch { return undefined; }
}

const crossed = (gate: StowGate, usage: Usage): boolean =>
  (gate.tokens !== null && usage.tokens >= gate.tokens) ||
  (gate.percent !== null && usage.percent !== null && usage.percent >= gate.percent);

// Re-arm only after a later reading falls below two-thirds of every line in use.
const rearmed = (gate: StowGate, usage: Usage): boolean =>
  (gate.tokens === null || usage.tokens < (gate.tokens * 2) / 3) &&
  (gate.percent === null || (usage.percent !== null && usage.percent < (gate.percent * 2) / 3));

export function registerStowGuard(pi: ExtensionAPI, options: {
  gate: () => StowGate | undefined;
  owns: (ctx: ExtensionContext) => boolean;
  recordStow?: () => void;
  now?: () => number;
}): void {
  const now = options.now ?? (() => Math.floor(Date.now() / 1000));
  let crossing = false;
  let held = false;
  let stowed = false;
  let lastStow: number | undefined;
  let lastAgeAsk = 0;

  const send = (text: string): void => {
    try {
      void Promise.resolve(pi.sendUserMessage(text, { deliverAs: "followUp" })).catch(() => {});
    } catch { /* A failed ask never blocks the session. */ }
  };
  // Pi refuses a prompt submitted while a manual /compact is still running, so
  // that hold's ask waits until the cancelled compaction has left the session idle.
  const sendWhenIdle = (ctx: ExtensionContext, text: string, tries = IDLE_WAIT_TRIES): void => {
    setTimeout(() => {
      let idle = true;
      try { idle = ctx.isIdle(); } catch { /* Unknown state: just ask. */ }
      if (idle || tries <= 0) send(text);
      else sendWhenIdle(ctx, text, tries - 1);
    }, IDLE_WAIT_MS);
  };
  const active = (ctx: ExtensionContext): StowGate | undefined => {
    try { return options.owns(ctx) ? options.gate() : undefined; } catch { return undefined; }
  };
  // Entering a crossing forgets any earlier stow: only a stow made after the
  // line was crossed counts for that crossing.
  const enter = (): boolean => {
    if (crossing) return false;
    crossing = true;
    stowed = false;
    return true;
  };
  const noteStow = (ctx: ExtensionContext): void => {
    const gate = active(ctx);
    if (!gate) return;
    lastStow = now();
    try { options.recordStow?.(); } catch { /* The in-session clock still moves. */ }
    const usage = readUsage(ctx);
    if (usage && crossed(gate, usage)) {
      enter();
      stowed = true;
    }
  };

  pi.on("session_start", (_event, ctx) => {
    crossing = held = stowed = false;
    lastAgeAsk = 0;
    lastStow = active(ctx)?.last_stow;
  });
  pi.on("input", (event, ctx) => {
    if (/^\/skill:stow(\s|$)/.test(event.text.trim())) noteStow(ctx);
  });
  pi.on("tool_call", (event, ctx) => {
    const path = (event.input as { path?: unknown } | undefined)?.path;
    if (event.toolName === "read" && typeof path === "string" && /(^|[/\\])stow[/\\]SKILL\.md$/.test(path)) noteStow(ctx);
  });
  pi.on("agent_settled", (_event, ctx) => {
    const gate = active(ctx);
    if (!gate) return;
    const usage = readUsage(ctx);
    if (usage && rearmed(gate, usage)) { crossing = held = false; }
    if (usage && crossed(gate, usage) && enter()) {
      send(ASK_CONTEXT);
      return;
    }
    const t = now();
    if (lastStow !== undefined && t - lastStow >= gate.hours * 3600 && t - lastAgeAsk >= AGE_REASK_SECONDS) {
      lastAgeAsk = t;
      send(ASK_AGE(gate.hours));
    }
  });
  pi.on("session_before_compact", (event, ctx) => {
    const gate = active(ctx);
    if (!gate || held) return;
    const usage = readUsage(ctx);
    if (!usage || !crossed(gate, usage)) return;
    if (usage.percent === null || usage.percent >= HARD_LIMIT_PERCENT) return;
    enter();
    if (stowed) return;
    held = true;
    if (event.reason === "manual") sendWhenIdle(ctx, ASK_HOLD);
    else send(ASK_HOLD);
    return { cancel: true };
  });
}

const runGuard = (mode: "--pi-config" | "--pi-stow") =>
  spawnSync(join(root, "bin/fm-stow-guard.sh"), [mode], {
    encoding: "utf8", timeout: 5000, input: "", env: process.env,
  });

function readGate(): StowGate | undefined {
  const result = runGuard("--pi-config");
  if (result.status !== 0 || !result.stdout.trim()) return undefined;
  try {
    const parsed = JSON.parse(result.stdout) as StowGate;
    return typeof parsed.hours === "number" && typeof parsed.last_stow === "number" ? parsed : undefined;
  } catch { return undefined; }
}

function ownsPrimary(ctx: ExtensionContext): boolean {
  try {
    const env = process.env;
    if (env.FM_TASK_ID || env.FM_TASK_INBOX || env.FM_SUPERVISION_ACTOR) return false;
    const home = env.FM_HOME || env.FM_ROOT_OVERRIDE || root;
    return realpathSync(ctx.cwd) === realpathSync(root) && realpathSync(home) === realpathSync(root);
  } catch { return false; }
}

export default function (pi: ExtensionAPI): void {
  // The script re-reads config/stow-guard and the scope each session start, so
  // removing the file or entering a secondmate home turns the guard off.
  let gate: StowGate | undefined;
  pi.on("session_start", () => { gate = readGate(); });
  registerStowGuard(pi, { owns: ownsPrimary, gate: () => gate, recordStow: () => { runGuard("--pi-stow"); } });
}
