// rv's OpenCode 2 TUI part (Sources/RVHooks/Resources/hosts/rv-tui.js),
// loaded with fake `@opentui/solid` and `solid-js` and a fake TUI context
// (packages/plugin/src/tui/context.ts: ui.slot, ui.toast, ui.dialog,
// keymap.layer, client.rpc).
//
// Run: node --test Tests/RVHooksTests/Fixtures/adapters/opencode-v2-tui.test.mjs

import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const tuiSource = path.resolve(
  process.env.RV_OPENCODE_TEMPLATE ? path.dirname(process.env.RV_OPENCODE_TEMPLATE) : path.resolve(here, "../../../../Sources/RVHooks/Resources/hosts"),
  "rv-tui.js",
);

// Solid's universal renderer as plain objects: an element keeps its props
// and its inserted children; a function child is re-read on every draw,
// which is how a reactive insert behaves.
const FAKE_SOLID = `
export function createElement(tag) { return { tag, props: {}, children: [] }; }
export function setProp(node, name, value) { node.props[name] = value; }
export function insert(parent, value) { parent.children.push(value); }
`;
const FAKE_SOLID_JS = `
export function createSignal(initial) {
  let value = initial;
  return [() => value, (next) => { value = typeof next === "function" ? next(value) : next; return value; }];
}
`;

let counter = 0;

// Every folder the tests make is gone when they end.
const made = [];
after(() => {
  for (const dir of made) rmSync(dir, { recursive: true, force: true, maxRetries: 5 });
});
function tempDir(prefix) {
  const dir = mkdtempSync(path.join(os.tmpdir(), prefix));
  made.push(dir);
  return dir;
}
async function loadTui() {
  const root = tempDir("rv-oc2-tui-");
  const solid = path.join(root, "node_modules", "@opentui", "solid");
  const solidJs = path.join(root, "node_modules", "solid-js");
  mkdirSync(solid, { recursive: true });
  mkdirSync(solidJs, { recursive: true });
  writeFileSync(path.join(solid, "package.json"), JSON.stringify({ name: "@opentui/solid", type: "module", main: "index.js" }));
  writeFileSync(path.join(solid, "index.js"), FAKE_SOLID);
  writeFileSync(path.join(solidJs, "package.json"), JSON.stringify({ name: "solid-js", type: "module", main: "index.js" }));
  writeFileSync(path.join(solidJs, "index.js"), FAKE_SOLID_JS);
  writeFileSync(path.join(root, "package.json"), JSON.stringify({ type: "module" }));
  const file = path.join(root, "tui.js");
  copyFileSync(tuiSource, file);
  return await import(`${pathToFileURL(file).href}?n=${++counter}`);
}

// The text a drawn element shows, one string per line element.
function lines(node) {
  const out = [];
  const walk = (value) => {
    if (typeof value === "function") return walk(value());
    if (Array.isArray(value)) return value.forEach(walk);
    if (value && value.tag === "text") {
      out.push(spanText(value));
      return;
    }
    if (value && value.children) value.children.forEach(walk);
  };
  walk(node);
  return out;
}

function spanText(node) {
  const flat = (value) => {
    if (typeof value === "function") return flat(value());
    if (Array.isArray(value)) return value.map(flat).join("");
    if (typeof value === "string") return value;
    if (value && value.children) return value.children.map(flat).join("");
    return "";
  };
  return flat(node.children);
}

function spans(node) {
  const out = [];
  const walk = (value) => {
    if (typeof value === "function") return walk(value());
    if (Array.isArray(value)) return value.forEach(walk);
    if (value && value.tag === "span") out.push({ text: value.children.join(""), style: value.props.style });
    else if (value && value.children) value.children.forEach(walk);
  };
  walk(node);
  return out;
}

const NOW = 1_800_000_000_000;

const boxState = {
  mode: "box",
  wall: "linux",
  keys: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"],
  mcp: ["wax", "linear"],
  session: { id: "ses_1", model: "anthropic/claude-sonnet-4.5", startedAt: NOW - 252_000, cost: 0.41, tokens: 38200, turns: 5 },
  steps: [
    { step: 5, at: 5, kind: "turn", files: 0, names: "", cost: 0.03, tools: { shell: 1 } },
    { step: 4, at: 4, kind: "turn", files: 0, names: "", cost: 0.05, tools: { shell: 20 } },
    { step: 3, at: 3, kind: "turn", files: 2, names: "src/auth/session.ts, test/login.spec.ts", cost: 0.19, tools: {} },
    { step: 2, at: 2, kind: "turn", files: 1, names: "session.ts", cost: 0.06, tools: {} },
    { step: 1, at: 1, kind: "turn", files: 0, names: "", tools: {} },
  ],
  stops: [{ subject: "cat ~/.npmrc", reason: "✕ rv stopped this   cat ~/.npmrc (core.secrets:npmrc)\nwhy     a known secret file", at: NOW - 120_000 }],
  asks: [{ subject: "git push", reason: "rv: push to GitHub", outcome: "once", at: NOW - 60_000 }],
};

test("footer: rv pi's shape, with stops and $", async () => {
  const tui = await loadTui();
  assert.equal(tui.plain(tui.footerLine(boxState)), "◆ rv · box · 3 keys · undo 5 · 1 stop · $0.41");
  assert.equal(tui.plain(tui.footerLine({ mode: "host", keys: [], stops: [], asks: [] })), "◆ rv · guarding");
  assert.equal(
    tui.plain(tui.footerLine({ mode: "box", keys: ["ANTHROPIC_API_KEY"], steps: [], stops: [], asks: [], session: { cost: 0.004 } })),
    "◆ rv · box · 1 key · undo 0 · <$0.01",
  );
  // A guard that does not answer is never shown as guarding.
  assert.equal(tui.plain(tui.footerLine({ unavailable: true })), "◆ rv ✕ not answering");
  const [brand, rest] = tui.footerLine(boxState);
  assert.equal(brand.bold, true);
  assert.equal(rest.fg, tui.INK.grey);
});

test("tokens: just under a million reads in millions", async () => {
  const tui = await loadTui();
  assert.deepEqual([999949, 999950, 1200000].map(tui.formatTokens), ["999.9k", "1.0M", "1.2M"]);
});

test("panel: rows from the run state, newest step first", async () => {
  const tui = await loadTui();
  const text = tui.panelLines(boxState, NOW).map(tui.plain);
  assert.deepEqual(text, [
    "◆ rv",
    "✓ Linux micro-VM · your Mac is outside",
    "✓ 3 keys held · Anthropic, OpenAI, Gemini",
    "✓ MCP via rv · wax, linear",
    "",
    "This run",
    "$0.41 · 38.2k tokens · 4m 12s",
    "",
    "Steps · undo goes back to before a step",
    "5  shell  $0.03",
    "4  shell ×20  $0.05",
    "3  edit 2 files  $0.19",
    "2  edit session.ts  $0.06",
    "1  turn",
    "> Undo step 5: /rv undo 5 or rv undo",
    "",
    "Stopped and asked",
    "◐ git push · allowed once",
    "✕ cat ~/.npmrc · 2m ago",
    "",
    "Live in rv term too",
  ]);
  const lines = tui.panelLines(boxState, NOW);
  const undoHint = lines.find((line) => tui.plain(line).startsWith("> Undo"));
  assert.deepEqual(undoHint.filter((part) => part.fg === tui.INK.blue).map((part) => part.text), ["/rv undo 5", "rv undo"]);
  const stop = lines.find((line) => tui.plain(line).startsWith("✕"));
  assert.equal(stop[0].fg, tui.INK.red);
  const ask = lines.find((line) => tui.plain(line).startsWith("◐"));
  assert.equal(ask[0].fg, tui.INK.amber);
});

test("panel: on the Mac, guarding this Mac and undo in a terminal; cage wall", async () => {
  const tui = await loadTui();
  const host = tui.panelLines({ mode: "host", keys: [], stops: [], asks: [] }, NOW).map(tui.plain);
  assert.deepEqual(host.slice(0, 4), ["◆ rv", "✓ guarding this Mac", "", "> Undo: rv undo in a terminal"]);
  const cage = tui.panelLines({ ...boxState, wall: "cage" }, NOW).map(tui.plain);
  assert.equal(cage[1], "✓ Mac cage · writes stay in the box");
  const down = tui.panelLines({ unavailable: true }, NOW).map(tui.plain);
  assert.equal(down[1], "✕ rv's guard is not answering here");
});

test("agent text cannot draw outside its line", async () => {
  const tui = await loadTui();
  const state = { ...boxState, stops: [{ subject: "echo \u001b[2J\nfake ✓ line", reason: "x", at: NOW }], asks: [] };
  const text = tui.panelLines(state, NOW).map(tui.plain);
  const row = text.find((line) => line.startsWith("✕"));
  assert.equal(row.includes("\u001b"), false);
  assert.equal(row.includes("\n"), false);
});

test("/rv parses its verbs; anything else shows usage", async () => {
  const tui = await loadTui();
  assert.deepEqual(tui.parseCommand("undo"), { verb: "undo" });
  assert.deepEqual(tui.parseCommand(" undo 3 "), { verb: "undo", step: 3 });
  assert.deepEqual(tui.parseCommand("undo 0"), { verb: "usage" });
  assert.deepEqual(tui.parseCommand("undo three"), { verb: "usage" });
  assert.deepEqual(tui.parseCommand("undo 3; rm -rf ~"), { verb: "usage" });
  for (const verb of ["why", "log", "keys", "cost", "panel"]) assert.deepEqual(tui.parseCommand(verb), { verb });
  assert.deepEqual(tui.parseCommand(""), { verb: "usage" });
  const usage = tui.usageText();
  for (const verb of ["/rv undo [step]", "/rv why", "/rv log", "/rv keys", "/rv cost", "/rv panel"]) assert.ok(usage.includes(verb));
});

test("/rv why, log, keys and cost read the run state", async () => {
  const tui = await loadTui();
  const why = tui.commandText("why", boxState, NOW);
  assert.match(why.message, /^◐ Asked git push\nrv: push to GitHub/);
  assert.match(tui.commandText("why", { ...boxState, asks: [] }, NOW).message, /^✕ Stopped cat ~\/\.npmrc\n✕ rv stopped this/);
  assert.match(tui.commandText("log", boxState, NOW).message, /✕ cat ~\/\.npmrc · 2m ago/);
  assert.match(tui.commandText("keys", boxState, NOW).message, /ANTHROPIC_API_KEY {2}Anthropic/);
  assert.match(tui.commandText("keys", boxState, NOW).message, /stand-ins only/);
  assert.equal(tui.commandText("cost", boxState, NOW).message, "This run: $0.41 · 38.2k tokens · 4m 12s\nanthropic/claude-sonnet-4.5");
  assert.match(tui.commandText("why", { unavailable: true }).message, /not answering/);
});

test("a stop toast: 4 seconds, ✕ rv stopped <cmd>, > Why: /rv why", async () => {
  const tui = await loadTui();
  assert.deepEqual(tui.stopToast("rm -rf ~/.config"), {
    title: "✕ rv stopped rm -rf ~/.config",
    message: "> Why: /rv why",
    variant: "error",
    duration: 4000,
  });
});

// A fake TUI context: the APIs setup uses.
function fakeContext(state, { rpc = true } = {}) {
  const slots = [];
  const toasts = [];
  const alerts = [];
  const confirms = [];
  const layers = [];
  const calls = [];
  let changed;
  const client = rpc
    ? {
        rpc(definition) {
          assert.equal(definition.id, "rv");
          return {
            async state(input) {
              calls.push(["state", input]);
              return typeof state === "function" ? state(input) : state;
            },
            async undo(input) {
              calls.push(["undo", input]);
              return { done: true, undone: 3, message: `Files are back to before step ${input.step}.` };
            },
            events: {
              on(name, handler) {
                assert.equal(name, "changed");
                changed = handler;
                return () => {
                  changed = undefined;
                };
              },
            },
          };
        },
      }
    : {};
  const context = {
    location: { directory: "/tmp/ws" },
    client,
    ui: {
      slot(claim) {
        slots.push(claim);
        return () => undefined;
      },
      toast: { show: (options) => toasts.push(options) },
      dialog: {
        alert: async (options) => alerts.push(options),
        confirm: async (options) => {
          confirms.push(options);
          return true;
        },
      },
      router: { current: () => ({ type: "session", sessionID: "ses_1" }) },
    },
    keymap: { layer: (factory) => layers.push(factory()) },
  };
  return { context, slots, toasts, alerts, confirms, layers, calls, fire: (data) => changed && changed({ data }) };
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 20));

test("setup: slots, the /rv command and a toast on each stop", async () => {
  const tui = await loadTui();
  assert.equal(tui.default.id, "rv");
  const fake = fakeContext(boxState);
  const cleanup = await tui.default.setup(fake.context);
  assert.deepEqual(
    fake.slots.map((slot) => slot.append),
    ["prompt.footer.status", "home.footer.status", "sidebar.content"],
  );
  const footer = fake.slots[0].render({ sessionID: "ses_1", mode: "normal", showDetails: false });
  assert.deepEqual(lines(footer), ["◆ rv"], "nothing claimed before the server part answers");
  await settle();
  assert.deepEqual(lines(footer), ["◆ rv · box · 3 keys · undo 5 · 1 stop · $0.41"]);
  const brand = spans(footer)[0];
  assert.equal(brand.text, "◆ rv");
  assert.equal(brand.style.bold, true);
  const panel = fake.slots[2].render({ sessionID: "ses_1" });
  lines(panel);
  await settle();
  assert.equal(lines(panel)[1], "✓ Linux micro-VM · your Mac is outside");

  const commands = fake.layers[0].commands;
  const slash = commands.find((command) => command.slash);
  assert.deepEqual(slash.slash, { name: "rv", arguments: true });
  assert.deepEqual(
    commands.filter((command) => command.palette).map((command) => command.id),
    ["rv.undo", "rv.why", "rv.log", "rv.keys", "rv.cost", "rv.panel"],
  );

  fake.fire({ sessionID: "ses_1", stop: "rm -rf ~/.config" });
  assert.deepEqual(fake.toasts.at(-1), tui.stopToast("rm -rf ~/.config"));
  fake.fire({ sessionID: "ses_1" });
  assert.equal(fake.toasts.length, 1, "only a stop toasts");

  await slash.run("why");
  assert.match(fake.alerts.at(-1).message, /Asked git push/);
  await slash.run("panel");
  assert.deepEqual(lines(panel), [], "/rv panel hides the panel");
  await slash.run("panel");
  assert.ok(lines(panel).length > 0);

  await slash.run("undo 3");
  assert.match(fake.confirms.at(-1).message, /before step 3/);
  assert.deepEqual(fake.calls.find(([name]) => name === "undo"), ["undo", { step: 3 }]);
  assert.match(fake.toasts.at(-1).message, /^✓ Files are back to before step 3/);
  await cleanup();
});

test("setup: on the Mac /rv undo points at the terminal and runs nothing", async () => {
  const tui = await loadTui();
  const fake = fakeContext({ mode: "host", keys: [], stops: [], asks: [] });
  const cleanup = await tui.default.setup(fake.context);
  const slash = fake.layers[0].commands.find((command) => command.slash);
  await slash.run("undo");
  assert.match(fake.alerts.at(-1).message, /rv undo/);
  assert.equal(fake.calls.some(([name]) => name === "undo"), false);
  await cleanup();
});

test("setup: no server part, or an RPC error, shows rv as not answering", async () => {
  const tui = await loadTui();
  for (const fake of [
    fakeContext(undefined, { rpc: false }),
    fakeContext(() => {
      throw new Error("rpc.method_not_found");
    }),
  ]) {
    const cleanup = await tui.default.setup(fake.context);
    const footer = fake.slots[0].render({ sessionID: "ses_1" });
    lines(footer);
    await settle();
    assert.deepEqual(lines(footer), ["◆ rv ✕ not answering"]);
    await cleanup();
  }
});
