import http from "node:http";
import fs from "node:fs";
const [,, port, tokFile, logFile] = process.argv;
http.createServer((req, res) => {
  let body = "";
  req.on("data", c => body += c);
  req.on("end", () => {
    let j = {}; try { j = JSON.parse(body); } catch {}
    const msgs = j.messages || [];
    const users = msgs.filter(m => m.role === "user");
    const last = users.length ? users[users.length - 1] : null;
    const text = last ? (typeof last.content === "string" ? last.content : (last.content || []).map(p => p.text || "").join("")) : "";
    const tokens = Number(fs.readFileSync(tokFile, "utf8").trim() || "100");
    const isSummary = /summar/i.test(JSON.stringify(msgs.slice(0,1))) || /checkpoint|summar/i.test(text.slice(0,400));
    fs.appendFileSync(logFile, JSON.stringify({ tokens, lastUser: text.slice(0, 160), nmsgs: msgs.length, summaryReq: isSummary }) + "\n");
    res.writeHead(200, { "content-type": "text/event-stream" });
    const id = "c" + Date.now();
    const chunk = d => res.write("data: " + JSON.stringify({ id, object: "chat.completion.chunk", created: 1, model: "fake", ...d }) + "\n\n");
    chunk({ choices: [{ index: 0, delta: { role: "assistant", content: isSummary ? "## Summary\nfake summary" : "ok" }, finish_reason: null }] });
    chunk({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
    chunk({ choices: [], usage: { prompt_tokens: tokens, completion_tokens: 1, total_tokens: tokens + 1 } });
    res.write("data: [DONE]\n\n"); res.end();
  });
}).listen(Number(port), "127.0.0.1");
