// A tiny OpenAI-compatible model for rv's Pi end-to-end test. No key, no
// network: it listens on 127.0.0.1 and plays a fixed two-turn script.
//
// Turn 1 (no tool result yet): one bash tool call running the command named
// in the user's prompt after "RUN: ". Turn 2 (a tool result is present): plain
// text that quotes the tool result, so the test can see what came back.
//
// Usage: node stub-model.mjs <port-file> <request-log>
// Writes the chosen port to <port-file> once listening; appends one JSON line
// per request to <request-log>.
import { createServer } from "node:http";
import { appendFileSync, writeFileSync } from "node:fs";

const [portFile, requestLog] = process.argv.slice(2);
if (!portFile || !requestLog) {
  console.error("usage: stub-model.mjs <port-file> <request-log>");
  process.exit(2);
}

function textOf(content) {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content.map((part) => (typeof part === "string" ? part : part?.text ?? "")).join("");
  }
  return "";
}

function plan(body) {
  const messages = Array.isArray(body.messages) ? body.messages : [];
  const toolResults = messages.filter((m) => m && m.role === "tool");
  if (toolResults.length > 0) {
    const last = textOf(toolResults[toolResults.length - 1].content);
    return { kind: "text", text: `STUB-DONE tool said: ${last}` };
  }
  const prompt = messages.filter((m) => m && m.role === "user").map((m) => textOf(m.content)).join("\n");
  const match = prompt.match(/RUN: (.+)/);
  if (!match) return { kind: "text", text: "STUB-DONE no command requested" };
  return { kind: "tool", id: "call_rv_e2e_1", name: "bash", args: { command: match[1].trim() } };
}

function chunk(model, delta, finish) {
  return {
    id: "chatcmpl-rv-e2e",
    object: "chat.completion.chunk",
    created: Math.floor(Date.now() / 1000),
    model,
    choices: [{ index: 0, delta, finish_reason: finish ?? null }],
  };
}

function streamReply(res, model, step) {
  res.writeHead(200, {
    "content-type": "text/event-stream",
    "cache-control": "no-cache",
    connection: "close",
  });
  const send = (value) => res.write(`data: ${JSON.stringify(value)}\n\n`);
  send(chunk(model, { role: "assistant", content: "" }));
  if (step.kind === "tool") {
    send(chunk(model, {
      tool_calls: [{ index: 0, id: step.id, type: "function", function: { name: step.name, arguments: "" } }],
    }));
    send(chunk(model, { tool_calls: [{ index: 0, function: { arguments: JSON.stringify(step.args) } }] }));
    send(chunk(model, {}, "tool_calls"));
  } else {
    send(chunk(model, { content: step.text }));
    send(chunk(model, {}, "stop"));
  }
  send({
    id: "chatcmpl-rv-e2e",
    object: "chat.completion.chunk",
    created: Math.floor(Date.now() / 1000),
    model,
    choices: [],
    usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 },
  });
  res.write("data: [DONE]\n\n");
  res.end();
}

function wholeReply(res, model, step) {
  const message =
    step.kind === "tool"
      ? {
          role: "assistant",
          content: null,
          tool_calls: [{ id: step.id, type: "function", function: { name: step.name, arguments: JSON.stringify(step.args) } }],
        }
      : { role: "assistant", content: step.text };
  res.writeHead(200, { "content-type": "application/json", connection: "close" });
  res.end(JSON.stringify({
    id: "chatcmpl-rv-e2e",
    object: "chat.completion",
    created: Math.floor(Date.now() / 1000),
    model,
    choices: [{ index: 0, message, finish_reason: step.kind === "tool" ? "tool_calls" : "stop" }],
    usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 },
  }));
}

const server = createServer((req, res) => {
  let raw = "";
  req.setEncoding("utf8");
  req.on("data", (part) => {
    raw += part;
  });
  req.on("end", () => {
    if (req.method !== "POST" || !req.url.endsWith("/chat/completions")) {
      appendFileSync(requestLog, JSON.stringify({ method: req.method, url: req.url, unexpected: true }) + "\n");
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: `stub serves only POST /chat/completions, not ${req.method} ${req.url}` } }));
      return;
    }
    let body;
    try {
      body = JSON.parse(raw);
    } catch {
      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: { message: "body is not JSON" } }));
      return;
    }
    const step = plan(body);
    appendFileSync(requestLog, JSON.stringify({
      url: req.url,
      stream: body.stream === true,
      tools: Array.isArray(body.tools) ? body.tools.map((t) => t?.function?.name) : [],
      roles: (body.messages ?? []).map((m) => m?.role),
      reply: step,
    }) + "\n");
    const model = typeof body.model === "string" ? body.model : "stub-model";
    if (body.stream === true) streamReply(res, model, step);
    else wholeReply(res, model, step);
  });
});

server.listen(0, "127.0.0.1", () => {
  writeFileSync(portFile, String(server.address().port));
});
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, () => server.close(() => process.exit(0)));
}
