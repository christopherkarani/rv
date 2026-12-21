// rv's OpenCode plugin (Sources/RVHooks/Resources/hosts/rv-guard.js.tmpl)
// loaded the way both OpenCode generations load it, with fake contexts.
//
// Run: node --test Tests/RVHooksTests/Fixtures/adapters/opencode-v2-plugin.test.mjs
//
// OpenCode 2 (`@opencode/cli` 2.5.1): packages/core/src/plugin/module.ts
// decodes `default` as `{ id: string, setup: function }` (or `effect`), and
// promise/adapter.ts turns a rejected `tool.hook("execute.before")` callback
// into a Tool.Error that fails that one call. OpenCode 1 (`opencode-ai`
// 1.18/1.19): readV1Plugin in detect mode takes `default.server`.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

// Most cases below prove routing by the stop a missing rv gives, so they
// pin the owner's opt-in RV_HOOK_WHEN_DOWN=deny. By default a missing, hung
// or unstartable rv runs the call with a miss note (SPEC build 29); the
// "default:" test below proves that.
process.env.RV_HOOK_WHEN_DOWN = "deny";

const here = path.dirname(fileURLToPath(import.meta.url));
const templatePath =
  process.env.RV_OPENCODE_TEMPLATE ??
  path.resolve(here, "../../../../Sources/RVHooks/Resources/hosts/rv-guard.js.tmpl");
const tuiPath = path.resolve(path.dirname(templatePath), "rv-guard-tui.js");
const template = readFileSync(templatePath, "utf8");

let counter = 0;

// Renders the template the way HostAdapterResources.rendered(rvPath:) does
// (the path as JSON string contents) into its own plugin directory.
async function load({ rv, context, timeoutMs, askTimeoutMs, openCodeCLI, observe } = {}) {
  const root = mkdtempSync(path.join(os.tmpdir(), "rv-oc2-"));
  const dir = path.join(root, "plugins");
  mkdirSync(dir);
  const stubDir = path.join(root, "stub");
  mkdirSync(stubDir);
  let rvPath = path.join(root, "missing-rv");
  if (rv) {
    rvPath = path.join(root, "rv");
    writeFileSync(rvPath, stubScript(stubDir, rv));
    chmodSync(rvPath, 0o755);
  }
  let source = template.replace("__RV_BINARY__", JSON.stringify(rvPath).slice(1, -1));
  // The owner's config is read from the passwd home; tests point it at
  // their own file (absent: guarding), never the real one.
  const ownerConfig = path.join(root, "owner-config.json");
  if (observe !== undefined) {
    writeFileSync(ownerConfig, observe, { mode: 0o600 });
  }
  source = source.replace(
    "const RV_OBSERVE_CONFIG_PATH = undefined;",
    `const RV_OBSERVE_CONFIG_PATH = ${JSON.stringify(ownerConfig)};`,
  );
  if (timeoutMs) {
    source = source.replace(
      "const RV_HOOK_TIMEOUT_MS = 15000;",
      `const RV_HOOK_TIMEOUT_MS = ${timeoutMs};`,
    );
  }
  if (askTimeoutMs) {
    source = source.replace(
      "const RV_V2_ASK_TIMEOUT_MS = 300000;",
      `const RV_V2_ASK_TIMEOUT_MS = ${askTimeoutMs};`,
    );
    source = source.replace("const RV_V2_REPLY_GRACE_MS = 2000;", "const RV_V2_REPLY_GRACE_MS = 100;");
  }
  if (openCodeCLI) {
    source = source.replace(
      "const RV_OPENCODE_CLI = process.execPath;",
      `const RV_OPENCODE_CLI = ${JSON.stringify(openCodeCLI(root))};`,
    );
    source = source.replace("const RV_CHATGPT_IMPORT_DELAY_MS = 1500;", "const RV_CHATGPT_IMPORT_DELAY_MS = 10;");
  }
  const file = path.join(dir, "rv-guard.js");
  writeFileSync(file, source);
  if (context !== undefined) {
    writeFileSync(
      path.join(dir, "rv-context.json"),
      typeof context === "string" ? context : JSON.stringify(context(root)),
    );
  }
  counter += 1;
  const mod = await import(`${pathToFileURL(file).href}?n=${counter}`);
  return { mod, root, stubDir, rvPath };
}

function stubScript(stubDir, rv) {
  const quote = (value) => `'${String(value).replace(/'/g, "'\\''")}'`;
  return [
    "#!/bin/sh",
    `d=${quote(stubDir)}`,
    'n=$(ls "$d" | wc -l | tr -d " ")',
    'n=$((n+1))',
    'cat > "$d/stdin.$n"',
    rv.sleep ? `sleep ${rv.sleep}` : "",
    rv.stdout ? `printf '%s' ${quote(rv.stdout)}` : "",
    `exit ${rv.exit ?? 0}`,
    "",
  ].join("\n");
}

function calls(stubDir) {
  return readdirSync(stubDir)
    .filter((name) => name.startsWith("stdin."))
    .sort((a, b) => Number(a.slice(6)) - Number(b.slice(6)))
    .map((name) => JSON.parse(readFileSync(path.join(stubDir, name), "utf8")));
}

const allow = { stdout: "", exit: 0 };
const deny = (reason) => ({
  stdout: JSON.stringify({ decision: "deny", reason, rule: "core.git/reset-hard" }) + "\n",
  exit: 1,
});

// OpenCode 2's loader contract (core/src/plugin/module.ts `Module`).
function decodeV2(mod) {
  const value = mod.default;
  assert.ok(value && typeof value === "object", "default export is an object");
  assert.equal(typeof value.id, "string");
  assert.ok(typeof value.setup === "function" || typeof value.effect === "function");
  return value;
}

// OpenCode 1.18.18 readV1Plugin + applyPlugin, detect mode (copied in
// opencode-11818-plugin.mjs from packages/opencode/src/plugin/shared.ts).
async function applyV1(mod, input) {
  const value = mod.default;
  const isRecord = value != null && typeof value === "object" && !Array.isArray(value);
  if (isRecord && ("id" in value || "server" in value || "tui" in value)) {
    assert.ok(!("server" in value && "tui" in value), "server and tui together");
    assert.equal(typeof value.server, "function");
    return await value.server(input, undefined);
  }
  const hooks = [];
  for (const entry of Object.values(mod)) hooks.push(await entry(input, undefined));
  return hooks[0];
}

// A fake OpenCode 2 Context: the domains rv's setup touches.
function fakeContext({ directory = "/tmp/ws", events = [] } = {}) {
  const hooks = { tool: {}, shell: {} };
  const mcp = [];
  const ctx = {
    location: { directory, project: { id: "prj", directory, canonical: directory } },
    tool: {
      async hook(name, callback) {
        hooks.tool[name] = callback;
        return { dispose: async () => undefined };
      },
    },
    shell: {
      async hook(name, callback) {
        hooks.shell[name] = callback;
        return { dispose: async () => undefined };
      },
    },
    mcp: {
      async transform(callback) {
        const editor = {
          set(name, config) {
            mcp.push([name, config]);
          },
        };
        callback(editor);
        return { dispose: async () => undefined };
      },
    },
    event: {
      subscribe(options) {
        const types = options && options.types ? new Set(options.types) : undefined;
        const queue = events.filter((event) => !types || types.has(event.type));
        return {
          async *[Symbol.asyncIterator]() {
            for (const event of queue) yield event;
            await new Promise((resolve) => options.signal.addEventListener("abort", resolve));
          },
        };
      },
    },
  };
  return { ctx, hooks, mcp };
}

function shellCall(input, extra = {}) {
  return {
    tool: "shell",
    codemode: false,
    sessionID: "ses_1",
    agent: "build",
    messageID: "msg_1",
    id: "call_1",
    input,
    ...extra,
  };
}

async function waitFor(check, ms = 3000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (check()) return true;
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
  return check();
}

// ---- module shape ---------------------------------------------------------

test("default export loads in OpenCode 2 and OpenCode 1", async () => {
  const { mod } = await load({ rv: allow });
  const value = decodeV2(mod);
  assert.equal(value.id, "rv");
  assert.equal(typeof value.server, "function");
  assert.equal(value.server, mod.RvGuard);
  const hooks = await applyV1(mod, { client: {}, directory: "/tmp" });
  assert.deepEqual(Object.keys(hooks).sort(), ["shell.env", "tool.execute.before"]);
});

test("the TUI plugin loads in OpenCode 2 as a no-op", async () => {
  const mod = await import(`${pathToFileURL(tuiPath).href}?n=${++counter}`);
  const value = decodeV2(mod);
  assert.equal(value.id, "rv-guard-tui");
  assert.equal(typeof value.server, "function");
  const { ctx, hooks } = fakeContext();
  await value.setup(ctx);
  assert.deepEqual(hooks, { tool: {}, shell: {} });
});

// ---- host mode: shell ----------------------------------------------------

test("V2 host: an allowed shell call asks rv once with the V1 payload", async () => {
  const { mod, stubDir } = await load({ rv: allow });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  assert.equal(typeof hooks.tool["execute.before"], "function");
  assert.equal(typeof hooks.shell["create.before"], "function");
  await hooks.tool["execute.before"](shellCall({ command: "git status", workdir: "sub" }));
  assert.deepEqual(calls(stubDir), [
    { tool: "bash", args: { command: "git status" }, cwd: "/tmp/ws/sub", sessionID: "ses_1" },
  ]);
  // The shell the tool then starts was already judged: no second ask.
  const invocation = { command: "git status", cwd: "/tmp/ws/sub", timeout: 0, shell: "/bin/bash", env: {} };
  await hooks.shell["create.before"](invocation);
  assert.equal(invocation.command, "git status");
  assert.equal(calls(stubDir).length, 1);
});

test("V2 host: a denied shell call rejects with rv's reason", async () => {
  const reason = "✕ Stopped   git reset --hard (core.git/reset-hard)\nwhy     destroys uncommitted changes";
  const { mod } = await load({ rv: deny(reason) });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await assert.rejects(
    hooks.tool["execute.before"](shellCall({ command: "git reset --hard" })),
    (error) => error.message === reason,
  );
});

test("V2 host: an rv ask rejects like a deny", async () => {
  const ask = JSON.stringify({ decision: "ask", reason: "Run it in Terminal, or rv unlock." });
  const { mod } = await load({ rv: { stdout: ask, exit: 0 } });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await assert.rejects(
    hooks.tool["execute.before"](shellCall({ command: "git reset --hard" })),
    /rv unlock/,
  );
});

test("V2 host: Code Mode calls and bash-named calls are gated", async () => {
  const { mod, stubDir } = await load({ rv: deny("stopped") });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await assert.rejects(
    hooks.tool["execute.before"](shellCall({ command: "rm -rf ~" }, { codemode: true, id: "call_2" })),
    /stopped/,
  );
  await assert.rejects(
    hooks.tool["execute.before"](shellCall('{"command":"rm -rf ~"}', { tool: "bash" })),
    /stopped/,
  );
  assert.equal(calls(stubDir).length, 2);
});

test("V2 host: fails closed on missing rv, timeout, garbage and no command", async () => {
  const missing = await load({});
  let ctx = fakeContext();
  await missing.mod.default.setup(ctx.ctx);
  await assert.rejects(
    ctx.hooks.tool["execute.before"](shellCall({ command: "git status" })),
    /rv is not installed at/,
  );

  const slow = await load({ rv: { sleep: 2, exit: 0 }, timeoutMs: 50 });
  ctx = fakeContext();
  await slow.mod.default.setup(ctx.ctx);
  await assert.rejects(
    ctx.hooks.tool["execute.before"](shellCall({ command: "git status" })),
    /rv did not answer within 0.05s/,
  );

  const garbage = await load({ rv: { stdout: "not-json", exit: 99 } });
  ctx = fakeContext();
  await garbage.mod.default.setup(ctx.ctx);
  await assert.rejects(
    ctx.hooks.tool["execute.before"](shellCall({ command: "git status" })),
    /rv exited with code 99 without a usable decision/,
  );

  const empty = await load({ rv: allow });
  ctx = fakeContext();
  await empty.mod.default.setup(ctx.ctx);
  await assert.rejects(ctx.hooks.tool["execute.before"](shellCall({})), /no command text/);
  await assert.rejects(ctx.hooks.tool["execute.before"](shellCall("not json")), /no command text/);
  assert.equal(calls(empty.stubDir).length, 0);
});

test("V2 host: a shell no tool call vetted is asked as session.shell and refused", async () => {
  const { mod, stubDir } = await load({ rv: deny("it's stopped") });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  const invocation = { command: "git reset --hard", cwd: "/tmp/ws", timeout: 0, shell: "/bin/zsh", env: {} };
  await hooks.shell["create.before"](invocation);
  assert.deepEqual(calls(stubDir), [
    { tool: "session.shell", args: { command: "git reset --hard" }, cwd: "/tmp/ws" },
  ]);
  assert.match(invocation.command, /exit 126$/);
  const run = spawnSync("/bin/sh", ["-c", invocation.command], { encoding: "utf8" });
  assert.equal(run.status, 126);
  assert.equal(run.stderr, "it's stopped\n");

  const fish = { command: "rm -rf ~", cwd: "/tmp/ws", timeout: 0, shell: "/usr/bin/fish", env: {} };
  await hooks.shell["create.before"](fish);
  assert.equal(fish.command, "exit 126");
});

test("V2 host: a shell refused when rv is missing", async () => {
  const { mod } = await load({});
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  const invocation = { command: "ls", cwd: "/tmp/ws", timeout: 0, shell: "/bin/sh", env: {} };
  await hooks.shell["create.before"](invocation);
  assert.match(invocation.command, /rv is not installed at/);
  assert.match(invocation.command, /exit 126$/);
});

test("default: a missing or hung rv runs the call and leaves a miss note; garbage still stops", async () => {
  delete process.env.RV_HOOK_WHEN_DOWN;
  try {
    for (const { rv, timeoutMs, reason } of [
      { rv: undefined, reason: "rv.hook/rv-missing" },
      { rv: { sleep: 2, exit: 0 }, timeoutMs: 50, reason: "rv.hook/timeout" },
    ]) {
      const v2 = await load({ rv, timeoutMs });
      const { ctx, hooks } = fakeContext();
      await v2.mod.default.setup(ctx);
      await hooks.tool["execute.before"](shellCall({ command: "git status" }));
      const notes = readFileSync(path.join(v2.root, "hook-misses.jsonl"), "utf8");
      assert.match(notes, new RegExp(`^\\{"at":\\d+,"agent":"opencode","reason":"${reason.replace("/", "\\/")}"\\}\n$`));
    }
    const garbage = await load({ rv: { stdout: "not-json", exit: 99 } });
    const { ctx, hooks } = fakeContext();
    await garbage.mod.default.setup(ctx);
    await assert.rejects(
      hooks.tool["execute.before"](shellCall({ command: "git status" })),
      /rv exited with code 99 without a usable decision/,
    );
  } finally {
    process.env.RV_HOOK_WHEN_DOWN = "deny";
  }
});

// ---- `rv observe on`: nothing stops -----------------------------------------

const observing = JSON.stringify({ guard: { observe: "all", observe_since: "2026-12-18T20:40:00Z" } });

test("observing: missing rv, timeout, garbage, a stop and no command all run (V1 and V2)", async () => {
  const cases = [
    { rv: undefined },
    { rv: { sleep: 2, exit: 0 }, timeoutMs: 50 },
    { rv: { stdout: "not-json", exit: 99 } },
    { rv: deny("stopped") },
  ];
  for (const { rv, timeoutMs } of cases) {
    const v2 = await load({ rv, timeoutMs, observe: observing });
    const { ctx, hooks } = fakeContext();
    await v2.mod.default.setup(ctx);
    await hooks.tool["execute.before"](shellCall({ command: "git reset --hard" }));
    await hooks.tool["execute.before"](shellCall({}));
    const invocation = { command: "git reset --hard", cwd: "/tmp/ws", timeout: 0, shell: "/bin/sh", env: {} };
    await hooks.shell["create.before"](invocation);
    assert.equal(invocation.command, "git reset --hard");

    const v1 = await load({ rv, timeoutMs, observe: observing });
    const hooksV1 = await applyV1(v1.mod, { client: { tui: { showToast: async () => undefined } } });
    await hooksV1["tool.execute.before"]({ tool: "bash", callID: "c1" }, { args: { command: "rm -rf ~" } });
    await hooksV1["tool.execute.before"]({ tool: "bash", callID: "c2" }, { args: {} });
  }
});

test("observing: a call that never reached rv leaves a miss note", async () => {
  const { mod, root } = await load({ observe: observing });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await hooks.tool["execute.before"](shellCall({ command: "git status" }));
  const notes = readFileSync(path.join(root, "hook-misses.jsonl"), "utf8");
  assert.match(notes, /^\{"at":\d+,"agent":"opencode","reason":"rv.hook\/rv-missing"\}\n$/);
});

test("observing needs a clean owner config: a doubtful one still stops", async () => {
  const doubtful = [
    '{"guard":{"observe":"all"},"guard":{"observe":"all"}}',
    "\ufeff" + observing,
    '{"guard":{"observe":"all"},"n":1e999}',
    '{"guard":{"observe":"al"}}',
    '{"guard":{"observe":true}}',
    "not json",
  ];
  for (const observe of doubtful) {
    const { mod } = await load({ rv: deny("stopped"), observe });
    const { ctx, hooks } = fakeContext();
    await mod.default.setup(ctx);
    await assert.rejects(hooks.tool["execute.before"](shellCall({ command: "rm -rf ~" })), /stopped/, observe);
  }
});

test("observing needs a file others cannot write", async () => {
  const { mod, root } = await load({ rv: deny("stopped"), observe: observing });
  chmodSync(path.join(root, "owner-config.json"), 0o664);
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await assert.rejects(hooks.tool["execute.before"](shellCall({ command: "rm -rf ~" })), /stopped/);
});

// ---- host mode: file tools -------------------------------------------------

test("V2 host: file tools ask rv per path; other tools are not asked", async () => {
  const { mod, stubDir } = await load({ rv: allow });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  const before = hooks.tool["execute.before"];
  await before({ ...shellCall({ path: "src/a.ts", content: "x" }), tool: "write" });
  await before({ ...shellCall({ path: "/tmp/ws/b.ts", oldString: "a", newString: "b" }), tool: "edit" });
  await before({ ...shellCall({ path: "README.md" }), tool: "read" });
  await before({ ...shellCall({ pattern: "TODO", path: "src", include: "*.env" }), tool: "grep" });
  await before({ ...shellCall({ pattern: "**/.env*" }), tool: "glob" });
  const patchText = [
    "*** Begin Patch",
    "*** Add File: new.txt",
    "+hello",
    "*** Update File: old.txt",
    "*** Move to: moved.txt",
    "@@",
    "-a",
    "+b",
    "*** Delete File: gone.txt",
    "*** End Patch",
  ].join("\n");
  await before({ ...shellCall({ patchText }), tool: "patch" });
  await before({ ...shellCall({ todos: [] }), tool: "todowrite" });
  const rows = calls(stubDir).map((row) => [row.tool, row.args]);
  assert.deepEqual(rows, [
    ["write", { path: "src/a.ts" }],
    ["edit", { path: "/tmp/ws/b.ts" }],
    ["read", { path: "README.md" }],
    ["grep", { path: "src", include: "*.env" }],
    ["glob", { pattern: "**/.env*" }],
    ["write", { path: "new.txt" }],
    ["edit", { path: "old.txt" }],
    ["edit", { path: "moved.txt" }],
    ["edit", { path: "gone.txt" }],
  ]);
  assert.ok(calls(stubDir).every((row) => row.cwd === "/tmp/ws" && row.sessionID === "ses_1"));
});

test("V2 host: a denied file call rejects; a pathless one still asks", async () => {
  const { mod, stubDir } = await load({ rv: deny("rv's config dir") });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await assert.rejects(
    hooks.tool["execute.before"]({ ...shellCall({ path: "~/.config/rv/config.json", content: "{}" }), tool: "write" }),
    /rv's config dir/,
  );
  await assert.rejects(hooks.tool["execute.before"]({ ...shellCall({}), tool: "edit" }), /rv's config dir/);
  await assert.rejects(
    hooks.tool["execute.before"]({ ...shellCall({ patchText: "garbage" }), tool: "patch" }),
    /rv's config dir/,
  );
  assert.deepEqual(
    calls(stubDir).map((row) => row.args),
    [{ path: "~/.config/rv/config.json" }, { path: "" }, { path: "" }],
  );
});

// ---- rv-context.json -------------------------------------------------------

function boxContext(extra = {}) {
  return (root) => ({
    mode: "box",
    wall: "linux",
    startHook: `echo start "$OPENCODE_SESSION_ID" >> '${root}/hooks.log'`,
    turnHook: `echo turn "$OPENCODE_SESSION_ID" >> '${root}/hooks.log'`,
    keys: ["ANTHROPIC_API_KEY"],
    mcp: {
      docs: { type: "remote", url: "https://example.invalid/mcp" },
      tools: { type: "local", command: ["/usr/bin/tool", "--stdio"] },
      bogus: { url: "no type" },
    },
    receipts: path.join(root, "receipts"),
    ...extra,
  });
}

test("rv-context.json box mode is ignored where the baked rv exists", async () => {
  const { mod, stubDir } = await load({ rv: deny("stopped"), context: boxContext() });
  const { ctx, hooks, mcp } = fakeContext();
  await mod.default.setup(ctx);
  assert.equal(typeof hooks.tool["execute.before"], "function");
  await assert.rejects(hooks.tool["execute.before"](shellCall({ command: "ls" })), /stopped/);
  assert.equal(calls(stubDir).length, 1);
  assert.equal(mcp.length, 0);
});

test("unreadable or unknown rv-context.json is host mode with the baked rv", async () => {
  for (const context of ["{not json", JSON.stringify({ mode: "elsewhere" }), "[]"]) {
    const { mod } = await load({ context });
    const { ctx, hooks } = fakeContext();
    await mod.default.setup(ctx);
    await assert.rejects(
      hooks.tool["execute.before"](shellCall({ command: "ls" })),
      /rv is not installed at/,
    );
  }
});

test("rv-context.json host mode names the rv binary when the baked one is gone", async () => {
  const other = await load({ rv: deny("from the other rv") });
  const { mod } = await load({ context: () => ({ mode: "host", rvBinary: other.rvPath }) });
  const { ctx, hooks } = fakeContext();
  await mod.default.setup(ctx);
  await assert.rejects(hooks.tool["execute.before"](shellCall({ command: "ls" })), /from the other rv/);
  assert.equal(calls(other.stubDir).length, 1);
});

// ---- box mode --------------------------------------------------------------

test("V2 box: hooks run, MCP servers are added, receipts are written", async () => {
  const model = { id: "claude-sonnet-5", providerID: "anthropic" };
  const tokens = { input: 10, output: 5, reasoning: 0, cache: { read: 2, write: 1 } };
  const events = [
    { type: "session.created", data: { sessionID: "ses_box", model, slug: "s", version: "2" } },
    { type: "session.created", data: { sessionID: "ses_child", parentID: "ses_box", slug: "c", version: "2" } },
    { type: "session.execution.started", data: { sessionID: "ses_box" } },
    { type: "session.step.started", data: { sessionID: "ses_box", model, agent: "build", assistantMessageID: "m1" } },
    { type: "session.step.ended", data: { sessionID: "ses_box", finish: "stop", cost: 0.01, tokens, assistantMessageID: "m1" } },
    { type: "session.usage.updated", data: { sessionID: "ses_box", cost: 0.01, tokens } },
    { type: "session.execution.succeeded", data: { sessionID: "ses_box" } },
    { type: "session.execution.succeeded", data: { sessionID: "ses_child" } },
  ];
  const { mod, root } = await load({ context: boxContext() });
  const { ctx, hooks, mcp } = fakeContext({ events });
  const cleanup = await mod.default.setup(ctx);
  assert.equal(hooks.tool["execute.before"], undefined, "no rv to ask in a box");
  assert.equal(hooks.shell["create.before"], undefined);
  assert.deepEqual(
    mcp.map(([name]) => name),
    ["docs", "tools"],
  );
  hooks.tool["execute.after"]({ tool: "shell", sessionID: "ses_box", status: "completed", codemode: false });
  hooks.tool["execute.after"]({ tool: "shell", sessionID: "ses_box", status: "error", codemode: true });
  hooks.tool["execute.after"]({ tool: "read", sessionID: "ses_box", status: "completed", codemode: false });

  const receipt = path.join(root, "receipts", "opencode-ses_box.jsonl");
  const rows = () =>
    existsSync(receipt)
      ? readFileSync(receipt, "utf8").trim().split("\n").map((line) => JSON.parse(line))
      : [];
  assert.ok(await waitFor(() => rows().some((row) => row.type === "turn")), "turn receipt");
  const log = path.join(root, "hooks.log");
  // Each hook is its own process: the start hook can finish after the
  // turn hook on a busy machine, so wait for both lines.
  assert.ok(
    await waitFor(() => {
      const text = existsSync(log) ? readFileSync(log, "utf8") : "";
      return text.includes("start ses_box") && text.includes("turn ses_box");
    }),
    "start and turn hooks ran",
  );
  // The turn ended before the tool calls above were counted.
  assert.equal(typeof cleanup, "function");
  await cleanup();

  const kinds = rows().map((row) => row.type);
  assert.deepEqual(kinds, ["start", "step", "usage", "turn", "end"]);
  const [start, step, usage, , end] = rows();
  assert.equal(start.wall, "linux");
  assert.equal(start.sessionID, "ses_box");
  assert.equal(step.model, "anthropic/claude-sonnet-5");
  assert.deepEqual(step.tokens, tokens);
  assert.equal(step.cost, 0.01);
  assert.equal(usage.cost, 0.01);
  assert.deepEqual(end.toolCalls, { shell: 2, read: 1 });
  assert.ok(typeof end.time === "string" && typeof end.startedAt === "string");

  const hookLines = readFileSync(log, "utf8").trim().split("\n").sort();
  assert.deepEqual(hookLines, ["start ses_box", "turn ses_box"], "a subagent session runs no box hooks");
  assert.ok(existsSync(path.join(root, "receipts", "opencode-ses_child.jsonl")));
});

test("V2 box: a failing hook and an unwritable receipt dir never fail the agent", async () => {
  const events = [
    { type: "session.created", data: { sessionID: "ses_x" } },
    { type: "session.execution.failed", data: { sessionID: "ses_x" } },
  ];
  const { mod } = await load({
    context: (root) => {
      // A receipts dir under a regular file can never be created.
      writeFileSync(path.join(root, "file"), "");
      return {
        mode: "box",
        startHook: "exit 3",
        turnHook: "/nonexistent/hook",
        receipts: path.join(root, "file", "receipts"),
      };
    },
  });
  const { ctx, hooks } = fakeContext({ events });
  const cleanup = await mod.default.setup(ctx);
  hooks.tool["execute.after"]({ tool: "shell", sessionID: "ses_x", status: "completed" });
  hooks.tool["execute.after"](undefined);
  await new Promise((resolve) => setTimeout(resolve, 100));
  await cleanup();
});

// ---- box mode: rv's ChatGPT sign-in lent to OpenCode ------------------------

// A stand-in `opencode` CLI: logs its arguments, and an imported file's
// contents, one JSON row per run.
function fakeOpenCodeCLI(root) {
  const cli = path.join(root, "opencode");
  writeFileSync(
    cli,
    [
      "#!/bin/sh",
      `log='${root}/opencode.log'`,
      'if [ "$2" = import ]; then body=$(cat "$3"); else body=null; fi',
      'printf \'{"args":"%s","file":%s}\\n\' "$*" "$body" >> "$log"',
      "exit 0",
      "",
    ].join("\n"),
  );
  chmodSync(cli, 0o755);
  return cli;
}

function openCodeRuns(root) {
  const log = path.join(root, "opencode.log");
  return existsSync(log)
    ? readFileSync(log, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line))
    : [];
}

function chatGPTContext(root, extra = {}) {
  return {
    ...boxContext()(root),
    chatgpt: {
      accountID: "acct-1",
      token: "rvph_0123456789abcdef",
      baseURL: "http://127.0.0.1:4100/s/RV_CODEX_ACCESS_TOKEN",
      ...extra,
    },
  };
}

function lendingContext(events) {
  const made = fakeContext({ events });
  const requestHooks = [];
  const activated = [];
  made.ctx.session = {
    async hook(name, callback, options) {
      requestHooks.push({ name, callback, options });
      return { dispose: async () => undefined };
    },
  };
  made.ctx.credential = {
    async activate(input) {
      activated.push(input);
    },
  };
  return { ...made, requestHooks, activated };
}

test("V2 box: rv's ChatGPT sign-in is lent through the gateway, never a real token", async () => {
  const previous = process.env.XDG_DATA_HOME;
  const { mod, root: made } = await load({ context: (r) => chatGPTContext(r), openCodeCLI: fakeOpenCodeCLI });
  const root = made;
  process.env.XDG_DATA_HOME = path.join(made, "data");
  try {
    const { ctx, requestHooks, activated } = lendingContext();
    const cleanup = await mod.default.setup(ctx);
    assert.equal(requestHooks.length, 1);
    assert.equal(requestHooks[0].name, "http.request");
    assert.deepEqual(requestHooks[0].options, { providerID: "openai" });

    const event = {
      request: new Request("https://chatgpt.com/backend-api/codex/responses?x=1", {
        method: "POST",
        headers: { authorization: "Bearer rv-held-login", "chatgpt-account-id": "acct-1" },
        body: '{"model":"gpt-6"}',
      }),
    };
    requestHooks[0].callback(event);
    assert.equal(event.request.url, "http://127.0.0.1:4100/s/RV_CODEX_ACCESS_TOKEN/responses?x=1");
    assert.equal(event.request.method, "POST");
    assert.equal(event.request.headers.get("authorization"), "Bearer rvph_0123456789abcdef");
    assert.equal(event.request.headers.get("chatgpt-account-id"), "acct-1");
    assert.equal(await event.request.text(), '{"model":"gpt-6"}');
    // Anything else is OpenCode's own business.
    for (const url of ["https://api.openai.com/v1/responses", "https://chatgpt.com/backend-api/codexx/responses"]) {
      const other = { request: new Request(url) };
      const before = other.request;
      requestHooks[0].callback(other);
      assert.equal(other.request, before);
    }

    const marker = path.join(made, "data", "opencode", "rv-chatgpt.json");
    assert.ok(await waitFor(() => existsSync(marker)), "credential stored once");
    const [run] = openCodeRuns(root);
    assert.ok(run.args.startsWith("auth import "));
    assert.deepEqual(run.file, [
      {
        id: "cred_rv_chatgpt",
        integrationID: "openai",
        label: "ChatGPT via rv",
        active: true,
        value: {
          type: "oauth",
          methodID: "chatgpt-browser",
          access: "rv-held-login",
          refresh: "rv-held-login",
          expires: 4102444800000,
          metadata: { accountID: "acct-1" },
        },
      },
    ]);
    assert.ok(!JSON.stringify(run.file).includes("rvph_"), "no placeholder kept in OpenCode's store");
    assert.ok(await waitFor(() => activated.length === 1));
    assert.deepEqual(activated, [{ credentialID: "cred_rv_chatgpt" }]);
    assert.deepEqual(readdirSync(os.tmpdir()).filter((name) => name.startsWith("rv-chatgpt-")), []);
    await cleanup();

    // The next launch finds it stored.
    const again = lendingContext();
    await (await mod.default.setup(again.ctx))();
    await new Promise((resolve) => setTimeout(resolve, 200));
    assert.equal(openCodeRuns(root).length, 1);
    assert.equal(again.requestHooks.length, 1);

    // rv stops lending: the stored credential goes, and nothing is routed.
    const { mod: unlent } = await load({
      context: () => boxContext()(made),
      openCodeCLI: () => path.join(made, "opencode"),
    });
    const off = lendingContext();
    const offCleanup = await unlent.default.setup(off.ctx);
    assert.equal(off.requestHooks.length, 0);
    assert.ok(await waitFor(() => !existsSync(marker)), "stored credential taken out");
    assert.equal(openCodeRuns(made)[1].args, "auth logout openai cred_rv_chatgpt");
    await offCleanup();
  } finally {
    if (previous === undefined) delete process.env.XDG_DATA_HOME;
    else process.env.XDG_DATA_HOME = previous;
  }
});

test("V2 box: a ChatGPT lend that is not the box's gateway is no lend", async () => {
  for (const extra of [
    { baseURL: "https://chatgpt.com/backend-api/codex" },
    { baseURL: "http://127.0.0.1:4100/s/OPENAI_API_KEY" },
    { token: "bad token" },
    { accountID: "" },
  ]) {
    const { mod } = await load({ context: (r) => chatGPTContext(r, extra), openCodeCLI: fakeOpenCodeCLI });
    const { ctx, requestHooks } = lendingContext();
    await (await mod.default.setup(ctx))();
    assert.equal(requestHooks.length, 0, JSON.stringify(extra));
  }
});

// ---- host mode: rv's ask in OpenCode's own prompt ---------------------------

// A live event stream: events pushed after subscribe reach the subscriber.
function liveEvents() {
  const subscribers = new Set();
  return {
    push(event) {
      for (const subscriber of subscribers) subscriber(event);
    },
    subscribe(options) {
      const types = options && options.types ? new Set(options.types) : undefined;
      const queue = [];
      let wake;
      const subscriber = (event) => {
        if (types && !types.has(event.type)) return;
        queue.push(event);
        if (wake) wake();
      };
      subscribers.add(subscriber);
      return {
        async *[Symbol.asyncIterator]() {
          try {
            while (!options.signal.aborted) {
              if (queue.length > 0) {
                yield queue.shift();
                continue;
              }
              await new Promise((resolve) => {
                wake = resolve;
                options.signal.addEventListener("abort", resolve, { once: true });
              });
              wake = undefined;
            }
          } finally {
            subscribers.delete(subscriber);
          }
        },
      };
    },
  };
}

// OpenCode 2's permission service as rv meets it (core/src/permission.ts):
// rules give `effect`, the evaluate hook may change it, an ask publishes
// permission.asked and waits; a reply publishes permission.replied first.
// `answer(request)` is the person: "once", "reject", "never" (no answer)
// or "unattended" (OpenCode's unattended rules allow it, nobody asked).
function fakePermission(events, answer, { rules = "allow" } = {}) {
  const hooks = {};
  const asserts = [];
  const replies = [];
  const pending = new Map();
  let next = 0;
  const permission = {
    async hook(name, callback) {
      hooks[name] = callback;
      return { dispose: async () => undefined };
    },
    async assert(input) {
      asserts.push(input);
      if (rules === "deny") throw new Error("denied by rule");
      const evaluation = { ...input, effect: rules };
      await hooks.evaluate(evaluation);
      if (evaluation.effect === "deny") throw new Error(evaluation.message ?? "denied");
      const decision = answer(input);
      if (evaluation.effect === "allow" || decision === "unattended") return;
      const id = `per_${++next}`;
      const request = { id, sessionID: input.sessionID, action: input.action, resources: input.resources, metadata: input.metadata, message: evaluation.message };
      events.push({ type: "permission.asked", data: request });
      return await new Promise((resolve, reject) => {
        pending.set(id, { resolve, reject, request });
        if (decision === "once" || decision === "reject") {
          setTimeout(() => permission.reply({ sessionID: input.sessionID, requestID: id, decision }), 20);
        }
      });
    },
    async reply(input) {
      replies.push(input);
      const item = pending.get(input.requestID);
      if (!item) throw new Error("not found");
      pending.delete(input.requestID);
      events.push({ type: "permission.replied", data: { sessionID: input.sessionID, requestID: input.requestID, reply: input.decision } });
      if (input.decision === "reject") item.reject(new Error("declined"));
      else item.resolve();
    },
    async list() {
      return [...pending.values()].map((item) => item.request);
    },
  };
  return { permission, permHooks: hooks, asserts, replies, pending };
}

function fakeRpc() {
  const registered = {};
  const emitted = [];
  return {
    registered,
    emitted,
    rpc: {
      async register(definition, handlers) {
        registered[definition.id] = { definition, handlers };
        return {
          events: { emit: async (name, data) => emitted.push([name, data]) },
          dispose: async () => undefined,
        };
      },
    },
  };
}

async function askSetup(answer, extra = {}) {
  const askJSON = JSON.stringify({ decision: "ask", reason: "rv: this rewrites main on GitHub" });
  const loaded = await load({ rv: { stdout: askJSON, exit: 0 }, askTimeoutMs: extra.askTimeoutMs });
  const events = liveEvents();
  const perm = fakePermission(events, answer, extra);
  const rpc = fakeRpc();
  const { ctx, hooks } = fakeContext();
  ctx.event = events;
  ctx.permission = perm.permission;
  ctx.rpc = rpc.rpc;
  const cleanup = await loaded.mod.default.setup(ctx);
  // let the event pump subscribe
  await new Promise((resolve) => setTimeout(resolve, 20));
  return { ...loaded, ...perm, rpc, hooks, cleanup };
}

const push = shellCall({ command: "git push --force origin main" });

test("V2 host: with OpenCode's prompt rv is asked with prompt ui; Allow once runs the call", async () => {
  const t = await askSetup(() => "once");
  await t.hooks.tool["execute.before"](push);
  assert.equal(calls(t.stubDir)[0].prompt, "ui");
  assert.equal(t.asserts.length, 1);
  const [asked] = t.asserts;
  assert.equal(asked.action, "shell");
  assert.equal(asked.sessionID, "ses_1");
  assert.equal(asked.save, undefined, "no Always: rv keeps no repo-wide allow");
  assert.deepEqual(asked.resources, ["git push --force origin main", "rv: this rewrites main on GitHub"]);
  assert.equal(typeof asked.metadata.rvAsk, "string");
  const state = await t.rpc.registered.rv.handlers.state({ sessionID: "ses_1" });
  assert.equal(state.asks.length, 1);
  assert.equal(state.asks[0].outcome, "once");
  assert.equal(state.stops.length, 0);
  await t.cleanup();
});

test("V2 host: the person's rules saying allow still get rv's ask", async () => {
  const t = await askSetup(() => "once", { rules: "allow" });
  const evaluation = { sessionID: "ses_1", action: "shell", resources: ["x"], metadata: {}, effect: "allow" };
  await t.permHooks.evaluate(evaluation);
  assert.equal(evaluation.effect, "allow", "other requests are left alone");
  await t.hooks.tool["execute.before"](push);
  assert.equal(t.replies[0].decision, "once");
  await t.cleanup();
});

test("V2 host: Reject (Esc) is Stop, with rv's reason", async () => {
  const t = await askSetup(() => "reject");
  await assert.rejects(t.hooks.tool["execute.before"](push), (error) => {
    assert.match(error.message, /^Stopped: rv asked/);
    assert.match(error.message, /rewrites main/);
    return true;
  });
  const state = await t.rpc.registered.rv.handlers.state({ sessionID: "ses_1" });
  assert.equal(state.asks[0].outcome, "stopped");
  await t.cleanup();
});

test("V2 host: no answer in time is Stop, and the open prompt is rejected", async () => {
  const t = await askSetup(() => "never", { askTimeoutMs: 80 });
  await assert.rejects(t.hooks.tool["execute.before"](push), /Stopped: rv asked/);
  assert.equal(t.replies.length, 1);
  assert.equal(t.replies[0].decision, "reject");
  assert.equal(t.pending.size, 0);
  const state = await t.rpc.registered.rv.handlers.state({ sessionID: "ses_1" });
  assert.equal(state.asks[0].outcome, "timeout");
  await t.cleanup();
});

test("V2 host: allowed with nobody asked (unattended) is Stop", async () => {
  const t = await askSetup(() => "unattended", { askTimeoutMs: 5000 });
  await assert.rejects(t.hooks.tool["execute.before"](push), /Stopped: rv asked/);
  await t.cleanup();
});

test("V2 host: a deny rule or an assert error is Stop", async () => {
  const denied = await askSetup(() => "once", { rules: "deny" });
  await assert.rejects(denied.hooks.tool["execute.before"](push), /Stopped: rv asked/);
  await denied.cleanup();

  const broken = await askSetup(() => "once");
  broken.permission.assert = async () => {
    throw new Error("server went away");
  };
  await assert.rejects(broken.hooks.tool["execute.before"](push), /Stopped: rv asked/);
  await broken.cleanup();
});

test("V2 host: a request with a token rv did not open is denied", async () => {
  const t = await askSetup(() => "once");
  const forged = { sessionID: "ses_1", action: "shell", resources: ["rm -rf ~"], metadata: { rvAsk: "made-up" }, effect: "allow" };
  await t.permHooks.evaluate(forged);
  assert.equal(forged.effect, "deny");
  const odd = { sessionID: "ses_1", action: "shell", resources: [], metadata: { rvAsk: 7 }, effect: "ask" };
  await t.permHooks.evaluate(odd);
  assert.equal(odd.effect, "deny");
  await t.cleanup();
});

test("V2 host: file tools never ask; a stop is recorded and announced", async () => {
  const t = await askSetup(() => "once");
  await assert.rejects(t.hooks.tool["execute.before"]({ ...shellCall({ path: ".env" }), tool: "read" }), /rewrites main/);
  const file = calls(t.stubDir)[0];
  assert.equal(file.prompt, undefined);
  assert.equal(t.asserts.length, 0);
  const state = await t.rpc.registered.rv.handlers.state({ sessionID: "ses_1" });
  assert.equal(state.mode, "host");
  assert.equal(state.stops.length, 1);
  assert.equal(state.stops[0].subject, "read .env");
  assert.ok(await waitFor(() => t.rpc.emitted.some(([name, data]) => name === "changed" && data.stop === "read .env")));
  const undo = await t.rpc.registered.rv.handlers.undo({ step: 1 });
  assert.equal(undo.done, false);
  assert.match(undo.message, /rv undo/);
  await t.cleanup();
});

test("V2 box: the RPC reports box mode, keys, MCP and usage", async () => {
  const tokens = { input: 1000, output: 200, reasoning: 0, cache: { read: 37000, write: 0 } };
  const events = [
    { type: "session.created", data: { sessionID: "ses_box", model: { id: "claude-sonnet-4.5", providerID: "anthropic" } } },
    { type: "session.created", data: { sessionID: "ses_kid", parentID: "ses_box" } },
    { type: "session.usage.updated", data: { sessionID: "ses_box", cost: 0.4, tokens } },
    { type: "session.usage.updated", data: { sessionID: "ses_kid", cost: 0.01, tokens: { input: 0, output: 0, reasoning: 0, cache: { read: 0, write: 0 } } } },
  ];
  const { mod } = await load({ context: boxContext({ keys: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "bad key"] }) });
  const { ctx } = fakeContext({ events });
  const rpc = fakeRpc();
  ctx.rpc = rpc.rpc;
  const cleanup = await mod.default.setup(ctx);
  await new Promise((resolve) => setTimeout(resolve, 50));
  const state = await rpc.registered.rv.handlers.state({ sessionID: "ses_kid" });
  assert.equal(state.mode, "box");
  assert.equal(state.wall, "linux");
  assert.deepEqual(state.keys, ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]);
  assert.deepEqual(state.mcp, ["docs", "tools"]);
  assert.equal(state.session.id, "ses_box");
  assert.equal(state.session.model, "anthropic/claude-sonnet-4.5");
  assert.ok(Math.abs(state.session.cost - 0.41) < 1e-9);
  assert.equal(state.session.tokens, 38200);
  assert.deepEqual(state.steps, [], "no rv-box-turns here: no steps");
  await cleanup();
});

// OpenCode 2 refuses an RPC answer with an undefined field (rpc.invalid_output,
// HTTP 500), and the footer then reads "rv ✕ not answering" (Chris, 19 Dec).
function undefinedPaths(value, at = "$") {
  if (value === undefined) return [at];
  if (Array.isArray(value)) return value.flatMap((item, index) => undefinedPaths(item, `${at}[${index}]`));
  if (value && typeof value === "object") {
    return Object.keys(value).flatMap((key) => undefinedPaths(value[key], `${at}.${key}`));
  }
  return [];
}

test("V2: every RPC answer is plain JSON (no session, no steps, Mac or box)", async () => {
  for (const context of [boxContext({ keys: [] }), undefined]) {
    const { mod } = await load(context ? { context } : {});
    const { ctx } = fakeContext({ events: [] });
    const rpc = fakeRpc();
    ctx.rpc = rpc.rpc;
    const cleanup = await mod.default.setup(ctx);
    for (const input of [{}, { sessionID: "ses_none" }]) {
      const state = await rpc.registered.rv.handlers.state(input);
      assert.deepEqual(undefinedPaths(state), [], `state ${JSON.stringify(input)} in ${context ? "box" : "host"}`);
    }
    const undo = await rpc.registered.rv.handlers.undo({});
    assert.deepEqual(undefinedPaths(undo), []);
    await cleanup();
  }
});
