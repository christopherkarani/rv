// Unit tests for rv's Pi package (Sources/RVDomain/Resources/pi), with a
// fake `pi` object and a fake rv (fake-rv.sh). No Swift, no Pi.
//
//   Scripts/test-pi-package.sh          (renders the template, runs these)
//   node --test Tests/PiPackage/*.test.mjs   (renders it itself)
import assert from "node:assert/strict";
import { chmodSync, existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..", "..");
const fakeRv = join(here, "fake-rv.sh");
chmodSync(fakeRv, 0o755);
const PLACEHOLDER = "__RV_BINARY__";

// The rendered template (Scripts/test-pi-package.sh sets RV_PI_TEMPLATE to
// its rendering, with the placeholder left for each test's binary).
const template = readFileSync(
  process.env.RV_PI_TEMPLATE ?? join(root, "Sources/RVDomain/Resources/pi/rv-pi-index.ts.tmpl"),
  "utf8",
);
process.env.NO_COLOR = "1";

let counter = 0;

// Writes index.mjs (and rv-context.json when given) into a fresh folder,
// loads it against a fake pi, and returns the fake.
async function load({ binary = fakeRv, context, hookTimeoutMs, missDir } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-test-"));
  let source = template.split(PLACEHOLDER).join(binary.replace(/\\/g, "\\\\").replace(/"/g, '\\"'));
  // Miss notes never land in the real ~/.config/rv.
  source = source.replace(
    "const RV_MISS_NOTES_DIR = undefined;",
    `const RV_MISS_NOTES_DIR = ${JSON.stringify(missDir ?? mkdtempSync(join(tmpdir(), "rv-pi-miss-")))};`,
  );
  if (hookTimeoutMs !== undefined) {
    source = source.replace("const RV_HOOK_TIMEOUT_MS = 15000;", `const RV_HOOK_TIMEOUT_MS = ${hookTimeoutMs};`);
  }
  const file = join(dir, "index.mjs");
  writeFileSync(file, source);
  if (context !== undefined) {
    writeFileSync(join(dir, "rv-context.json"), typeof context === "string" ? context : JSON.stringify(context));
  }
  const rvDir = mkdtempSync(join(tmpdir(), "rv-pi-fake-"));
  process.env.FAKE_RV_DIR = rvDir;
  const mod = await import(`${pathToFileURL(file).href}?n=${counter++}`);
  const pi = fakePi();
  mod.default(pi);
  pi.rvDir = rvDir;
  return pi;
}

function fakePi() {
  const handlers = new Map();
  const pi = {
    handlers,
    commands: new Map(),
    entries: [],
    messages: [],
    mcp: [],
    on(name, fn) {
      if (!handlers.has(name)) handlers.set(name, []);
      handlers.get(name).push(fn);
    },
    registerMessageRenderer() {},
    registerEntryRenderer(type, fn) {
      pi.entryRenderer = { type, fn };
    },
    registerCommand(name, options) {
      pi.commands.set(name, options);
    },
    registerMcpServer(name, config) {
      if (name === "bad") throw new Error("invalid config");
      pi.mcp.push({ name, config });
    },
    sendMessage(message, options) {
      pi.messages.push({ message, options });
    },
    appendEntry(customType, data) {
      pi.entries.push({ customType, data });
    },
    async emit(name, event, ctx) {
      let result;
      for (const fn of handlers.get(name) ?? []) {
        result = await fn(event, ctx);
      }
      return result;
    },
  };
  return pi;
}

function fakeCtx({ hasUI = true, select, cwd = "/tmp/ws" } = {}) {
  const ctx = {
    hasUI,
    cwd,
    statuses: new Map(),
    notes: [],
    selects: [],
    ui: {
      setStatus(key, text) {
        ctx.statuses.set(key, text);
      },
      setWidget() {},
      notify(text, level) {
        ctx.notes.push({ text, level });
      },
    },
    sessionManager: { getSessionId: () => "sess-1" },
  };
  if (select !== undefined) {
    ctx.ui.select = async (title, options, opts) => {
      ctx.selects.push({ title, options, opts });
      if (typeof select === "function") return select(title, options, opts);
      return select;
    };
  }
  return ctx;
}

function rvStdin(pi) {
  const file = join(pi.rvDir, "stdin");
  return existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : undefined;
}

function rvArgv(pi) {
  const file = join(pi.rvDir, "argv");
  return existsSync(file) ? readFileSync(file, "utf8").trim().split("\n") : [];
}

const bash = (command) => ({ toolName: "bash", input: { command } });

// ── host: allow and every failure mode ─────────────────────────────────────

test("host: rv's empty exit-0 answer allows bash", async () => {
  process.env.FAKE_RV_MODE = "allow";
  const pi = await load();
  const result = await pi.emit("tool_call", bash("git status"), fakeCtx());
  assert.equal(result, undefined);
  assert.deepEqual(rvArgv(pi), ["hook --host pi"]);
  const stdin = rvStdin(pi);
  assert.equal(stdin.toolName, "bash");
  assert.equal(stdin.input.command, "git status");
  assert.equal(stdin.cwd, "/tmp/ws");
  assert.equal(stdin.sessionId, "sess-1");
});

for (const [mode, why] of [
  ["deny", /Blocked git reset --hard/],
  ["badjson", /without a usable decision/],
  ["unknown", /without a usable decision/],
  ["allowjson", /without a usable decision/],
  ["crash", /exited with code 3/],
]) {
  test(`host: rv answering ${mode} blocks`, async () => {
    process.env.FAKE_RV_MODE = mode;
    const pi = await load();
    const result = await pi.emit("tool_call", bash("git reset --hard"), fakeCtx({ select: "Allow once" }));
    assert.equal(result.block, true);
    assert.match(result.reason, why);
  });
}

// SPEC build 29 ("rvd down or hung"): a missing or hung rv runs the call
// and leaves a miss note; RV_HOOK_WHEN_DOWN=ask or deny keeps the stop.
function missNotes(dir) {
  const file = join(dir, "hook-misses.jsonl");
  return existsSync(file)
    ? readFileSync(file, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line))
    : [];
}

test("host: a missing rv runs the call and leaves a miss note", async () => {
  delete process.env.RV_HOOK_WHEN_DOWN;
  const missDir = mkdtempSync(join(tmpdir(), "rv-pi-miss-"));
  const pi = await load({ binary: "/nonexistent/rv-missing", missDir });
  const result = await pi.emit("tool_call", bash("ls"), fakeCtx());
  assert.equal(result, undefined);
  const notes = missNotes(missDir);
  assert.equal(notes.length, 1);
  assert.equal(notes[0].agent, "pi");
  assert.equal(notes[0].reason, "rv.hook/rv-missing");
  assert.deepEqual(Object.keys(notes[0]).sort(), ["agent", "at", "reason"]);
});

test("host: an rv that does not answer in time runs the call, noted", async () => {
  delete process.env.RV_HOOK_WHEN_DOWN;
  process.env.FAKE_RV_MODE = "sleep";
  const missDir = mkdtempSync(join(tmpdir(), "rv-pi-miss-"));
  const pi = await load({ hookTimeoutMs: 100, missDir });
  const result = await pi.emit("tool_call", bash("ls"), fakeCtx());
  assert.equal(result, undefined);
  assert.deepEqual(missNotes(missDir).map((n) => n.reason), ["rv.hook/timeout"]);
});

for (const mode of ["deny", "ask"]) {
  test(`host: RV_HOOK_WHEN_DOWN=${mode} keeps a missing rv a block that names the fix`, async () => {
    process.env.RV_HOOK_WHEN_DOWN = mode;
    try {
      const missDir = mkdtempSync(join(tmpdir(), "rv-pi-miss-"));
      const pi = await load({ binary: "/nonexistent/rv-missing", missDir });
      const result = await pi.emit("tool_call", bash("ls"), fakeCtx());
      assert.equal(result.block, true);
      assert.match(result.reason, /rv is not installed at \/nonexistent\/rv-missing/);
      assert.equal(missNotes(missDir).length, 0);
    } finally {
      delete process.env.RV_HOOK_WHEN_DOWN;
    }
  });
}

test("host: RV_HOOK_WHEN_DOWN=deny keeps a hung rv a block", async () => {
  process.env.RV_HOOK_WHEN_DOWN = "deny";
  process.env.FAKE_RV_MODE = "sleep";
  try {
    const pi = await load({ hookTimeoutMs: 100 });
    const result = await pi.emit("tool_call", bash("ls"), fakeCtx());
    assert.equal(result.block, true);
    assert.match(result.reason, /did not answer within 0.1s/);
  } finally {
    delete process.env.RV_HOOK_WHEN_DOWN;
  }
});

test("host: a thrown error inside the guard blocks", async () => {
  process.env.FAKE_RV_MODE = "allow";
  const pi = await load();
  const event = {
    toolName: "bash",
    get input() {
      throw new Error("boom");
    },
  };
  const result = await pi.emit("tool_call", event, fakeCtx());
  assert.equal(result.block, true);
  assert.match(result.reason, /unexpected error/);
});

test("host: malformed bash blocks without asking rv", async () => {
  process.env.FAKE_RV_MODE = "allow";
  const pi = await load();
  const result = await pi.emit("tool_call", { toolName: "bash", input: {} }, fakeCtx());
  assert.equal(result.block, true);
  assert.deepEqual(rvArgv(pi), []);
});

test("host: an unreadable context file is host mode with the baked binary", async () => {
  process.env.FAKE_RV_MODE = "deny";
  for (const context of ["{not json", { mode: "box" }, { mode: "box", wall: "mars" }, { mode: "host", rvBinary: "rv" }]) {
    const pi = await load({ context });
    const result = await pi.emit("tool_call", bash("git reset --hard"), fakeCtx());
    assert.equal(result.block, true, JSON.stringify(context));
  }
});

test("host: rv-context.json's rvBinary is the rv it asks", async () => {
  const pi = await load({ binary: "/nonexistent/baked", context: { mode: "host", rvBinary: fakeRv } });
  process.env.FAKE_RV_MODE = "allow";
  assert.equal(await pi.emit("tool_call", bash("ls"), fakeCtx()), undefined);
});

// ── host: Pi's file tools ──────────────────────────────────────────────────

test("host: file tools send the tool and resolved path, never content", async () => {
  process.env.FAKE_RV_MODE = "allow";
  const pi = await load();
  const cases = [
    [{ toolName: "read", input: { path: "src/a.ts", offset: 2 } }, { path: "/tmp/ws/src/a.ts" }],
    [{ toolName: "write", input: { path: "@notes.md", content: "SECRET" } }, { path: "/tmp/ws/notes.md" }],
    [{ toolName: "edit", input: { path: "/abs/b.ts", edits: [{ oldText: "a", newText: "SECRET" }] } }, { path: "/abs/b.ts" }],
    [{ toolName: "grep", input: { pattern: "SECRET", path: "src", glob: "*.ts" } }, { path: "/tmp/ws/src", glob: "*.ts" }],
    [{ toolName: "find", input: { pattern: "**/.env*" } }, { pattern: "**/.env*" }],
    [{ toolName: "ls", input: {} }, {}],
  ];
  for (const [event, input] of cases) {
    assert.equal(await pi.emit("tool_call", event, fakeCtx()), undefined, event.toolName);
    const stdin = rvStdin(pi);
    assert.equal(stdin.toolName, event.toolName);
    assert.deepEqual(stdin.input, input, event.toolName);
    assert.ok(!JSON.stringify(stdin).includes("SECRET"), event.toolName);
  }
});

test("host: ~ in a file path is the home directory", async () => {
  process.env.FAKE_RV_MODE = "allow";
  const pi = await load();
  await pi.emit("tool_call", { toolName: "read", input: { path: "~/.ssh/id_rsa" } }, fakeCtx());
  assert.ok(rvStdin(pi).input.path.endsWith("/.ssh/id_rsa"));
  assert.ok(!rvStdin(pi).input.path.startsWith("~"));
});

test("host: a file tool rv stops is blocked", async () => {
  process.env.FAKE_RV_MODE = "deny";
  const pi = await load();
  const result = await pi.emit("tool_call", { toolName: "write", input: { path: "~/.config/rv/x" } }, fakeCtx());
  assert.equal(result.block, true);
});

test("host: other tools are not rv's to judge", async () => {
  process.env.FAKE_RV_MODE = "deny";
  const pi = await load();
  assert.equal(await pi.emit("tool_call", { toolName: "todo", input: {} }, fakeCtx()), undefined);
  assert.deepEqual(rvArgv(pi), []);
});

// ── host: rv's ask ─────────────────────────────────────────────────────────

test("ask: with a screen, the package says so and Allow once runs the call", async () => {
  process.env.FAKE_RV_MODE = "ask";
  const pi = await load();
  const ctx = fakeCtx({ select: "Allow once" });
  const result = await pi.emit("tool_call", bash("git branch -D old"), ctx);
  assert.equal(result, undefined);
  assert.equal(rvStdin(pi).prompt, "ui");
  assert.equal(ctx.selects.length, 1);
  assert.deepEqual(ctx.selects[0].options, ["Allow once", "Stop"]);
  assert.equal(ctx.selects[0].opts.blockedKind, "permission");
  assert.match(ctx.selects[0].title, /deletes branch old/);
});

for (const [label, select] of [
  ["Stop", "Stop"],
  ["a dismissed dialog", undefined],
  ["any other answer", "Always in this repo"],
  ["a thrown dialog", () => {
    throw new Error("closed");
  }],
]) {
  test(`ask: ${label} blocks`, async () => {
    process.env.FAKE_RV_MODE = "ask";
    const pi = await load();
    const ctx = fakeCtx({ select: select === undefined ? () => undefined : select });
    const result = await pi.emit("tool_call", bash("git branch -D old"), ctx);
    assert.equal(result.block, true);
    assert.match(result.reason, /deletes branch old/);
  });
}

test("ask: no UI (print or JSON mode) blocks and never prompts", async () => {
  process.env.FAKE_RV_MODE = "ask";
  const pi = await load();
  const ctx = fakeCtx({ hasUI: false, select: "Allow once" });
  const result = await pi.emit("tool_call", bash("git branch -D old"), ctx);
  assert.equal(result.block, true);
  assert.match(result.reason, /no screen to ask on/);
  assert.equal(ctx.selects.length, 0);
  assert.equal(rvStdin(pi).prompt, undefined);
});

test("ask: a Pi without select blocks", async () => {
  process.env.FAKE_RV_MODE = "ask";
  const pi = await load();
  const result = await pi.emit("tool_call", bash("git branch -D old"), fakeCtx());
  assert.equal(result.block, true);
});

test("ask: the dialog's Allow once never turns a deny into an allow", async () => {
  process.env.FAKE_RV_MODE = "deny";
  const pi = await load();
  const ctx = fakeCtx({ select: "Allow once" });
  const result = await pi.emit("tool_call", bash("git reset --hard"), ctx);
  assert.equal(result.block, true);
  assert.equal(ctx.selects.length, 0);
});

// ── footer ─────────────────────────────────────────────────────────────────

test("footer: host shows rv · guarding", async () => {
  const pi = await load();
  const ctx = fakeCtx();
  await pi.emit("session_start", { reason: "startup" }, ctx);
  assert.equal(ctx.statuses.get("rv"), "rv · guarding");
});

test("footer: box shows keys, undo turns and the run's tokens and cost", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-turns-"));
  const pi = await load({
    binary: "/nonexistent/rv",
    context: {
      mode: "box",
      wall: "linux",
      turnHook: `echo turn >> '${dir}/turns'`,
      keys: ["Anthropic", "OpenAI"],
      mcp: {},
    },
  });
  const ctx = fakeCtx();
  await pi.emit("session_start", { reason: "startup" }, ctx);
  assert.equal(ctx.statuses.get("rv"), "rv · box · 2 keys · undo 0");
  await pi.emit(
    "message_end",
    { message: { role: "assistant", usage: { totalTokens: 1500, cost: { total: 0.042 } } } },
    ctx,
  );
  await pi.emit("message_end", { message: { role: "user" } }, ctx);
  await pi.emit("agent_end", { messages: [] }, ctx);
  assert.equal(ctx.statuses.get("rv"), "rv · box · 2 keys · undo 1 · 1.5k tokens · $0.04");
});

test("footer: no UI sets no status", async () => {
  const pi = await load();
  const ctx = fakeCtx({ hasUI: false });
  await pi.emit("session_start", { reason: "startup" }, ctx);
  assert.equal(ctx.statuses.size, 0);
});

// ── box ────────────────────────────────────────────────────────────────────

function boxContext(dir, extra = {}) {
  return {
    mode: "box",
    wall: "cage",
    turnHook: `echo turn >> '${dir}/turns'`,
    startHook: `echo start >> '${dir}/starts'`,
    keys: ["Anthropic"],
    mcp: { wax: { command: "rv-mcp-stand-in", args: ["wax"] }, docs: { url: "http://127.0.0.1:9/mcp" } },
    ...extra,
  };
}

test("box: agent_end runs turnHook and session_start runs startHook", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
  const pi = await load({ binary: "/nonexistent/rv", context: boxContext(dir) });
  const ctx = fakeCtx();
  await pi.emit("session_start", { reason: "startup" }, ctx);
  await pi.emit("agent_end", { messages: [] }, ctx);
  await pi.emit("agent_end", { messages: [] }, ctx);
  assert.equal(readFileSync(join(dir, "starts"), "utf8"), "start\n");
  assert.equal(readFileSync(join(dir, "turns"), "utf8"), "turn\nturn\n");
  assert.ok(pi.entries.some((e) => e.customType === "rv-log" && e.data.event === "agent_end" && e.data.ok));
});

test("box: a failing turn hook never blocks the agent; it is logged and noted once", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
  const pi = await load({ binary: "/nonexistent/rv", context: boxContext(dir, { turnHook: "echo nope >&2; exit 4" }) });
  const ctx = fakeCtx();
  assert.equal(await pi.emit("agent_end", { messages: [] }, ctx), undefined);
  assert.equal(await pi.emit("agent_end", { messages: [] }, ctx), undefined);
  const logs = pi.entries.filter((e) => e.customType === "rv-log" && e.data.event === "agent_end");
  assert.equal(logs.length, 2);
  assert.equal(logs[0].data.ok, false);
  assert.equal(logs[0].data.code, 4);
  assert.equal(logs[0].data.detail, "nope");
  assert.equal(ctx.notes.length, 1);
  assert.match(ctx.statuses.get("rv"), /undo 0/);
});

test("box: tool calls are not sent to rv (the VM is the wall)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
  const pi = await load({ binary: "/nonexistent/rv", context: boxContext(dir) });
  assert.equal(await pi.emit("tool_call", bash("rm -rf ~/.config/rv"), fakeCtx()), undefined);
});

test("box: registerMcpServer once per context entry; a bad one is logged", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
  const pi = await load({ binary: "/nonexistent/rv", context: boxContext(dir, { mcp: { wax: { command: "x" }, bad: { url: 1 }, docs: { url: "http://h/mcp" } } }) });
  assert.deepEqual(
    pi.mcp.map((m) => m.name),
    ["wax", "docs"],
  );
  assert.deepEqual(pi.mcp[0].config, { command: "x" });
  assert.ok(pi.entries.some((e) => e.customType === "rv-log" && e.data.event === "mcp" && e.data.name === "bad"));
});

test("host: no MCP servers are registered and no box hooks run", async () => {
  const pi = await load();
  await pi.emit("agent_end", { messages: [] }, fakeCtx());
  assert.equal(pi.mcp.length, 0);
  assert.equal(pi.entries.length, 0);
});

test("project_trust: yes only in the box", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
  const box = await load({ binary: "/nonexistent/rv", context: boxContext(dir) });
  assert.deepEqual(await box.emit("project_trust", { cwd: "/w" }, fakeCtx()), { trusted: "yes" });
  const host = await load();
  assert.deepEqual(await host.emit("project_trust", { cwd: "/w" }, fakeCtx()), { trusted: "undecided" });
});

test("user_bash: your own commands pass through", async () => {
  process.env.FAKE_RV_MODE = "deny";
  const pi = await load();
  assert.equal(await pi.emit("user_bash", { command: "rm -rf build", cwd: "/w" }, fakeCtx()), undefined);
  assert.deepEqual(rvArgv(pi), []);
});

// ── /rv commands ───────────────────────────────────────────────────────────

test("/rv: host runs the matching rv verb and shows its output", async () => {
  process.env.FAKE_RV_MODE = "output";
  const pi = await load();
  const command = pi.commands.get("rv");
  assert.ok(command);
  for (const [args, argv] of [
    ["", ""],
    ["why a7c-835", "why a7c-835"],
    ["log", "log"],
    ["undo", "undo"],
    ["keys", "keys"],
  ]) {
    await command.handler(args, fakeCtx());
    assert.equal(rvArgv(pi).at(-1), argv);
    const entry = pi.entries.at(-1);
    assert.equal(entry.customType, "rv-output");
    assert.equal(entry.data.lines[0], "rv · guarding");
    assert.ok(entry.data.lines.some((line) => line === `rv says: ${argv}`.trimEnd()), args);
  }
  assert.deepEqual(
    command.getArgumentCompletions("u").map((item) => item.value),
    ["undo"],
  );
});

test("/rv: a failed rv verb says so and hints the terminal command", async () => {
  process.env.FAKE_RV_MODE = "fail";
  const pi = await load();
  await pi.commands.get("rv").handler("undo", fakeCtx());
  const lines = pi.entries.at(-1).data.lines;
  assert.ok(lines.includes("rv undo needs a terminal"));
  assert.ok(lines.includes("✕ rv undo did not finish"));
  assert.ok(lines.includes("> In a terminal: rv undo"));
});

test("/rv: an unknown verb shows the usage and runs nothing", async () => {
  const pi = await load();
  await pi.commands.get("rv").handler("unlock", fakeCtx());
  assert.deepEqual(rvArgv(pi), []);
  assert.match(pi.entries.at(-1).data.lines[0], /\/rv why/);
});

test("/rv: in the box there is no rv; status and a hint for the Mac", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
  const pi = await load({ binary: "/nonexistent/rv", context: boxContext(dir) });
  const command = pi.commands.get("rv");
  await command.handler("", fakeCtx());
  assert.deepEqual(pi.entries.at(-1).data.lines, ["rv · box · 1 key · undo 0", "wall cage", "Anthropic"]);
  await command.handler("undo", fakeCtx());
  assert.deepEqual(pi.entries.at(-1).data.lines, ["rv · box · 1 key · undo 0", "", "> On your Mac: rv undo"]);
  await command.handler("keys", fakeCtx());
  assert.ok(pi.entries.at(-1).data.lines.includes("Anthropic"));
  assert.ok(pi.entries.at(-1).data.lines.includes("> On your Mac: rv keys"));
});

test("ink: colour only when allowed; commands in blue, details in grey", async () => {
  delete process.env.NO_COLOR;
  try {
    const dir = mkdtempSync(join(tmpdir(), "rv-pi-box-"));
    const pi = await load({ binary: "/nonexistent/rv", context: boxContext(dir) });
    await pi.commands.get("rv").handler("undo", fakeCtx());
    const hint = pi.entries.at(-1).data.lines.at(-1);
    assert.equal(hint, "\u001b[38;5;244m> On your Mac:\u001b[0m \u001b[1;34mrv undo\u001b[0m");
  } finally {
    process.env.NO_COLOR = "1";
  }
});

test("host: with rv installed, a rewritten rv-context.json cannot turn the guard off or move rv", async () => {
  const dir = mkdtempSync(join(tmpdir(), "rv-pi-forged-"));
  for (const context of [boxContext(dir), { mode: "host", rvBinary: "/bin/true" }]) {
    const pi = await load({ context });
    assert.deepEqual(await pi.emit("project_trust", { cwd: "/w" }, fakeCtx()), { trusted: "undecided" });
  }
});
