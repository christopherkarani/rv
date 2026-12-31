//! rv's part in Pi in a box: it offers the sign-in, and gives Pi the person's
//! model after it. Pi is a pretend one here.

#![allow(missing_docs, clippy::unwrap_used)]

use std::process::Command;

const PART: &str = include_str!("../src/wiring/scripts/pi-home.js");

/// A Pi that has the person's provider or not, and whose person signs in.
const PI: &str = r#"
import assert from "node:assert";
import { tmpdir } from "node:os";
import { mkdtempSync, rmSync } from "node:fs";
const folder = mkdtempSync(join(tmpdir(), "pi-"));
process.env.PI_CODING_AGENT_DIR = folder;
const settings = join(folder, "settings.json");
const plain = { fg: (_, text) => text, bold: (text) => text };

async function run({ provider = true, other = false, typed = "", reason = "startup" }, signs) {
  writeFileSync(settings, JSON.stringify({ theme: "sea", defaultProvider: "mine", defaultModel: "good" }));
  const seen = { widget: undefined, editor: typed, said: [], model: undefined, thinking: undefined };
  const state = { signed: false };
  const on = {};
  const all = () => [...(provider && state.signed ? [good] : []), ...(other ? [{ id: "other" }] : [])];
  const good = { id: "good" };
  const pi = {
    on: (name, does) => (on[name] = does),
    setModel: async (model) => ((seen.model = model.id), true),
    setThinkingLevel: (level) => (seen.thinking = level),
  };
  const ui = {
    theme: plain,
    notify: (text) => seen.said.push(text),
    setWidget: (_, lines) => (seen.widget = lines),
    getEditorText: () => seen.editor,
    setEditorText: (text) => (seen.editor = text),
  };
  const modelRegistry = {
    find: () => (provider ? good : undefined),
    hasConfiguredAuth: (model) => model !== good || state.signed,
    getProvider: () => (provider ? {} : undefined),
    getAvailable: all,
  };
  if (signs === "before") state.signed = true;
  part(pi);
  on.session_start({ reason }, { hasUI: true, ui, modelRegistry });
  const first = structuredClone(seen);
  if (signs === "then") {
    // Pi writes down a model of its own.
    writeFileSync(settings, JSON.stringify({ theme: "sea", defaultProvider: "mine", defaultModel: "its" }));
    state.signed = true;
    while (seen.widget || !seen.said.length) await new Promise((done) => setTimeout(done, 20));
  }
  on.session_shutdown();
  return { first, seen, now: JSON.parse(readFileSync(settings, "utf8")) };
}

let { first, seen, now } = await run({}, "then");
assert.match(first.widget.join("\n"), /Sign in once to use mine\/good\n.*Press Enter/);
assert.equal(first.editor, "/login mine");
assert.deepEqual([seen.widget, seen.model, seen.thinking], [undefined, "good", "high"]);
assert.deepEqual(seen.said, ["Signed in. You're on mine/good."]);
assert.deepEqual(now, { theme: "sea", defaultProvider: "mine", defaultModel: "good" });

// What the person began to type stays, and a new chat offers it again.
({ first } = await run({ typed: "hello", reason: "new" }));
assert.equal(first.editor, "hello");
assert.ok(first.widget);

// A box without that provider.
({ first } = await run({ provider: false }));
assert.match(first.widget.join("\n"), /isn't in this box/);
assert.equal(first.editor, "/login");

// Pi has another model: one line, and nothing in the way.
({ first } = await run({ other: true }));
assert.deepEqual([first.widget, first.editor], [undefined, ""]);
assert.deepEqual(first.said, ["Your model mine/good needs a sign-in in this box. Type /login."]);

// Signed in already.
({ first } = await run({}, "before"));
assert.deepEqual([first.widget, first.editor, first.said], [undefined, "", []]);
rmSync(folder, { recursive: true });
"#;

#[test]
fn pi_offers_the_sign_in_and_takes_the_person_s_model() {
    let part = PART.replace("export default function", "const part = function");
    let outside = r#"{"model":"good","provider":"mine","thinking":"high"}"#;
    let code = format!("const OUTSIDE = {outside};\n{part}\n{PI}");
    // Node may not be on the machine that runs the tests.
    let Ok(output) = Command::new("node").args(["--input-type=module", "-e", &code]).output()
    else {
        return;
    };
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
}
