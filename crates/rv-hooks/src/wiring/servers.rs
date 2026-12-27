//! rv's one entry in an app's list of MCP servers, and the servers an app has
//! itself.
//!
//! Every app gets the same entry, a program that speaks for all servers. What
//! else is in the app's file is the person's: it stays as it is, but for a
//! server that the person gives to rv, which would otherwise be there twice.

use std::path::{Path, PathBuf};

use rv_core::paths::COMMAND_NAME;
use rv_core::{App, Error, Paths, Result};
use serde_json::{Map, Value, json};

use super::json::New;
use super::{Wired, json, keep, parts, toml};

/// How long Codex may wait for an answer, in seconds. Its own minute is too
/// short for a tool that asks a person or builds something.
const CODEX_WAITS: u32 = 600;

/// One of an app's own servers.
#[derive(Debug, Clone, PartialEq)]
pub struct Theirs {
    /// The file it is in.
    pub file: PathBuf,
    /// What the app calls it.
    pub name: String,
    /// What the app knows about it, in the app's own words.
    pub entry: Value,
}

/// One file with a list of servers in it.
struct List {
    file: PathBuf,
    under: &'static str,
    is_toml: bool,
}

/// Where an app looks for its servers. Empty when the app is not here.
fn lists(app: App, paths: &Paths) -> Vec<List> {
    let home = paths.home();
    let there = |folder: &str| home.join(folder).is_dir();
    let programs = std::env::var_os("PATH");
    let guarded = app.host().is_some_and(|host| parts::is_here(host, paths, programs.as_deref()));
    // Where Electron apps keep what is theirs.
    let support = if cfg!(target_os = "macos") { "Library/Application Support" } else { ".config" };
    let list = |file: &str| List { file: home.join(file), under: "mcpServers", is_toml: false };
    let one = |is_here: bool, file: &str| if is_here { vec![list(file)] } else { Vec::new() };
    match app {
        App::Claude => one(guarded || home.join(".claude.json").exists(), ".claude.json"),
        App::ClaudeDesktop => {
            let folder = format!("{support}/Claude");
            one(there(&folder), &format!("{folder}/claude_desktop_config.json"))
        }
        App::Codex if guarded => {
            let file = home.join(".codex/config.toml");
            vec![List { file, under: "mcp_servers", is_toml: true }]
        }
        App::Codex => Vec::new(),
        App::Cursor => one(guarded, ".cursor/mcp.json"),
        App::Opencode if guarded => {
            let names =
                ["opencode.jsonc", "opencode.json"].map(|n| format!(".config/opencode/{n}"));
            let used = names.iter().find(|file| home.join(file).exists());
            let [_, usual] = &names;
            vec![List { under: "mcp", ..list(used.unwrap_or(usual)) }]
        }
        App::Opencode => Vec::new(),
        // The editor and the terminal agent each have a list of their own.
        App::Antigravity => {
            let editor = there(".gemini/antigravity");
            let mut all = one(editor, ".gemini/antigravity/mcp_config.json");
            if there(".gemini/antigravity-cli") || there(".gemini/config") || guarded && !editor {
                all.push(list(".gemini/config/mcp_config.json"));
            }
            all
        }
        App::Gemini => one(home.join(".gemini/settings.json").exists(), ".gemini/settings.json"),
        App::Vscode => {
            let folder = format!("{support}/Code/User");
            let mut all = one(there(&folder), &format!("{folder}/mcp.json"));
            all.iter_mut().for_each(|list| list.under = "servers");
            all
        }
        App::Windsurf => one(there(".codeium/windsurf"), ".codeium/windsurf/mcp_config.json"),
        App::Muse => one(guarded, ".config/muse/settings.json"),
    }
}

/// What rv writes for an app.
fn ours(app: App, paths: &Paths) -> Value {
    let rv = paths.binary().display().to_string();
    let words = ["mcp", "serve", app.word()];
    match app {
        App::Opencode => {
            let [mcp, serve, app] = words;
            json!({"type": "local", "command": [rv, mcp, serve, app], "enabled": true})
        }
        App::Codex => json!({"command": rv, "args": words, "tool_timeout_sec": CODEX_WAITS}),
        App::Claude | App::Vscode => json!({"type": "stdio", "command": rv, "args": words}),
        _ => json!({"command": rv, "args": words}),
    }
}

impl List {
    fn damaged(&self, why: String) -> Error {
        Error::Damaged { path: self.file.clone(), why }
    }

    fn entries(&self, text: Option<&str>) -> Result<Vec<(String, Value)>> {
        let Some(text) = text.filter(|text| !text.trim().is_empty()) else {
            return Ok(Vec::new());
        };
        if self.is_toml {
            return toml::list(text, self.under).map_err(|why| self.damaged(why));
        }
        let root = json::parse(text).map_err(|why| self.damaged(why))?;
        let list = root.get(self.under).map(json::Node::value);
        let list = if let Some(Value::Object(list)) = list { list } else { Map::new() };
        Ok(list.into_iter().collect())
    }

    /// The text with a server in it, in the place of one by that name.
    fn with(&self, text: Option<&str>, name: &str, entry: &Value) -> Result<String> {
        let text = text.filter(|text| !text.trim().is_empty());
        let added = if self.is_toml {
            toml::add(text.unwrap_or(""), self.under, name, entry)
        } else {
            let text = text.unwrap_or("{}\n");
            json::cut(text, &[self.under], |own, _| own == Some(name))
                .and_then(|text| json::add(&text, &[self.under], &New::Member(name, entry.clone())))
        };
        added.map_err(|why| self.damaged(why))
    }

    /// The text without a server, or `None` when that was all there was.
    fn without(&self, text: &str, name: &str) -> Result<Option<String>> {
        let cut = if self.is_toml {
            toml::cut(text, self.under, name)
        } else {
            json::cut(text, &[self.under], |own, _| own == Some(name)).and_then(|left| {
                if left == text || !json::is_bare(&left, &[self.under]) {
                    return Ok(left);
                }
                // An empty list says nothing that no list does not say.
                json::cut(&left, &[], |own, _| own == Some(self.under))
            })
        };
        let left = cut.map_err(|why| self.damaged(why))?;
        let is_bare = if self.is_toml {
            left.trim().is_empty()
        } else {
            left.trim().trim_start_matches('{').trim_end_matches('}').trim().is_empty()
        };
        Ok((left == text || !is_bare).then_some(left))
    }
}

/// Whether an entry starts an rv: this one, or one from before under another
/// name.
fn is_an_rv(entry: &Value) -> bool {
    let words = |name: &str| match entry.get(name) {
        Some(Value::String(word)) => vec![word.as_str()],
        Some(Value::Array(all)) => all.iter().filter_map(Value::as_str).collect(),
        _ => Vec::new(),
    };
    let all: Vec<&str> = words("command").into_iter().chain(words("args")).collect();
    let is_rv = |program: &&str| ["rv", "rv2"].contains(&program.rsplit('/').next().unwrap_or(""));
    all.first().is_some_and(is_rv) && all.windows(2).any(|pair| pair == ["mcp", "serve"])
}

/// Whether an app is on this computer.
#[must_use]
pub fn is_here(app: App, paths: &Paths) -> bool {
    !lists(app, paths).is_empty()
}

/// Whether an app starts this rv for its servers.
///
/// # Errors
///
/// When the app's file cannot be read or understood.
pub fn check(app: App, paths: &Paths) -> Result<Wired> {
    let lists = lists(app, paths);
    let wanted = ours(app, paths);
    let mut there = 0;
    for list in &lists {
        let entries = list.entries(keep::read(&list.file)?.as_deref())?;
        match entries.iter().find(|(name, _)| name == COMMAND_NAME) {
            Some((_, entry)) if *entry == wanted => there += 1,
            Some(_) => return Ok(Wired::Broken("its entry is not the one this rv writes".into())),
            None => {}
        }
    }
    Ok(match there {
        _ if lists.is_empty() => Wired::NoAgent,
        0 => Wired::No,
        there if there < lists.len() => Wired::Broken("only a part of it has rv's entry".into()),
        _ if !paths.binary().is_file() => {
            Wired::Broken(format!("{} is not there", paths.binary().display()))
        }
        _ => Wired::Yes,
    })
}

/// The servers an app has itself.
///
/// # Errors
///
/// When the app's file cannot be read or understood.
pub fn theirs(app: App, paths: &Paths) -> Result<Vec<Theirs>> {
    let mut all = Vec::new();
    for list in lists(app, paths) {
        for (name, entry) in list.entries(keep::read(&list.file)?.as_deref())? {
            if name != COMMAND_NAME && !is_an_rv(&entry) {
                all.push(Theirs { file: list.file.clone(), name, entry });
            }
        }
    }
    Ok(all)
}

/// The servers that came with a project, in its `.mcp.json`. Everybody who
/// works there shares the file, so rv only reads it.
///
/// # Errors
///
/// When the file cannot be read or understood.
pub fn of_project(project: &Path) -> Result<Vec<Theirs>> {
    let file = project.join(".mcp.json");
    let list = List { file, under: "mcpServers", is_toml: false };
    let all = list.entries(keep::read(&list.file)?.as_deref())?.into_iter();
    let theirs = all.filter(|(name, entry)| name != COMMAND_NAME && !is_an_rv(entry));
    Ok(theirs.map(|(name, entry)| Theirs { file: list.file.clone(), name, entry }).collect())
}

/// Puts rv's entry into an app, and takes those servers out that rv has now.
/// An entry that rv had under another name goes: it would offer them twice.
///
/// # Errors
///
/// When the app's file cannot be read, understood or written.
pub fn install(app: App, paths: &Paths, taken: &[Theirs]) -> Result<()> {
    let wanted = ours(app, paths);
    for list in lists(app, paths) {
        let now = keep::read(&list.file)?;
        let entries = list.entries(now.as_deref())?;
        let is_there = entries.iter().any(|(name, entry)| name == COMMAND_NAME && *entry == wanted);
        let mut after = now.clone();
        if !is_there {
            after = Some(list.with(after.as_deref(), COMMAND_NAME, &wanted)?);
        }
        let is_older = |(name, entry): &&(String, Value)| name != COMMAND_NAME && is_an_rv(entry);
        for (name, _) in entries.iter().filter(is_older) {
            after = match after {
                Some(text) => list.without(&text, name)?,
                None => None,
            };
        }
        for one in taken.iter().filter(|one| one.file == list.file) {
            // Only the one that rv read, not what the person made of it since.
            if entries.iter().any(|(name, entry)| *name == one.name && *entry == one.entry) {
                after = match after {
                    Some(text) => list.without(&text, &one.name)?,
                    None => None,
                };
            }
        }
        if after != now {
            keep::change(&list.file, now.as_deref(), after.as_deref())?;
        }
    }
    Ok(())
}

/// Takes rv's entry out of an app, and gives back the servers it had before.
/// One that has the same name now stays.
///
/// # Errors
///
/// When the app's file cannot be read, understood or written.
pub fn remove(app: App, paths: &Paths, given: &[Theirs]) -> Result<()> {
    for list in lists(app, paths) {
        let now = keep::read(&list.file)?;
        let entries = list.entries(now.as_deref())?;
        let mut after = now.clone();
        for one in given.iter().filter(|one| one.file == list.file) {
            if !entries.iter().any(|(name, _)| *name == one.name) {
                after = Some(list.with(after.as_deref(), &one.name, &one.entry)?);
            }
        }
        if let Some(text) = after {
            after = list.without(&text, COMMAND_NAME)?;
        }
        if after != now {
            keep::change(&list.file, now.as_deref(), after.as_deref())?;
        }
    }
    Ok(())
}
