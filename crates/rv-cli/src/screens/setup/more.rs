//! The sections of setup after the agents: the apps' MCP servers, the keys
//! that agents can read, and the box. Each asks only about what is new, and
//! says in one line what rv has already.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rv_core::{Paths, Result};
use rv_keys::index;
use rv_log::Log;
use rv_mcp::{Servers, Vault};

use super::boxes;
use super::seen::{Of, Seen};
use crate::look::{self, Answer, Mark, Stage, Tick, blue, grey};
use crate::screens::keys::bring as keys;
use crate::screens::mcp::bring::{self as servers, Why};

/// How far back the log is read for the projects that agents worked in.
const ENTRIES: usize = 5000;
/// Projects whose `.env` files are read, at most.
const PROJECTS: usize = 60;
/// What a list of servers left behind is told one by one, up to this many.
const ONE_BY_ONE: usize = 2;

/// What setup has done, for its last lines.
#[derive(Debug, Default)]
pub(super) struct Brought {
    /// Servers that every agent has now, from before too.
    pub(super) servers: usize,
    /// Keys that rv keeps now, from before too.
    pub(super) keys: usize,
    /// What is left to the person: a sentence and what to type.
    pub(super) left: Vec<(String, Vec<String>)>,
}

/// The three sections. `None` when the person left in the middle.
pub(super) fn bring(paths: &Paths, asked: Answer) -> Result<Option<Brought>> {
    let here = std::env::current_dir().unwrap_or_else(|_| paths.home().to_path_buf());
    let mut seen = Seen::read(paths);
    let mut brought = Brought::default();
    let mut is_new = false;
    // One store for both: it may ask for its password, once.
    let vault = Vault::new(paths);

    let mut offered = servers::offers(paths, here.clone())?;
    offered.only_new(|id| !seen.has(Of::Servers, id));
    if offered.ticks.is_empty() {
        let all = servers_in_rv(paths);
        if all > 0 {
            told(Mark::Done, "Servers", &format!("{all} in every agent and box"), None);
        }
    } else {
        is_new = true;
        look::blank();
        look::section("MCP servers");
        let ask = "Which servers should every agent and box get?";
        let places = offered.places.clone();
        let hint = "Found in your apps, picked";
        if look::ticks(ask, hint, &mut offered.ticks, &places, "servers", asked).is_none() {
            return Ok(None);
        }
        seen.add(Of::Servers, offered.ids.clone());
        seen.write(paths);
        if offered.ticks.iter().any(|tick| tick.on) {
            let many = offered.ticks.iter().filter(|tick| tick.on).count();
            let came = servers::bring(paths, here.clone(), offered, &vault)?;
            let shared = look::count(came.shared.len(), "server", "servers");
            let tools = if many > 8 {
                format!(" · {}", look::count(came.tools, "tool", "tools"))
            } else {
                String::new()
            };
            if !came.shared.is_empty() {
                told(
                    Mark::Done,
                    "Shared",
                    &format!("{shared} in every agent and box{tools}"),
                    None,
                );
            }
            if servers::is_many(came.tools) {
                look::info("Past 40 tools, other agents get two: find a tool, and use it.");
            }
            brought.left.extend(left_servers(&came.left));
            if came.is_stopped && came.shared.is_empty() && came.left.is_empty() {
                return Ok(None);
            }
        } else {
            told(Mark::Off, "Servers", "none · your apps keep their own", None);
        }
    }
    brought.servers = servers_in_rv(paths);

    let projects = projects(paths, &here);
    let mut offered = keys::offers(paths, &projects)?;
    offered.only_new(|id| !seen.has(Of::Keys, id));
    if offered.ticks.is_empty() {
        let all = keys_in_rv(paths);
        if all > 0 {
            told(
                Mark::Done,
                "Keys",
                &format!("{} in rv · boxes get stand-ins", look::count(all, "key", "keys")),
                None,
            );
        }
    } else {
        is_new = true;
        look::blank();
        look::section("API keys");
        let store = vault.store()?;
        let there = keys::there(&*store);
        let ask = format!("Which keys should rv keep {there}?");
        let places = offered.places.clone();
        let hint = "Agents can read these today, picked";
        if look::ticks(&ask, hint, &mut offered.ticks, &places, "keys", asked).is_none() {
            return Ok(None);
        }
        seen.add(Of::Keys, offered.ids.clone());
        seen.write(paths);
        let unknown = std::mem::take(&mut offered.unknown);
        if offered.ticks.iter().any(|tick| tick.on) {
            let since = Instant::now();
            let kept = keys::keep(paths, offered, &*store)?;
            let what = look::count(kept.count, "key", "keys");
            told(
                Mark::Done,
                "Kept",
                &format!("{what} {there} · boxes get stand-ins"),
                Some(since.elapsed()),
            );
            stay(&unknown);
            let many = keys::in_many(&kept, paths);
            if many > 0 {
                let are = if many == 1 { "is" } else { "are" };
                look::info(&format!(
                    "{} {are} in more than one project. Each project keeps its own.",
                    look::count(many, "key", "keys")
                ));
            }
            if kept.count > 0 {
                let files = kept.files(paths);
                let them = if kept.count == 1 { "it" } else { "them" };
                match look::yes_or_no(&format!("Take {them} out of {files}?"), false, asked) {
                    None => return Ok(None),
                    Some(false) => {}
                    Some(true) => {
                        let since = Instant::now();
                        match keys::take_out(paths, &kept, &*store) {
                            Ok(()) => {
                                let says = format!("{files} now say rv keeps {them}");
                                told(Mark::Done, "Moved", &says, Some(since.elapsed()));
                            }
                            Err(why) => {
                                let why = look::plainly(&why, paths.home());
                                told(Mark::Partly, "Moved", &why, None);
                            }
                        }
                    }
                }
            }
        } else {
            told(Mark::Off, "Keys", "none · they stay where they are", None);
        }
    }
    brought.keys = keys_in_rv(paths);

    if let Some(size) = boxes::wanted(paths) {
        is_new = true;
        look::blank();
        look::section("Box");
        let ask = match size {
            0 => "Get what boxes run on now?".to_owned(),
            _ => format!("Download the box now? {}", gigabytes(size)),
        };
        match look::yes_or_no(&ask, true, asked) {
            None => return Ok(None),
            Some(true) if boxes::start() => {
                let claude = look::typed("rv claude");
                look::info(&format!(
                    "Downloading in the background. {claude} waits for it if it has to."
                ));
            }
            Some(true) => {
                told(Mark::Off, "Box", "could not start · it comes with the first rv claude", None)
            }
            Some(false) => told(Mark::Off, "Box", "downloads with the first rv claude", None),
        }
    } else if boxes::is_ready(paths) {
        told(Mark::Done, "Box", "ready", None);
    }
    if !is_new {
        look::blank();
        look::info("Nothing new since the last setup.");
    }
    Ok(Some(brought))
}

/// `ACME_API_KEY stays in ~/.zshrc: rv doesn't know its site.`
fn stay(unknown: &[(String, String)]) {
    match unknown {
        [] => {}
        [(name, file)] => look::info(&format!("{name} stays in {file}: rv doesn't know its site.")),
        many => look::info(&format!(
            "{} keys stay where they are: rv doesn't know their sites.",
            many.len()
        )),
    }
}

/// Without a person: what setup would offer, once. Nothing is asked, kept or
/// changed. The keys show where they are, never how they end.
pub(super) fn only_show(paths: &Paths) -> Brought {
    let brought =
        Brought { servers: servers_in_rv(paths), keys: keys_in_rv(paths), left: Vec::new() };
    let here = std::env::current_dir().unwrap_or_else(|_| paths.home().to_path_buf());
    let servers = servers::offers(paths, here.clone()).map(|offered| offered.ticks);
    let keys = keys::offers(paths, &projects(paths, &here)).map(|offered| offered.ticks);
    let (servers, keys) = (servers.unwrap_or_default(), keys.unwrap_or_default());
    if servers.is_empty() && keys.is_empty() {
        return brought;
    }
    if !servers.is_empty() {
        look::blank();
        look::section("MCP servers");
        look::print_ticks("Which servers should every agent and box get?", &servers);
    }
    if !keys.is_empty() {
        look::blank();
        look::section("API keys");
        let keys: Vec<Tick> = keys
            .into_iter()
            .map(|tick| {
                let file = tick.note.split(" · ").next().unwrap_or_default().to_owned();
                Tick { note: file, ..tick }
            })
            .collect();
        look::print_ticks("Which keys should rv keep?", &keys);
    }
    look::blank();
    let setup = look::typed("rv setup");
    look::info(&format!("Only a person can bring servers and keys in. Run: {}", blue(&setup)));
    brought
}

/// The servers that every agent has.
fn servers_in_rv(paths: &Paths) -> usize {
    let all = Servers::at(paths.servers()).all().unwrap_or_default();
    all.iter().filter(|server| server.on).count()
}

fn keys_in_rv(paths: &Paths) -> usize {
    index::load(&paths.keys()).map_or(0, |keys| keys.len())
}

/// The projects that agents worked in, the newest first, and this one.
fn projects(paths: &Paths, here: &Path) -> Vec<PathBuf> {
    let mut all = vec![index::project(here)];
    let entries = Log::at(paths.log()).newest(ENTRIES, |_| true).unwrap_or_default();
    for entry in entries {
        let Some(cwd) = entry.cwd else { continue };
        let project = index::project(&cwd);
        if !all.contains(&project) && project.is_dir() {
            all.push(project);
        }
        if all.len() >= PROJECTS {
            break;
        }
    }
    // The home folder's own files are the shell's, which are read anyway.
    all.retain(|project| project != paths.home());
    all
}

/// `1.2 GB`
fn gigabytes(bytes: u64) -> String {
    format!("{}.{} GB", bytes / 1_000_000_000, bytes / 100_000_000 % 10)
}

/// A ✓ line in the shape of setup's steps.
fn told(mark: Mark, label: &str, text: &str, took: Option<Duration>) {
    let stage = Stage::new();
    stage.in_sections();
    stage.tell(mark, label, text, took);
}

/// What the person can do about servers that stay in their apps.
fn left_servers(left: &[servers::Left]) -> Vec<(String, Vec<String>)> {
    let told: Vec<&servers::Left> = left.iter().filter(|one| one.why != Why::NotStarted).collect();
    if told.is_empty() {
        return Vec::new();
    }
    let all_sign_in = told.iter().all(|one| one.why == Why::NotSignedIn);
    if told.len() <= ONE_BY_ONE && all_sign_in {
        return told
            .iter()
            .map(|one| {
                let says = format!(
                    "{} is not signed in. It stays in {} until you run:",
                    one.title, one.apps
                );
                (says, vec![blue(&look::typed(&format!("rv mcp add {}", one.name)))])
            })
            .collect();
    }
    if let [one] = told.as_slice() {
        let why = match &one.why {
            Why::NoAnswer(_) => "it didn't answer",
            Why::WantsKey => "it wants a key",
            _ => "it is not signed in",
        };
        let says = format!("{} stays in {}: {why}. To try it again:", one.title, one.apps);
        return vec![(says, vec![blue(&look::typed(&format!("rv mcp add {}", one.name)))])];
    }
    let count = |why: fn(&Why) -> bool| told.iter().filter(|one| why(&one.why)).count();
    let mut parts = Vec::new();
    let not_signed = count(|why| *why == Why::NotSignedIn);
    if not_signed > 0 {
        parts.push(format!("{not_signed} not signed in"));
    }
    let silent = count(|why| matches!(why, Why::NoAnswer(_)));
    if silent > 0 {
        parts.push(format!("{silent} didn't answer"));
    }
    let keys = count(|why| *why == Why::WantsKey);
    if keys > 0 {
        parts.push(format!("{keys} want a key"));
    }
    let stay = if told.len() == 1 { "stays in its app" } else { "stay in their apps" };
    let says = format!("{} {stay}: {}.", told.len(), parts.join(", "));
    let list = look::typed("rv mcp");
    let one = look::typed("rv mcp add NAME");
    vec![(
        says,
        vec![format!("{}  {}", blue(&list), grey(&format!("lists them · {one} adds one")))],
    )]
}
