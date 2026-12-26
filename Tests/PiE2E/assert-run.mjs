// Checks one Pi JSON-mode run of rv's end-to-end test.
// Usage: node assert-run.mjs <case> <events.jsonl> <hook.log> <requests.log> <expected-command> [marker]
//   case blocked   rv was asked, said deny, the bash call never ran, Pi got rv's reason
//   case allowed   rv was asked, said allow, the bash call ran and its output reached the model
//   case rv-missing  rv could not be started, the bash call was blocked anyway (fail closed)
import { readFileSync, existsSync } from "node:fs";

const [kind, eventsPath, hookLog, requestLog, command, marker] = process.argv.slice(2);
const failures = [];
const expect = (ok, what) => {
  if (!ok) failures.push(what);
};

function jsonl(path) {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8")
    .split("\n")
    .map((line) => line.replace(/\r$/, ""))
    .filter((line) => line.length > 0)
    .map((line) => {
      try {
        return JSON.parse(line);
      } catch {
        failures.push(`not JSON in ${path}: ${line.slice(0, 120)}`);
        return {};
      }
    });
}

const text = (content) =>
  Array.isArray(content) ? content.map((part) => (part && part.type === "text" ? part.text : "")).join("") : String(content ?? "");

const events = jsonl(eventsPath);
const hooks = jsonl(hookLog);
const requests = jsonl(requestLog);

expect(events[0]?.type === "session", "the first JSON record is the session header");
const settled = events.filter((e) => e.type === "agent_settled");
expect(settled.length === 1 && settled[0].aborted === false, "the run settles once, not aborted");

const starts = events.filter((e) => e.type === "tool_execution_start" && e.toolName === "bash");
const ends = events.filter((e) => e.type === "tool_execution_end" && e.toolName === "bash");
expect(starts.length === 1 && starts[0].args?.command === command, `the model asked for exactly one bash call: ${command}`);
expect(ends.length === 1, "exactly one bash call finished");
const end = ends[0] ?? {};
const output = text(end.result?.content);

const asked = hooks.filter((h) => h.payload?.toolName === "bash" && h.payload?.input?.command === command);
const finalText = text(
  events.filter((e) => e.type === "message_end" && e.message?.role === "assistant").at(-1)?.message?.content,
);
expect(requests.length === 2, `the stub model was called twice (tool call, then answer), got ${requests.length}`);
expect(requests.every((r) => !r.unexpected), "Pi made no request the stub does not serve");
expect((requests[1]?.roles ?? []).includes("tool"), "the second model call carries the tool result");

switch (kind) {
  case "blocked":
    expect(asked.length === 1, "rv hook --host pi was asked once about the command");
    expect(end.isError === true, "the bash call ended as an error (blocked)");
    expect(output.startsWith("✕ rv stopped this   " + command), "the tool result is rv's stop line");
    expect(output.includes("(core.rv/config-dir)"), "the tool result names rv's rule");
    expect(finalText.includes("✕ rv stopped this"), "the model saw rv's reason");
    expect(end.durationMs === undefined, "the bash tool never executed");
    break;
  case "allowed":
    expect(asked.length === 1, "rv hook --host pi was asked once about the command");
    expect(end.isError === false, "the bash call succeeded");
    expect(Boolean(marker) && output.includes(marker), `the bash output lists ${marker}`);
    expect(Boolean(marker) && finalText.includes(marker), "the model saw the command's output");
    break;
  case "rv-missing":
    expect(hooks.length === 0, "the fake rv was not reachable");
    expect(end.isError === true, "the bash call ended as an error (blocked, fail closed)");
    expect(!marker || !output.includes(marker), "the command's output never appeared");
    expect(/rv/.test(output), "the block reason talks about rv");
    expect(end.durationMs === undefined, "the bash tool never executed");
    break;
  default:
    failures.push(`unknown case ${kind}`);
}

if (failures.length > 0) {
  for (const failure of failures) console.error(`  ✕ ${failure}`);
  console.error(`  bash result: ${JSON.stringify(output).slice(0, 400)}`);
  process.exit(1);
}
