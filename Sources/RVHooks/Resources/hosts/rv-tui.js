// rv in OpenCode 2's terminal UI (`@opencode/cli` 2.5.1): the TUI part of
// rv's plugin, `tui.js` beside the server part. It shows; it never decides.
// The server part (rv-guard.js) gates every call and keeps this run's state;
// this part reads that state over the plugin RPC `rv` and draws:
//
//   sidebar.content         the rv panel: walls, keys, MCP, this run,
//                           undo steps, stops and asks
//   prompt.footer.status    ◆ rv · box · 3 keys · undo 5 · 1 stop · $0.41
//   home.footer.status      the same, without a session
//   /rv                     undo [step] · why · log · keys · cost · panel
//   a stop                  a 4 s toast: ✕ rv stopped <cmd>  > Why: /rv why
//
// Plain JavaScript, no JSX: OpenCode loads this file as it is (there is no
// build step) and maps `@opentui/solid` and `solid-js` to its own copies
// (`@opentui/solid/runtime-plugin-support`), so elements are made with
// Solid's universal renderer calls, the code a JSX compile would emit.
import { createElement, insert, setProp } from "@opentui/solid";
import { createSignal } from "solid-js";

// Same definition as the server part's RV_RPC (rv-guard.js.tmpl).
export const RV_RPC = {
  id: "rv",
  methods: {
    state: {
      input: {
        type: "object",
        properties: { sessionID: { type: "string", maxLength: 200 } },
        additionalProperties: false,
      },
      output: { type: "object" },
    },
    undo: {
      input: {
        type: "object",
        properties: { step: { type: "integer", minimum: 1, maximum: 1000 } },
        additionalProperties: false,
      },
      output: { type: "object" },
    },
  },
  events: {
    changed: {
      schema: {
        type: "object",
        properties: { sessionID: { type: "string" }, stop: { type: "string" } },
        additionalProperties: false,
      },
    },
  },
};

// ── rv ink ────────────────────────────────────────────────────────────────
// Grey for details, blue for what you can type, green ✓, amber ◐, red ✕,
// bold ◆ rv. Text without an ink takes OpenCode's own text colour.
export const INK = {
  grey: "#808080",
  blue: "#5fafff",
  green: "#5faf5f",
  amber: "#d7af5f",
  red: "#d75f5f",
};

const BRAND = "◆ rv";
const DONE = "✓";
const STOP = "✕";
const ASK = "◐";
const TOAST_MS = 4000;
const TICK_MS = 5000;

const PROVIDERS = {
  ANTHROPIC_API_KEY: "Anthropic",
  OPENAI_API_KEY: "OpenAI",
  GEMINI_API_KEY: "Gemini",
  GOOGLE_API_KEY: "Gemini",
  OPENROUTER_API_KEY: "OpenRouter",
  GROQ_API_KEY: "Groq",
  TOGETHER_API_KEY: "Together",
  CEREBRAS_API_KEY: "Cerebras",
};

const VERBS = [
  ["undo", "[step]", "put files back to before a step"],
  ["why", "", "why the last stop or ask happened"],
  ["log", "", "this run's stops, asks and steps"],
  ["keys", "", "keys this box holds (stand-ins only)"],
  ["cost", "", "tokens and $ for this run"],
  ["panel", "", "show or hide the rv panel"],
];

// A segment is { text, fg?, bold? }; a line is an array of segments.
const seg = (text, fg, bold) => ({ text, fg, bold });
const grey = (text) => seg(text, INK.grey);
const blue = (text) => seg(text, INK.blue);

export function plain(line) {
  return line.map((part) => part.text).join("");
}

// Text from the server or the agent, made safe for one terminal line.
function clean(value, max = 120) {
  const text = String(value ?? "")
    .replace(/[\u0000-\u001f\u007f-\u009f]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  return text.length <= max ? text : `${text.slice(0, max - 1)}…`;
}

export function formatTokens(count) {
  // From 999950 the thousands would round to "1000.0k".
  if (count >= 999950) return `${(count / 1000000).toFixed(1)}M`;
  if (count >= 1000) return `${(count / 1000).toFixed(1)}k`;
  return String(Math.round(count));
}

export function formatCost(cost) {
  return cost < 0.01 ? "<$0.01" : `$${cost.toFixed(2)}`;
}

export function formatDuration(ms) {
  const seconds = Math.max(0, Math.round(ms / 1000));
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  if (minutes < 60) return `${minutes}m ${seconds % 60}s`;
  return `${Math.floor(minutes / 60)}h ${minutes % 60}m`;
}

function ago(at, now) {
  const seconds = Math.max(0, Math.round((now - at) / 1000));
  if (seconds < 60) return "just now";
  const minutes = Math.floor(seconds / 60);
  return minutes < 60 ? `${minutes}m ago` : `${Math.floor(minutes / 60)}h ago`;
}

function list(value) {
  return Array.isArray(value) ? value : [];
}

export function keyNames(keys) {
  return [...new Set(list(keys).map((key) => PROVIDERS[key] ?? clean(key, 32)))];
}

function plural(count, one, many) {
  return `${count} ${count === 1 ? one : many}`;
}

// ── the footer ────────────────────────────────────────────────────────────
// rv pi's status shape (rv · box · N keys · undo T, then $), with stops.
export function footerLine(state) {
  if (!state || state.unavailable) {
    return [seg(BRAND, undefined, true), seg(` ${STOP} not answering`, INK.red)];
  }
  // Nothing is claimed before the server part has answered.
  if (state.loading) return [seg(BRAND, undefined, true)];
  const parts = [];
  if (state.mode === "box") {
    parts.push("box", plural(list(state.keys).length, "key", "keys"));
    if (Array.isArray(state.steps)) parts.push(`undo ${state.steps.length}`);
  } else {
    parts.push("guarding");
  }
  const stops = list(state.stops).length;
  if (stops > 0) parts.push(plural(stops, "stop", "stops"));
  const cost = state.session ? Number(state.session.cost) : 0;
  if (cost > 0) parts.push(formatCost(cost));
  return [seg(BRAND, undefined, true), grey(` · ${parts.join(" · ")}`)];
}

// ── the panel ─────────────────────────────────────────────────────────────
function wallRow(state) {
  if (state.mode !== "box") return [seg(DONE, INK.green), seg(" guarding this Mac")];
  if (state.wall === "cage") {
    return [seg(DONE, INK.green), seg(" Mac cage"), grey(" · writes stay in the box")];
  }
  return [seg(DONE, INK.green), seg(" Linux micro-VM"), grey(" · your Mac is outside")];
}

function stepSummary(step) {
  const names = clean(step.names, 60);
  if (step.files === 1 && names) return `edit ${names}`;
  if (step.files > 1) return `edit ${step.files} files`;
  const tools = Object.entries(step.tools ?? {}).sort((a, b) => b[1] - a[1]);
  if (tools.length > 0) return tools[0][1] > 1 ? `${clean(tools[0][0], 20)} ×${tools[0][1]}` : clean(tools[0][0], 20);
  return clean(step.kind, 20) || "turn";
}

export function panelLines(state, now = Date.now()) {
  if (!state || state.unavailable) {
    return [
      [seg(BRAND, undefined, true)],
      [seg(STOP, INK.red), seg(" rv's guard is not answering here")],
      [grey("> Check it: "), blue("rv doctor")],
    ];
  }
  if (state.loading) return [[seg(BRAND, undefined, true)]];
  const lines = [[seg(BRAND, undefined, true)], wallRow(state)];
  if (state.mode === "box") {
    const keys = keyNames(state.keys);
    if (keys.length > 0) {
      lines.push([seg(DONE, INK.green), seg(` ${plural(list(state.keys).length, "key", "keys")} held`), grey(` · ${keys.join(", ")}`)]);
    }
    const mcp = list(state.mcp).map((name) => clean(name, 32));
    if (mcp.length > 0) lines.push([seg(DONE, INK.green), seg(" MCP via rv"), grey(` · ${mcp.join(", ")}`)]);
  }
  const session = state.session;
  if (session) {
    lines.push([], [grey("This run")]);
    const tail = [];
    if (Number(session.tokens) > 0) tail.push(`${formatTokens(Number(session.tokens))} tokens`);
    if (Number(session.startedAt) > 0) tail.push(formatDuration(now - Number(session.startedAt)));
    lines.push([seg(formatCost(Number(session.cost) || 0)), grey(tail.length > 0 ? ` · ${tail.join(" · ")}` : "")]);
  }
  const steps = list(state.steps);
  if (state.mode === "box" && steps.length > 0) {
    lines.push([], [grey("Steps · undo goes back to before a step")]);
    const width = String(steps[0].step).length;
    for (const step of steps) {
      const row = [grey(`${String(step.step).padStart(width)}  `), seg(stepSummary(step))];
      if (typeof step.cost === "number") row.push(grey(`  ${formatCost(step.cost)}`));
      lines.push(row);
    }
    const newest = steps[0].step;
    lines.push([grey(`> Undo step ${newest}: `), blue(`/rv undo ${newest}`), grey(" or "), blue("rv undo")]);
  } else if (state.mode !== "box") {
    lines.push([], [grey("> Undo: "), blue("rv undo"), grey(" in a terminal")]);
  }
  const moments = [
    ...list(state.stops).map((stop) => ({ ...stop, kind: "stop" })),
    ...list(state.asks).map((ask) => ({ ...ask, kind: "ask" })),
  ].sort((a, b) => b.at - a.at);
  if (moments.length > 0) {
    lines.push([], [grey("Stopped and asked")]);
    for (const moment of moments.slice(0, 6)) {
      const subject = clean(moment.subject, 40) || "a call";
      if (moment.kind === "stop") {
        lines.push([seg(STOP, INK.red), seg(` ${subject}`), grey(` · ${ago(moment.at, now)}`)]);
      } else {
        const said = moment.outcome === "once" ? "allowed once" : moment.outcome === "timeout" ? "no answer, stopped" : "stopped";
        lines.push([seg(ASK, INK.amber), seg(` ${subject}`), grey(` · ${said}`)]);
      }
    }
  }
  lines.push([], [grey("Live in "), blue("rv term"), grey(" too")]);
  return lines;
}

// ── /rv ───────────────────────────────────────────────────────────────────
export function parseCommand(input) {
  const words = String(input ?? "").trim().split(/\s+/).filter(Boolean);
  const verb = (words[0] ?? "").toLowerCase();
  if (verb === "undo") {
    if (words.length === 1) return { verb };
    const step = Number(words[1]);
    return Number.isInteger(step) && step >= 1 && step <= 1000 && words.length === 2 ? { verb, step } : { verb: "usage" };
  }
  if (["why", "log", "keys", "cost", "panel"].includes(verb) && words.length === 1) return { verb };
  return { verb: "usage" };
}

export function usageText() {
  return VERBS.map(([verb, rest, what]) => `/rv ${verb}${rest ? ` ${rest}` : ""}  ${what}`).join("\n");
}

function latest(state) {
  return [
    ...list(state && state.stops).map((stop) => ({ ...stop, kind: "stop" })),
    ...list(state && state.asks).map((ask) => ({ ...ask, kind: "ask" })),
  ].sort((a, b) => b.at - a.at)[0];
}

// What a verb shows: { title, message } for a dialog. Undo goes through
// `undo` in setup, which asks the server part.
export function commandText(verb, state, now = Date.now()) {
  if (!state || state.unavailable) {
    return { title: BRAND, message: "rv's guard is not answering in this OpenCode. Run rv doctor in a terminal." };
  }
  if (verb === "why") {
    const last = latest(state);
    if (!last) return { title: `${BRAND} why`, message: "Nothing stopped or asked in this run." };
    const head = last.kind === "stop" ? `${STOP} Stopped ${clean(last.subject, 80)}` : `${ASK} Asked ${clean(last.subject, 80)}`;
    const body = String(last.reason ?? "")
      .split(/\r?\n/)
      .map((line) => clean(line, 200))
      .filter(Boolean);
    return { title: `${BRAND} why`, message: [head, ...body, "", "In a terminal: rv why"].join("\n") };
  }
  if (verb === "log") {
    const rows = [];
    for (const moment of [
      ...list(state.stops).map((stop) => ({ ...stop, kind: "stop" })),
      ...list(state.asks).map((ask) => ({ ...ask, kind: "ask" })),
    ].sort((a, b) => b.at - a.at)) {
      const mark = moment.kind === "stop" ? STOP : ASK;
      rows.push(`${mark} ${clean(moment.subject, 80)} · ${ago(moment.at, now)}`);
    }
    for (const step of list(state.steps)) rows.push(`${step.step}  ${stepSummary(step)}`);
    if (rows.length === 0) rows.push("Nothing stopped, asked or changed yet.");
    return { title: `${BRAND} log`, message: [...rows, "", "In a terminal: rv log"].join("\n") };
  }
  if (verb === "keys") {
    if (state.mode !== "box") return { title: `${BRAND} keys`, message: "On this Mac OpenCode uses its own logins.\nIn a terminal: rv keys" };
    const keys = list(state.keys).map((key) => `${clean(key, 64)}  ${PROVIDERS[key] ?? ""}`.trim());
    const message = keys.length > 0 ? keys.join("\n") : "rv holds no keys for this box.";
    return { title: `${BRAND} keys`, message: `${message}\n\nThe box holds stand-ins only; the real keys stay with rv.` };
  }
  if (verb === "cost") {
    const session = state.session;
    if (!session) return { title: `${BRAND} cost`, message: "No run in this session yet." };
    const parts = [formatCost(Number(session.cost) || 0), `${formatTokens(Number(session.tokens) || 0)} tokens`];
    if (Number(session.startedAt) > 0) parts.push(formatDuration(now - Number(session.startedAt)));
    const model = session.model ? `\n${clean(session.model, 80)}` : "";
    return { title: `${BRAND} cost`, message: `This run: ${parts.join(" · ")}${model}` };
  }
  return { title: "/rv", message: usageText() };
}

export function stopToast(subject) {
  return {
    title: `${STOP} rv stopped ${clean(subject, 60) || "a call"}`,
    message: "> Why: /rv why",
    variant: "error",
    duration: TOAST_MS,
  };
}

// ── drawing ───────────────────────────────────────────────────────────────
function lineElement(line) {
  const text = createElement("text");
  const spans = (line.length > 0 ? line : [seg(" ")]).map((part) => {
    const span = createElement("span");
    const style = {};
    if (part.fg) style.fg = part.fg;
    if (part.bold) style.bold = true;
    setProp(span, "style", style);
    insert(span, part.text);
    return span;
  });
  insert(text, spans);
  return text;
}

export function drawLines(lines) {
  const box = createElement("box");
  setProp(box, "flexDirection", "column");
  insert(box, () => lines().map(lineElement));
  return box;
}

export function drawLine(line) {
  return drawLines(() => [line()]);
}

// ── setup ─────────────────────────────────────────────────────────────────
async function setup(context) {
  const ui = context && context.ui;
  if (!ui || typeof ui.slot !== "function") return undefined;
  const rv = makeClient(context);
  const [states, setStates] = createSignal({});
  const [tick, setTick] = createSignal(Date.now());
  const [shown, setShown] = createSignal(true);
  const cleanups = [];
  const key = (sessionID) => sessionID ?? "";

  const refresh = async (sessionID) => {
    let next;
    try {
      next = rv ? await rv.state(sessionID ? { sessionID } : {}, callOptions(context)) : undefined;
    } catch {
      next = undefined;
    }
    setStates((all) => ({ ...all, [key(sessionID)]: next && typeof next === "object" ? next : { unavailable: true } }));
  };
  const state = (sessionID) => {
    const all = states();
    if (!(key(sessionID) in all)) {
      void refresh(sessionID);
      return { loading: true };
    }
    return all[key(sessionID)];
  };
  const refreshAll = () => {
    for (const name of Object.keys(states())) void refresh(name || undefined);
  };

  const timer = setInterval(() => {
    setTick(Date.now());
    refreshAll();
  }, TICK_MS);
  if (typeof timer.unref === "function") timer.unref();
  cleanups.push(() => clearInterval(timer));

  if (rv && rv.events && typeof rv.events.on === "function") {
    try {
      cleanups.push(
        rv.events.on("changed", (event) => {
          const data = (event && event.data) || {};
          if (typeof data.stop === "string") ui.toast.show(stopToast(data.stop));
          refreshAll();
        }),
      );
    } catch {
      // the clock still refreshes
    }
  }

  const footer = (input) => drawLine(() => footerLine(state(input && input.sessionID)));
  cleanups.push(ui.slot({ append: "prompt.footer.status", render: footer }));
  cleanups.push(ui.slot({ append: "home.footer.status", render: () => drawLine(() => footerLine(state(undefined))) }));
  cleanups.push(
    ui.slot({
      append: "sidebar.content",
      render: (input) => drawLines(() => (shown() ? panelLines(state(input && input.sessionID), tick()) : [])),
    }),
  );

  const currentSession = () => {
    try {
      const route = ui.router && ui.router.current();
      return route && route.type === "session" ? route.sessionID : undefined;
    } catch {
      return undefined;
    }
  };
  const run = async (input) => {
    const command = parseCommand(input);
    const sessionID = currentSession();
    if (command.verb === "panel") {
      setShown(!shown());
      return;
    }
    if (command.verb === "undo") {
      await refresh(sessionID);
      await undo(context, rv, states()[key(sessionID)], command.step);
      await refresh(sessionID);
      return;
    }
    await refresh(sessionID);
    const text = commandText(command.verb, states()[key(sessionID)]);
    await ui.dialog.alert(text);
  };
  if (context.keymap && typeof context.keymap.layer === "function") {
    context.keymap.layer(() => ({
      mode: "global",
      commands: [
        {
          id: "rv.command",
          title: "rv",
          description: VERBS.map(([verb, rest]) => `${verb}${rest ? ` ${rest}` : ""}`).join(" · "),
          group: "rv",
          slash: { name: "rv", arguments: true },
          run: (input) => run(input),
        },
        ...VERBS.map(([verb, rest, what]) => ({
          id: `rv.${verb}`,
          title: `/rv ${verb}${rest ? ` ${rest}` : ""}`,
          description: what,
          group: "rv",
          palette: true,
          run: () => run(verb),
        })),
      ],
    }));
  }

  return () => {
    for (const cleanup of cleanups.splice(0)) {
      try {
        if (typeof cleanup === "function") cleanup();
      } catch {
        // unloading never fails
      }
    }
  };
}

function makeClient(context) {
  try {
    return context.client && typeof context.client.rpc === "function" ? context.client.rpc(RV_RPC) : undefined;
  } catch {
    return undefined;
  }
}

function callOptions(context) {
  return context && context.location ? { location: context.location } : undefined;
}

// /rv undo: in the box the server part runs rv-box-turns; on the Mac,
// rewinding is `rv undo` in a terminal (it asks there first).
async function undo(context, rv, state, step) {
  const ui = context.ui;
  if (!state || state.unavailable || !rv) {
    await ui.dialog.alert(commandText("undo", undefined));
    return;
  }
  if (state.mode !== "box") {
    await ui.dialog.alert({ title: `${BRAND} undo`, message: "Undo runs in your terminal, where rv asks first:\n\nrv undo" });
    return;
  }
  const steps = list(state.steps);
  const target = step ?? (steps[0] && steps[0].step);
  if (!target) {
    ui.toast.show({ message: "Nothing to undo yet.", variant: "info", duration: TOAST_MS });
    return;
  }
  const yes = await ui.dialog.confirm({
    title: `${BRAND} undo`,
    message: `Put the files back to before step ${target}? Newer changes are set aside, not lost.`,
    label: { confirm: "Undo", cancel: "Keep" },
  });
  if (yes !== true) return;
  let result;
  try {
    result = await rv.undo({ step: target }, callOptions(context));
  } catch {
    result = { done: false, message: "The undo did not run. In a terminal: rv undo" };
  }
  const done = result && result.done === true;
  ui.toast.show({
    message: `${done ? DONE : STOP} ${clean(result && result.message, 120) || "Undo finished."}`,
    variant: done ? "success" : "error",
    duration: TOAST_MS,
  });
}

export default { id: "rv", setup };
