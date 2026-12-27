//! What rv puts where, for each agent.

use std::ffi::OsStr;
use std::path::PathBuf;

use rv_core::{Error, Host, Paths, Result};
use serde_json::{Value, json};

use super::json::{self, New};
use super::{claude, ear_line, keep, shell_line, yaml};

/// Seconds an agent waits for rv. rv needs a few milliseconds.
const WAIT: u32 = 30;

/// The same for what an agent tells beside its calls. Nothing waits for that
/// to be judged.
const SHORT_WAIT: u32 = 5;

/// The name of rv's plugin in Hermes, OpenClaw and Antigravity. The Swift
/// rv's is `rv-guard`, so the two do not meet.
const PLUGIN: &str = "rv";

/// Claude's list of hooks for the commands inside skills.
const SKILLS: &[&str] = &["hooks", "PreSkillShellCommand"];
/// Its list for changes of a project's settings.
const CHANGES: &[&str] = &["hooks", "ConfigChange"];

/// One file rv makes or changes.
pub(super) struct Part {
    pub(super) file: PathBuf,
    kind: Kind,
    /// It tells rv something for the log, and the guard is whole without it.
    pub(super) is_ear: bool,
}

enum Kind {
    /// A file of rv's own.
    Own(String),
    /// One item in a list of hooks, under these names.
    Hook(&'static [&'static str], Value),
    /// Nothing of rv's in a list of hooks: the agent does not know that list.
    NoHook(&'static [&'static str]),
    /// Such an item when it is there already. rv can't tell whether the agent
    /// knows the list.
    Perhaps(&'static [&'static str], Value),
    /// `"name": value`, under these names.
    Entry(&'static [&'static str], &'static str, Value),
    /// rv's name in a list that says which plugins may load. An empty list or
    /// none means that all may.
    Allowed(&'static [&'static str]),
    /// rv's name in Hermes' list of plugins.
    Yaml,
}

/// How much of a part is in place.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum State {
    There,
    Missing,
    /// Something of rv's is there, and not what this rv would write.
    Other,
}

/// Where an agent keeps its settings, inside the home folder. Any of them
/// means that the agent is used here.
const fn folders(host: Host) -> &'static [&'static str] {
    match host {
        Host::Claude => &[".claude"],
        Host::Codex => &[".codex"],
        Host::Cursor => &[".cursor"],
        Host::Grok => &[".grok"],
        Host::Opencode => &[".config/opencode"],
        Host::Pi => &[".pi"],
        Host::Hermes => &[".hermes"],
        Host::Openclaw => &[".openclaw"],
        Host::Antigravity => &[".gemini/antigravity-cli", ".gemini/antigravity", ".gemini/config"],
        Host::Muse => &[".config/muse"],
    }
}

/// Its program. Cursor's is an app, and `cursor-agent` in a terminal.
const fn programs(host: Host) -> &'static [&'static str] {
    match host {
        Host::Cursor => &["cursor", "cursor-agent"],
        Host::Antigravity => &["agy"],
        Host::Claude => &["claude"],
        Host::Codex => &["codex"],
        Host::Grok => &["grok"],
        Host::Opencode => &["opencode"],
        Host::Pi => &["pi"],
        Host::Hermes => &["hermes"],
        Host::Openclaw => &["openclaw"],
        Host::Muse => &["muse"],
    }
}

/// Whether the agent is on this computer.
pub(super) fn is_here(host: Host, paths: &Paths, path: Option<&OsStr>) -> bool {
    let has_program = |name: &&str| {
        path.is_some_and(|path| std::env::split_paths(path).any(|dir| dir.join(name).is_file()))
    };
    folders(host).iter().any(|folder| paths.home().join(folder).is_dir())
        || programs(host).iter().any(has_program)
}

/// A hook that only a newer Claude knows, or none for one that does not.
fn newer(names: &'static [&'static str], knows: Option<bool>, hook: Value) -> Kind {
    match knows {
        Some(true) => Kind::Hook(names, hook),
        Some(false) => Kind::NoHook(names),
        None => Kind::Perhaps(names, hook),
    }
}

/// rv's hook as Claude and Codex take it. They can be told to stop when it
/// does not come back in time. Versions that do not know the word pass it over.
fn strict(host: Host, paths: &Paths) -> Value {
    let line = shell_line(host, paths);
    let hook = json!({
        "type": "command", "command": line, "timeout": WAIT, "onFailure": "block",
    });
    json!({ "hooks": [hook] })
}

/// One hook that tells rv something. It says nothing and can't stop anything.
fn ear(host: Host, paths: &Paths, matcher: Option<&str>) -> Value {
    let line = ear_line(host, paths);
    let hook = json!({ "type": "command", "command": line, "timeout": SHORT_WAIT });
    match matcher {
        Some(matcher) => json!({ "matcher": matcher, "hooks": [hook] }),
        None => json!({ "hooks": [hook] }),
    }
}

/// rv's hook for changes of a project's settings. Claude takes them up while
/// it runs, and can be kept from it.
fn on_change(paths: &Paths) -> Value {
    let mut hook = strict(Host::Claude, paths);
    if let Some(fields) = hook.as_object_mut() {
        fields.insert("matcher".to_owned(), json!("project_settings|local_settings"));
    }
    hook
}

/// Settings of the computer's administrator: where Linux has them, and what
/// they say. An agent puts them above those of a project, which then can't
/// leave rv out. `None` for an agent that a project can't tell to.
#[must_use]
pub fn above_projects(host: Host, paths: &Paths) -> Option<(&'static str, String)> {
    let json = |value: Value| format!("{value:#}\n");
    Some(match host {
        Host::Claude => {
            let hooks = json!({
                "PreToolUse": [strict(host, paths)],
                "PreSkillShellCommand": [strict(host, paths)],
                "ConfigChange": [on_change(paths)],
            });
            ("/etc/claude-code/managed-settings.json", json(json!({ "hooks": hooks })))
        }
        Host::Codex => ("/etc/codex/requirements.toml", "[features]\nhooks = true\n".to_owned()),
        Host::Opencode => ("/etc/opencode/opencode.json", json(json!({ "plugins": [PLUGIN] }))),
        _ => return None,
    })
}

/// Everything rv writes for an agent, in the order it is written: what is
/// called comes before what calls it, and the guard before the rest.
pub(super) fn of(host: Host, paths: &Paths) -> Result<Vec<Part>> {
    let mut parts = guard(host, paths)?;
    // What an older Claude throws its settings away for is left to a newer one.
    let is_new = parts.iter().any(Part::is_for_newer);
    parts.extend(ears(host, paths, is_new));
    Ok(parts)
}

/// What tells rv what the person asked, how commands ended and that the agent
/// waits or is done.
fn ears(host: Host, paths: &Paths, is_new_claude: bool) -> Vec<Part> {
    let part = |file: &str, kind| Part { file: paths.home().join(file), kind, is_ear: true };
    let hook = |names, matcher| Kind::Hook(names, ear(host, paths, matcher));
    let js = |rest: &str| {
        let rv = Value::from(paths.binary().display().to_string()).to_string();
        let text = include_str!("scripts/tell.js").to_owned() + rest;
        Kind::Own(text.replace("\"__RV__\"", &rv))
    };
    match host {
        Host::Claude => {
            let waits = "permission_prompt|elicitation_dialog|agent_needs_input";
            let newer = |names, matcher| {
                if is_new_claude {
                    hook(names, matcher)
                } else {
                    Kind::Perhaps(names, ear(host, paths, matcher))
                }
            };
            let all = [
                hook(&["hooks", "UserPromptSubmit"], None),
                hook(&["hooks", "PostToolUse"], Some("Bash")),
                newer(&["hooks", "PostToolUseFailure"], Some("Bash")),
                hook(&["hooks", "PreToolUse"], Some("AskUserQuestion|ExitPlanMode")),
                hook(&["hooks", "Notification"], Some(waits)),
                hook(&["hooks", "Stop"], None),
                newer(&["hooks", "StopFailure"], None),
                newer(&["hooks", "SessionEnd"], None),
            ];
            all.into_iter().map(|kind| part(".claude/settings.json", kind)).collect()
        }
        Host::Codex => {
            let all = [
                hook(&["hooks", "UserPromptSubmit"], None),
                hook(&["hooks", "PostToolUse"], Some("Bash")),
                hook(&["hooks", "PermissionRequest"], None),
                hook(&["hooks", "Stop"], None),
            ];
            all.into_iter().map(|kind| part(".codex/hooks.json", kind)).collect()
        }
        Host::Opencode => {
            let text = include_str!("scripts/opencode-tell.js");
            vec![part(".config/opencode/plugins/rv-hear.js", js(text))]
        }
        Host::Pi => {
            vec![part(".pi/agent/extensions/rv-hear.js", js(include_str!("scripts/pi-tell.js")))]
        }
        _ => Vec::new(),
    }
}

/// What asks rv before the agent does something.
fn guard(host: Host, paths: &Paths) -> Result<Vec<Part>> {
    let part = |file: &str, kind| Part { file: paths.home().join(file), kind, is_ear: false };
    let line = || Value::from(shell_line(host, paths));
    let hook = || json!({"type": "command", "command": line(), "timeout": WAIT});
    let and = |mut hook: Value, name: &str, value: Value| {
        if let Some(fields) = hook.as_object_mut() {
            fields.insert(name.to_owned(), value);
        }
        hook
    };
    let strict = || strict(host, paths);
    let script = |text: &str| {
        // JSON quotes a path the way JavaScript and Python read it.
        let rv = Value::from(paths.binary().display().to_string()).to_string();
        text.replace("\"__RV__\"", &rv)
    };
    let js = |rest: &str| Kind::Own(script(&(include_str!("scripts/ask.js").to_owned() + rest)));
    let json_file = |value: Value| Kind::Own(format!("{value:#}\n"));
    Ok(match host {
        // Without a matcher a hook is asked about every tool, also about one
        // that gets a new name. The commands in a skill's text (!`…`) run
        // before Claude sees the skill, and are no tool.
        Host::Claude => {
            let file = ".claude/settings.json";
            let path = std::env::var_os("PATH");
            let is_new = claude::asks_about_skills(paths, path.as_deref());
            vec![
                part(file, Kind::Hook(&["hooks", "PreToolUse"], strict())),
                part(file, newer(SKILLS, is_new, strict())),
                part(file, newer(CHANGES, is_new, on_change(paths))),
            ]
        }
        Host::Codex => {
            vec![part(".codex/hooks.json", Kind::Hook(&["hooks", "PreToolUse"], strict()))]
        }
        Host::Cursor => {
            let hook = json!({"command": line(), "timeout": WAIT, "failClosed": true});
            // `preToolUse` is asked about shells as well, which would put
            // every command into the log twice.
            let tools = json!("Read|Write|Edit|Delete|Grep");
            let files = and(hook.clone(), "matcher", tools);
            let file = ".cursor/hooks.json";
            vec![
                part(file, Kind::Entry(&[], "version", json!(1))),
                part(file, Kind::Hook(&["hooks", "beforeShellExecution"], hook)),
                part(file, Kind::Hook(&["hooks", "preToolUse"], files)),
            ]
        }
        Host::Grok => {
            let hook = and(hook(), "failClosed", json!(true));
            let all = json!({"hooks": {"PreToolUse": [{"hooks": [hook]}]}});
            vec![part(".grok/hooks/rv2.json", json_file(all))]
        }
        Host::Antigravity => {
            let entry = json!({"PreToolUse": [{"matcher": "*", "hooks": [hook()]}]});
            vec![part(".gemini/config/hooks.json", Kind::Entry(&[], PLUGIN, entry))]
        }
        Host::Opencode => {
            vec![part(".config/opencode/plugins/rv.js", js(include_str!("scripts/opencode.js")))]
        }
        Host::Pi => vec![part(".pi/agent/extensions/rv.js", js(include_str!("scripts/pi.js")))],
        Host::Hermes => vec![
            part(".hermes/plugins/rv/plugin.yaml", Kind::Own(HERMES.to_owned())),
            part(
                ".hermes/plugins/rv/__init__.py",
                Kind::Own(script(include_str!("scripts/hermes.py"))),
            ),
            part(".hermes/config.yaml", Kind::Yaml),
        ],
        Host::Openclaw => {
            let about = "Asks rv before a command runs or a file is touched.";
            let package = json!({
                "name": PLUGIN, "version": "1.0.0", "type": "module",
                "openclaw": {"extensions": ["./index.js"]},
            });
            let plugin = json!({
                "id": PLUGIN, "name": "rv", "description": about,
                "activation": {"onStartup": true},
                "configSchema": {"type": "object", "additionalProperties": false},
            });
            let settings = ".openclaw/openclaw.json";
            vec![
                part(".openclaw/extensions/rv/package.json", json_file(package)),
                part(".openclaw/extensions/rv/openclaw.plugin.json", json_file(plugin)),
                part(".openclaw/extensions/rv/index.js", js(include_str!("scripts/openclaw.js"))),
                part(settings, Kind::Allowed(&["plugins", "allow"])),
                part(
                    settings,
                    Kind::Entry(&["plugins", "entries"], PLUGIN, json!({"enabled": true})),
                ),
            ]
        }
        Host::Muse => {
            let list: &[&str] = &["hooks", "PreToolUse"];
            let group = json!({"hooks": [hook()]});
            match muse_file(paths)? {
                // Muse has one place for a hooks file, and somebody has it
                // already. The Swift rv, most likely. rv goes in beside it.
                Some(taken) => {
                    vec![Part { file: taken, kind: Kind::Hook(list, group), is_ear: false }]
                }
                None => {
                    let file = ".config/muse/rv2-hooks.json";
                    let all = json!({"schema_version": 1, "hooks": {"PreToolUse": [group]}});
                    let at = json!(paths.home().join(file).display().to_string());
                    vec![
                        part(file, json_file(all)),
                        // Muse starts without this file, and not with one
                        // that has no version.
                        part(MUSE_SETTINGS, Kind::Entry(&[], "schema_version", json!(1))),
                        part(MUSE_SETTINGS, Kind::Entry(&[], MUSE_KEY, at)),
                    ]
                }
            }
        }
    })
}

const HERMES: &str = "\
name: rv
version: 1.0.0
description: Asks rv before Hermes runs a command or touches a file.
provides_hooks:
  - pre_tool_call
";

/// How Cursor and Muse name the version of their settings.
const VERSIONS: [&str; 2] = ["version", "schema_version"];

const MUSE_SETTINGS: &str = ".config/muse/settings.json";
const MUSE_KEY: &str = "managed_hooks_path";

/// The hooks file that Muse's settings name, when it is there and not rv's.
fn muse_file(paths: &Paths) -> Result<Option<PathBuf>> {
    let settings = paths.home().join(MUSE_SETTINGS);
    let Some(text) = keep::read(&settings)? else { return Ok(None) };
    let root = json::parse(&text).map_err(|why| Error::Damaged { path: settings, why })?;
    let named = root.get(MUSE_KEY).map(json::Node::value);
    let named = named.as_ref().and_then(Value::as_str).map(PathBuf::from);
    Ok(named.filter(|file| {
        *file != paths.home().join(".config/muse/rv2-hooks.json")
            && file.starts_with(paths.home())
            && file.is_file()
    }))
}

impl Part {
    /// Whether this part is in a file with this text.
    pub(super) fn state(&self, text: Option<&str>, host: Host) -> Result<State> {
        let Some(text) = text.filter(|text| !text.trim().is_empty()) else {
            return Ok(match self.kind {
                Kind::Allowed(_) | Kind::NoHook(_) | Kind::Perhaps(..) => State::There,
                _ => State::Missing,
            });
        };
        let parsed = || json::parse(text).map_err(|why| self.damaged(why));
        Ok(match &self.kind {
            Kind::Own(own) if text == own => State::There,
            Kind::Own(_) => State::Other,
            Kind::Hook(names, wanted) | Kind::Perhaps(names, wanted) => {
                match self.ours(&parsed()?, names, host).as_slice() {
                    [] if matches!(self.kind, Kind::Perhaps(..)) => State::There,
                    [] => State::Missing,
                    [one] if one == wanted => State::There,
                    _ => State::Other,
                }
            }
            Kind::NoHook(names) => {
                if self.ours(&parsed()?, names, host).is_empty() {
                    State::There
                } else {
                    State::Other
                }
            }
            Kind::Entry(names, name, wanted) => {
                match parsed()?.at(names).and_then(|node| node.get(name)) {
                    None => State::Missing,
                    Some(value) if value.value() == *wanted => State::There,
                    // The version is the agent's, not rv's.
                    Some(_) if VERSIONS.contains(name) => State::There,
                    Some(_) => State::Other,
                }
            }
            Kind::Allowed(names) => {
                let root = parsed()?;
                let list = root.at(names).map_or(&[][..], json::Node::list);
                let is_there = list.iter().any(|item| item.value.value() == PLUGIN);
                if list.is_empty() || is_there { State::There } else { State::Missing }
            }
            Kind::Yaml => match yaml::state(text, PLUGIN).map_err(|why| self.damaged(why))? {
                yaml::State::On => State::There,
                yaml::State::Off => State::Missing,
                yaml::State::Disabled => State::Other,
            },
        })
    }

    /// The text with this part in it.
    pub(super) fn put_in(&self, text: Option<&str>, host: Host) -> Result<Option<String>> {
        let damaged = |why| self.damaged(why);
        // An older line of rv's makes room for this one.
        let rest = match (self.state(text, host)?, text) {
            (State::There, _) => return Ok(text.map(str::to_owned)),
            (State::Other, Some(text)) => self.take_out(text, None, host)?,
            _ => text.map(str::to_owned),
        };
        let rest = rest.as_deref().filter(|text| !text.trim().is_empty());
        let text = match &self.kind {
            Kind::Own(own) => Ok(own.clone()),
            Kind::NoHook(_) => return Ok(rest.map(str::to_owned)),
            Kind::Hook(names, hook) | Kind::Perhaps(names, hook) => {
                json::add(rest.unwrap_or("{}\n"), names, &New::Item(hook.clone())).map_err(damaged)
            }
            Kind::Entry(names, name, value) => {
                json::add(rest.unwrap_or("{}\n"), names, &New::Member(name, value.clone()))
                    .map_err(damaged)
            }
            Kind::Allowed(names) => {
                json::add(rest.unwrap_or("{}\n"), names, &New::Item(json!(PLUGIN))).map_err(damaged)
            }
            Kind::Yaml => match yaml::add(rest.unwrap_or(""), PLUGIN) {
                Ok(text) if yaml::state(&text, PLUGIN) == Ok(yaml::State::On) => Ok(text),
                _ => Err(Error::NotHere(format!(
                    "rv can't edit {}. Run  hermes plugins enable rv  yourself.",
                    self.file.display()
                ))),
            },
        };
        text.map(Some)
    }

    /// The text without this part, or `None` when nothing is left and the
    /// file can go. `before` is what was in the file before rv, when known.
    pub(super) fn take_out(
        &self,
        text: &str,
        before: Option<Option<&str>>,
        host: Host,
    ) -> Result<Option<String>> {
        let damaged = |why| self.damaged(why);
        let (names, cut): (&[&str], _) = match &self.kind {
            // Somebody else's file under the same name stays.
            Kind::Own(_) => return Ok((!is_rvs(text)).then(|| text.to_owned())),
            Kind::Yaml => return yaml::cut(text, PLUGIN).map(Some).map_err(damaged),
            // Whoever took rv in, the version number is not rv's.
            Kind::Entry(_, name, _) if VERSIONS.contains(name) => return Ok(Some(text.to_owned())),
            Kind::Hook(names, _) | Kind::NoHook(names) | Kind::Perhaps(names, _) => {
                (names, json::cut(text, names, |_, item| is_ours(item, self.word(), host)))
            }
            Kind::Allowed(names) => (names, json::cut(text, names, |_, item| *item == PLUGIN)),
            Kind::Entry(names, name, _) => {
                (names, json::cut(text, names, |own, _| own == Some(name)))
            }
        };
        let uncut = text;
        let mut text = cut.map_err(damaged)?;
        if text == uncut {
            return Ok(Some(text));
        }
        // Lists and objects that rv made on the way are empty now.
        let was_there = |names: &[&str]| {
            let before = before.flatten().map(json::parse);
            before.is_some_and(|root| root.is_ok_and(|root| root.at(names).is_some()))
        };
        for length in (1..=names.len()).rev() {
            let (Some(names), Some((last, above))) =
                (names.get(..length), names.get(..length).and_then(|names| names.split_last()))
            else {
                break;
            };
            if was_there(names) || !json::is_bare(&text, names) {
                break;
            }
            text = json::cut(&text, above, |own, _| own == Some(last)).map_err(damaged)?;
        }
        let root = json::parse(&text).map_err(damaged)?;
        let is_left = root.names().any(|name| !VERSIONS.contains(&name));
        Ok((is_left || !matches!(before, Some(None))).then_some(text))
    }

    /// Whether it goes in only where it is already.
    pub(super) const fn stays_as_found(&self) -> bool {
        matches!(self.kind, Kind::Perhaps(..))
    }

    /// Whether this is the list of hooks that an older agent does not know.
    pub(super) const fn is_unknown(&self) -> bool {
        matches!(self.kind, Kind::NoHook(_))
    }

    /// Whether only a newer Claude knows this list of hooks.
    pub(super) fn is_for_newer(&self) -> bool {
        self.is_for_skills() || matches!(self.kind, Kind::Hook(names, _) if names == CHANGES)
    }

    /// Whether this is the hook for the commands inside skills.
    pub(super) fn is_for_skills(&self) -> bool {
        matches!(self.kind, Kind::Hook(names, _) if names == SKILLS)
    }

    /// Whether rv is in a file with this text, in this version or another.
    pub(super) fn is_in(&self, text: &str, host: Host) -> bool {
        match self.kind {
            Kind::Own(_) => is_rvs(text),
            _ => text.contains(&format!("/bin/rv' {} {host}", self.word())),
        }
    }

    /// What rv is called with.
    const fn word(&self) -> &'static str {
        if self.is_ear { "hear" } else { "hook" }
    }

    /// The hooks in a list that call this kind of rv for the same as this part.
    fn ours(&self, root: &json::Node, names: &[&str], host: Host) -> Vec<Value> {
        let list = root.at(names).map_or(&[][..], json::Node::list);
        let all = list.iter().map(|item| item.value.value());
        all.filter(|value| is_ours(value, self.word(), host)).collect()
    }

    fn damaged(&self, why: String) -> Error {
        Error::Damaged { path: self.file.clone(), why }
    }
}

/// Whether rv wrote a file, this version or another.
fn is_rvs(text: &str) -> bool {
    let marks = ["Written by rv setup", "/bin/rv' hook ", "name: rv\n", "\"name\": \"rv\""];
    marks.iter().any(|mark| text.contains(mark))
}

/// Whether a hook, or a group of them, calls this kind of rv for this agent.
/// The Swift rv says `hook --host claude`, and is not meant.
fn is_ours(hook: &Value, word: &str, host: Host) -> bool {
    let calls = |hook: &Value| {
        let command = hook.get("command").and_then(Value::as_str).unwrap_or("");
        command.contains(&format!("/bin/rv' {word} {host}"))
    };
    let group = hook.get("hooks").and_then(Value::as_array);
    calls(hook) || group.is_some_and(|hooks| hooks.iter().any(calls))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_that_an_older_claude_does_not_know_goes_in_and_out() {
        let line = shell_line(Host::Claude, &Paths::at("/home/ann/.rv2", "/home/ann"));
        let hook = json!({"hooks": [{"type": "command", "command": line}]});
        let names = &["hooks", "PreSkillShellCommand"];
        let part = |knows| Part {
            file: PathBuf::new(),
            kind: newer(names, knows, hook.clone()),
            is_ear: false,
        };
        let theirs = "{\"hooks\": {\"PreSkillShellCommand\": [{\"hooks\": []}]}}\n";
        for before in ["{\n  \"model\": \"x\"\n}\n", theirs] {
            let old = part(Some(false));
            assert!(old.state(Some(before), Host::Claude).unwrap() == State::There);
            assert_eq!(old.put_in(Some(before), Host::Claude).unwrap().as_deref(), Some(before));

            let new = part(Some(true));
            assert!(new.state(Some(before), Host::Claude).unwrap() == State::Missing);
            let with = new.put_in(Some(before), Host::Claude).unwrap().unwrap();
            assert!(with.contains("/bin/rv' hook claude"), "{with}");
            assert!(new.state(Some(&with), Host::Claude).unwrap() == State::There);

            assert!(old.state(Some(&with), Host::Claude).unwrap() == State::Other);
            let without = old.put_in(Some(&with), Host::Claude).unwrap().unwrap();
            let same = |text: &str| serde_json::from_str::<Value>(text).unwrap();
            assert_eq!(same(&without), same(before));

            let unknown = part(None);
            for text in [before, &*with] {
                assert!(unknown.state(Some(text), Host::Claude).unwrap() == State::There);
                let left = unknown.put_in(Some(text), Host::Claude).unwrap();
                assert_eq!(left.as_deref(), Some(text));
            }
            // An older line of rv's is brought up to date.
            let odd = with.replace("nothing ran", "nothing was run");
            let new = unknown.put_in(Some(&odd), Host::Claude).unwrap().unwrap();
            assert_eq!(same(&new), same(&with));
        }
    }
}
