import { spawn } from "node:child_process";
import fs from "node:fs";
const [,, cwd, lab, stepsJson, ...extra] = process.argv;
const steps = JSON.parse(stepsJson);
const env = { ...process.env, PI_CODING_AGENT_DIR: lab + "/agent", PI_CODING_AGENT_SESSION_DIR: lab + "/sessions", PI_OFFLINE: "1" };
for (const k of ["FM_HOME","FM_ROOT_OVERRIDE","FM_STATE_OVERRIDE","FM_CONFIG_OVERRIDE","FM_DATA_OVERRIDE","FM_PROJECTS_OVERRIDE","FM_TASK_ID","FM_TASK_INBOX","FM_SUPERVISION_ACTOR","NO_MISTAKES_GATE","FM_GATE_REFUSE_BYPASS","TMUX"]) delete env[k];
const p = spawn("pi", ["--mode","rpc","--approve","--no-extensions","-e", cwd + "/.pi/extensions/fm-primary-stow-guard.ts", "--skill", cwd + "/.agents/skills/stow", "--no-context-files", "--model","fakelocal/fake-small", ...extra], { cwd, env, stdio: ["pipe","pipe","pipe"] });
let last = Date.now(); let buf = "";
const log = (s) => console.log(s);
p.stdout.on("data", d => { buf += d; let i; while ((i = buf.indexOf("\n")) >= 0) { const line = buf.slice(0,i); buf = buf.slice(i+1); last = Date.now();
  let e; try { e = JSON.parse(line); } catch { log("RAW " + line.slice(0,200)); continue; }
  if (e.type === "response") log("RESPONSE " + JSON.stringify(e).slice(0,300));
  else if (/compaction|extension_error|error/.test(e.type)) log("EVENT " + JSON.stringify(e).slice(0,300));
  else if (e.type === "message_end" && e.message?.role === "user") log("USER_MSG " + JSON.stringify(e.message.content).slice(0,200));
}});
p.stderr.on("data", d => log("STDERR " + String(d).slice(0,300)));
const quiet = async (ms=2500) => { await new Promise(r => setTimeout(r, 300)); while (Date.now() - last < ms) await new Promise(r => setTimeout(r, 200)); };
const send = o => p.stdin.write(JSON.stringify(o) + "\n");
await quiet(1500);
for (const s of steps) {
  if (s.tokens !== undefined) { fs.writeFileSync(lab + "/tokens", String(s.tokens)); log(`-- set reported prompt tokens = ${s.tokens}`); }
  if (s.prompt) { log(`-- prompt: ${s.prompt}`); send({ type: "prompt", message: s.prompt }); }
  if (s.compact) { log(`-- compact`); send({ type: "compact" }); }
  if (s.state) send({ type: "get_state" });
  await quiet();
}
p.kill(); 
