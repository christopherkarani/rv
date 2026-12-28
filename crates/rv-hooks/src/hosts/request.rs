//! Reads what an agent sends before it uses a tool.
//!
//! The agents run each other's hook lines (Grok reads Claude's settings,
//! Cursor too), and they rename tools between versions. So names are compared
//! without case and punctuation, and every name is known for every agent.
//! What a tool does follows from its name alone:
//!
//! - it runs a command, types one into a running shell, reads a file or
//!   writes files: judged;
//! - it searches: judged as the `rg` that prints the same lines;
//! - anything else, an MCP tool for example, or a list of names: runs.

use std::path::{Path, PathBuf};
use std::str::Lines;

use rv_core::{CallKind, Host, Takes, ToolCall};
use serde_json::{Map, Value};

use crate::Request;

pub(super) type Fields = Map<String, Value>;

pub(super) const PATHS: [&str; 8] = [
    "file_path",
    "path",
    "target_file",
    "absolute_path",
    "notebook_path",
    "filename",
    "file",
    "target",
];

/// What a tool does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Does {
    Shell,
    Python,
    /// Types into a program that is already running.
    Type,
    Read,
    Write,
    Patch,
    Search,
}

/// What the tool with this name does, or `None` when rv has no opinion.
fn does(tool: &str) -> Option<Does> {
    Some(match tool {
        "bash" | "shell" | "sh" | "zsh" | "powershell" | "monitor" | "exec" | "execcommand"
        | "terminal" | "runcommand" | "runterminalcommand" | "runterminalcmd" | "localshell"
        | "session.shell" | "shellcommand" | "runshellcommand" => Does::Shell,
        "executecode" => Does::Python,
        "process" | "writestdin" | "managetask" => Does::Type,
        "read" | "readfile" | "viewfile" | "viewimage" | "openfile" | "notebookread" => Does::Read,
        "write"
        | "writefile"
        | "writetofile"
        | "createfile"
        | "edit"
        | "editfile"
        | "multiedit"
        | "strreplace"
        | "searchreplace"
        | "notebookedit"
        | "editnotebook"
        | "replacefilecontent"
        | "multireplacefilecontent"
        | "delete"
        | "deletefile" => Does::Write,
        "patch" | "applypatch" => Does::Patch,
        "grep" | "grepsearch" | "searchfiles" => Does::Search,
        _ => return None,
    })
}

/// Tools whose command is none for a shell: the name of a skill, what a helper
/// is asked to do.
const NO_SHELL: [&str; 5] = ["skill", "slashcommand", "task", "agent", "workflow"];

/// Whether rv knows what the tool with this name does, or that it is not rv's
/// business.
pub(super) fn knows(tool: &str) -> bool {
    let name = plain(tool);
    // `mcp__github__search` is a server's tool, and the person chose it.
    let is_server = ["mcp", "rv", rv_core::paths::COMMAND_NAME]
        .iter()
        .any(|start| tool.strip_prefix(start).is_some_and(|rest| rest.starts_with('_')));
    is_server || does(&name).is_some() || NO_SHELL.contains(&&*name)
}

/// The name of a tool that rv does not know, when it is given what a shell or
/// a file tool is given: a command, or a file and what to put there.
pub(super) fn unknown(input: &[u8]) -> Option<String> {
    const COMMANDS: [&str; 7] =
        ["command", "command_line", "cmd", "commands", "shell_command", "script", "bash"];
    const TEXTS: [&str; 7] =
        ["content", "contents", "new_string", "new_text", "new_str", "patch", "diff"];
    const MOST: usize = 80;
    let Parsed { sent, event } = parse(input)?;
    let (tool, input) = tool(&sent, &event);
    let input = input?;
    let is_given = |names: &[&str]| {
        field(&input, names).is_some_and(|value| value.is_string() || value.is_array())
    };
    let is_telling = is_given(&COMMANDS) || is_given(&PATHS) && is_given(&TEXTS);
    (!tool.is_empty() && is_telling && !knows(tool)).then(|| tool.chars().take(MOST).collect())
}

/// What was sent, and the name of its event without case and punctuation.
pub(super) struct Parsed {
    pub(super) sent: Fields,
    pub(super) event: String,
}

pub(super) fn parse(input: &[u8]) -> Option<Parsed> {
    let Ok(Value::Object(sent)) = serde_json::from_slice::<Value>(input) else { return None };
    let event = text(&sent, &["hook_event_name"]).map(plain).unwrap_or_default();
    Some(Parsed { sent, event })
}

/// The tool, and what it is given.
pub(super) fn tool<'a>(sent: &'a Fields, event: &str) -> (&'a str, Option<Fields>) {
    // Antigravity nests the tool; Cursor has events of their own for two.
    let nested = field(sent, &["tool_call"]).and_then(Value::as_object);
    match (event, nested) {
        ("beforeshellexecution", _) => ("shell", Some(sent.clone())),
        ("beforereadfile", _) => ("read", Some(sent.clone())),
        (_, Some(call)) => (text(call, &["name"]).unwrap_or_default(), fields(call, &["args"])),
        _ => (
            text(sent, &["tool_name", "tool"]).unwrap_or_default(),
            fields(sent, &["tool_input", "args", "input", "params"]),
        ),
    }
}

pub(super) fn read(host: Host, input: &[u8]) -> Request {
    let Some(Parsed { sent, event }) = parse(input) else { return Request::Unreadable };
    let (tool, input) = tool(&sent, &event);
    if event.starts_with("post") || event.starts_with("after") {
        return Request::NotForUs;
    }
    let session = text(&sent, &["session_id", "conversation_id", "session_key"]);
    let session = session.map(str::to_owned);
    if event == "configchange" {
        return settings(host, session, &sent);
    }
    if tool.is_empty() {
        // A session that starts. Without an event it is no hook call at all.
        return if ["", "pretooluse", "preskillshellcommand"].contains(&event.as_str()) {
            Request::Unreadable
        } else {
            Request::NotForUs
        };
    }
    let input = input.unwrap_or_default();
    let Some(kind) = kind(host, tool, &input, &sent) else { return Request::Unreadable };
    let takes = takes(host, tool, &input, &kind);
    Request::Call(ToolCall { host, session, cwd: folder(&input, &sent), kind, takes })
}

/// Claude's settings for a project, after a change. Those in the home folder
/// are the person's, and an agent does not get to write them.
fn settings(host: Host, session: Option<String>, sent: &Fields) -> Request {
    let usual = match text(sent, &["source"]).unwrap_or_default() {
        "project_settings" => ".claude/settings.json",
        "local_settings" => ".claude/settings.local.json",
        _ => return Request::NotForUs,
    };
    let kind = CallKind::Write(vec![text(sent, &["file_path"]).unwrap_or(usual).into()]);
    let cwd = folder(&Fields::new(), sent);
    Request::Settings(ToolCall { host, session, cwd, kind, takes: Takes::default() })
}

/// How many more lines than it adds an edit takes out until its file counts as
/// written anew.
const MANY_LINES: usize = 20;
/// The same for one place in a patch where nothing comes. Its lines stand
/// between others that stay, so a few of them are everyday work.
const SOME_LINES: usize = 5;

/// The files that a file tool deletes, or writes anew as a whole. An edit that
/// only takes text away, or much more than it adds, is one of them.
fn takes(host: Host, tool: &str, input: &Fields, kind: &CallKind) -> Takes {
    let mut takes = Takes::default();
    let (CallKind::Write(paths) | CallKind::WriteText { paths, .. }) = kind else { return takes };
    match plain(tool).as_str() {
        "write" | "writefile" | "writetofile" | "createfile" => takes.replaced.clone_from(paths),
        "delete" | "deletefile" => takes.deleted.clone_from(paths),
        "patch" | "applypatch" => {
            let mut last = None;
            let text = patch(input).unwrap_or_default();
            for (what, file, rest) in patched_with_rest(text) {
                if what == "updatefile" && cuts(&hunks(rest), SOME_LINES) {
                    takes.replaced.push(place(host, file));
                }
                let file = place(host, file);
                match what.as_str() {
                    "addfile" => takes.replaced.push(file),
                    "deletefile" => takes.deleted.push(file),
                    "moveto" => {
                        takes.replaced.push(file);
                        takes.deleted.extend(last.take());
                    }
                    _ => last = Some(file),
                }
            }
        }
        _ => {
            let mut edits = Vec::new();
            input.values().for_each(|value| edits_in(value, &mut edits));
            edits.extend(edit(input));
            if cuts(&edits, 1) {
                takes.replaced.clone_from(paths);
            }
        }
    }
    takes
}

/// The text that goes and the text that comes in one place of a file, in lines.
type Edit = (usize, usize);

fn cuts(edits: &[Edit], least: usize) -> bool {
    let (gone, come) = edits.iter().fold((0, 0), |all, one| (all.0 + one.0, all.1 + one.1));
    edits.iter().any(|(gone, come)| *gone >= least && *come == 0) || gone >= come + MANY_LINES
}

/// `old_string` and `new_string`, under the names that each agent has for them.
fn edit(fields: &Fields) -> Option<Edit> {
    let lines = |names: &[&str]| {
        let value = fields.iter().find(|(name, _)| names.contains(&plain(name).as_str()))?.1;
        Some(value.as_str()?.lines().filter(|line| !line.trim().is_empty()).count())
    };
    let old = lines(&["oldstring", "oldtext", "oldstr", "targetcontent"])?;
    Some((old, lines(&["newstring", "newtext", "newstr", "replacementcontent"]).unwrap_or(0)))
}

fn edits_in(value: &Value, found: &mut Vec<Edit>) {
    match value {
        Value::Array(all) => all.iter().for_each(|one| edits_in(one, found)),
        Value::Object(fields) => {
            found.extend(edit(fields));
            fields.values().for_each(|one| edits_in(one, found));
        }
        _ => {}
    }
}

/// The hunks of one file in a patch, as edits, from the lines after its name.
/// Only the lines of this file are gone through: the agent waits.
fn hunks(rest: Lines) -> Vec<Edit> {
    // Not at any `***`: Markdown has it, and `*** End of File` ends one hunk.
    let is_head = |line: &&str| head(line).is_some();
    let is_moved = |line: &&str| head(line).is_some_and(|(what, _)| what == "moveto");
    let mut edits: Vec<Edit> = vec![(0, 0)];
    for line in rest.skip_while(is_moved).take_while(|line| !is_head(line)) {
        let Some(edit) = edits.last_mut() else { break };
        match line.as_bytes().first() {
            Some(b'@') => edits.push((0, 0)),
            Some(b'-') if line.len() > 1 => edit.0 += 1,
            Some(b'+') => edit.1 += 1,
            _ => {}
        }
    }
    edits
}

/// What the call does. `None` when it names no command or no file: then
/// either the call would fail anyway, or the agent has changed its format.
fn kind(host: Host, tool: &str, input: &Fields, sent: &Fields) -> Option<CallKind> {
    // OpenClaw's `exec` can also be a script in its own language.
    let is_script = text(sent, &["tool_kind"]).is_some_and(|kind| kind.contains("code_mode"));
    let Some(does) = does(&plain(tool)).filter(|_| !is_script) else {
        return Some(CallKind::Other(tool.to_owned()));
    };
    let path = || text(input, &PATHS).map(|path| place(host, path));
    match does {
        Does::Shell => command(input).map(CallKind::Shell),
        Does::Python => {
            let code = text(input, &["code"])?;
            Some(CallKind::Shell(format!("python3 -c {}", quoted(code))))
        }
        // It may be a shell that waits there, so the text is read as one.
        // To look at the program or to stop it types nothing.
        Does::Type => Some(match text(input, &["data", "text", "literal", "chars", "input"]) {
            Some(typed) => CallKind::Shell(typed.to_owned()),
            None => CallKind::Other(tool.to_owned()),
        }),
        Does::Read => path().map(CallKind::Read),
        Does::Search => Some(search(host, tool, input)),
        Does::Write => written(vec![path()?], input, false),
        Does::Patch => {
            let mut files: Vec<PathBuf> = path().into_iter().collect();
            let named = patch(input).into_iter().flat_map(patched);
            files.extend(named.map(|(_, file)| place(host, file)));
            written(files, input, true)
        }
    }
}

fn written(paths: Vec<PathBuf>, input: &Fields, in_patch: bool) -> Option<CallKind> {
    if paths.is_empty() {
        return None;
    }
    let mut text = String::new();
    for (name, value) in input {
        new_text(&plain(name), value, in_patch, &mut text);
    }
    Some(if text.is_empty() { CallKind::Write(paths) } else { CallKind::WriteText { paths, text } })
}

/// Collects what a call puts into a file: every text but the names of files
/// and what is there now. Of a patch, only the lines it adds.
fn new_text(name: &str, value: &Value, in_patch: bool, into: &mut String) {
    let is_name = PATHS.iter().any(|path| plain(path) == name);
    if name.starts_with("old") || is_name || name == "description" {
        return;
    }
    match value {
        Value::String(text) if in_patch && !name.starts_with("new") => {
            for line in text.lines().filter_map(|line| line.strip_prefix('+')) {
                into.push_str(line);
                into.push('\n');
            }
        }
        Value::String(text) => {
            into.push_str(text);
            into.push('\n');
        }
        Value::Array(all) => all.iter().for_each(|one| new_text(name, one, in_patch, into)),
        Value::Object(all) => {
            for (name, value) in all {
                new_text(&plain(name), value, in_patch, into);
            }
        }
        _ => {}
    }
}

pub(super) fn patch(input: &Fields) -> Option<&str> {
    text(input, &["patch", "patch_text", "input", "command", "diff"])
}

/// The files named in a patch in the `*** Update File: …` format, each with
/// what becomes of it.
pub(super) fn patched(patch: &str) -> impl Iterator<Item = (String, &str)> {
    patched_with_rest(patch).map(|(what, file, _)| (what, file))
}

/// The same, each with the lines after it.
fn patched_with_rest(patch: &str) -> impl Iterator<Item = (String, &str, Lines<'_>)> {
    let mut lines = patch.lines();
    std::iter::from_fn(move || {
        loop {
            if let Some((what, file)) = head(lines.next()?) {
                return Some((what, file, lines.clone()));
            }
        }
    })
}

/// `*** Update File: a.ts` as what becomes of the file, and its name.
pub(super) fn head(line: &str) -> Option<(String, &str)> {
    let (what, file) = line.trim().strip_prefix("***")?.split_once(':')?;
    let what = plain(what);
    let names = ["addfile", "updatefile", "deletefile", "moveto"].contains(&what.as_str());
    (names && !file.trim().is_empty()).then(|| (what, file.trim()))
}

/// A search, as the command that prints the same. One that only lists the
/// names of files shows nothing of what is in them.
fn search(host: Host, tool: &str, input: &Fields) -> CallKind {
    let mode = text(input, &["output_mode"]).or((host == Host::Claude).then_some("files"));
    let names_only = mode.is_some_and(|mode| mode.starts_with("files") || mode == "count")
        || text(input, &["target"]) == Some("files");
    if names_only {
        return CallKind::Other(tool.to_owned());
    }
    let mut command = "rg -n --hidden".to_owned();
    for name in ["glob", "include", "file_glob", "includes"] {
        let globs = match field(input, &[name]) {
            Some(Value::String(glob)) => vec![glob.as_str()],
            Some(Value::Array(all)) => all.iter().filter_map(Value::as_str).collect(),
            _ => Vec::new(),
        };
        for glob in globs {
            command.push_str(" -g ");
            command.push_str(&quoted(glob));
        }
    }
    let pattern = text(input, &["pattern", "query"]).unwrap_or_default();
    let path = text(input, &["path", "search_path", "directory"]).unwrap_or(".");
    let path = place(host, path).to_string_lossy().into_owned();
    // A shell takes `~` for the home folder only outside quotes.
    let path = match path.strip_prefix('~').filter(|rest| rest.is_empty() || rest.starts_with('/'))
    {
        Some(rest) => format!("~{}", quoted(rest)),
        None => quoted(&path),
    };
    command.push_str(&format!(" -e {} -- {path}", quoted(pattern)));
    CallKind::Shell(command)
}

/// The command of a shell tool, with the variables the call sets for it. An
/// empty one does nothing, which is not the same as none at all.
fn command(input: &Fields) -> Option<String> {
    let mut command = match field(input, &["command", "command_line", "cmd"])? {
        Value::String(command) => command.clone(),
        Value::Array(words) => {
            let words = words.iter().map(|word| word.as_str().map(quoted));
            words.collect::<Option<Vec<_>>>()?.join(" ")
        }
        _ => return None,
    };
    if let Some(Value::Object(variables)) = field(input, &["env"]) {
        for (name, value) in variables {
            let value = value.as_str().map_or_else(|| value.to_string(), str::to_owned);
            command.insert_str(0, &format!("export {name}={}; ", quoted(&value)));
        }
    }
    Some(command)
}

/// The folder the call runs in: the call's own, inside the session's.
pub(super) fn folder(input: &Fields, sent: &Fields) -> Option<PathBuf> {
    let absolute = |folder: &str| Path::new(folder).is_absolute();
    let session = text(sent, &["cwd"]).filter(|folder| absolute(folder)).or_else(|| {
        let all = field(sent, &["workspace_roots", "workspace_paths"])?.as_array()?;
        all.first()?.as_str().filter(|folder| absolute(folder))
    });
    let session = session.or_else(|| text(sent, &["workspace_root"]).filter(|f| absolute(f)));
    match text(input, &["workdir", "working_directory", "cwd"]) {
        Some(own) if absolute(own) => Some(own.into()),
        // `~/app` is not in the session's folder, and rv does not know the
        // home folder here. Without a folder nothing counts as inside it.
        Some(own) if own.starts_with('~') => None,
        Some(own) => Some(Path::new(session?).join(own)),
        None => session.map(PathBuf::from),
    }
}

/// A file as the agent will open it. OpenClaw and older versions of Pi take
/// an `@` off the front; several take a `file://` address.
pub(super) fn place(host: Host, path: &str) -> PathBuf {
    let marked = matches!(host, Host::Openclaw | Host::Pi).then(|| path.strip_prefix('@'));
    let path = marked.flatten().unwrap_or(path);
    let Some(address) = path.strip_prefix("file://") else { return path.into() };
    let path = address.find('/').and_then(|at| address.get(at..)).unwrap_or(address);
    let mut bytes = Vec::with_capacity(path.len());
    let mut parts = path.split('%');
    bytes.extend_from_slice(parts.next().unwrap_or_default().as_bytes());
    for part in parts {
        let byte = part.get(..2).and_then(|digits| u8::from_str_radix(digits, 16).ok());
        match (byte, part.get(2..)) {
            (Some(byte), Some(rest)) => {
                bytes.push(byte);
                bytes.extend_from_slice(rest.as_bytes());
            }
            _ => {
                bytes.push(b'%');
                bytes.extend_from_slice(part.as_bytes());
            }
        }
    }
    String::from_utf8_lossy(&bytes).into_owned().into()
}

fn quoted(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// A name without case and punctuation: `tool_name` is `toolName`.
pub(super) fn plain(name: &str) -> String {
    let kept = |c: &char| !matches!(c, '_' | '-') && !c.is_whitespace() && !c.is_control();
    name.chars().filter(kept).flat_map(char::to_lowercase).collect()
}

/// The first of these fields that is there, by its exact name or by a
/// spelling of it.
pub(super) fn field<'a>(from: &'a Fields, names: &[&str]) -> Option<&'a Value> {
    names.iter().find_map(|name| {
        let exact = from.get(*name).filter(|value| !value.is_null());
        exact.or_else(|| {
            let name = plain(name);
            let spelled = from.iter().find(|(key, value)| plain(key) == name && !value.is_null());
            spelled.map(|(_, value)| value)
        })
    })
}

/// The first of these fields that holds text.
pub(super) fn text<'a>(from: &'a Fields, names: &[&str]) -> Option<&'a str> {
    names.iter().find_map(|name| field(from, &[name])?.as_str().filter(|text| !text.is_empty()))
}

/// The arguments of a tool. A model may write them as text, which the agent
/// then reads as JSON.
pub(super) fn fields(from: &Fields, names: &[&str]) -> Option<Fields> {
    match field(from, names)? {
        Value::Object(fields) => Some(fields.clone()),
        Value::String(text) => serde_json::from_str(text).ok(),
        _ => None,
    }
}
