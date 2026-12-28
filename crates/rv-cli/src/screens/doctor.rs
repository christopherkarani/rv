//! `rv doctor`: the answer first, then only what needs the person.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use jiff::Timestamp;
use rv_box::Readiness;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Config, Host, Paths, Result};
use rv_hooks::heard::knows_tool;
use rv_hooks::wiring::{self, Wired};
use rv_log::{Entry, Event, Log};
use serde_json::json;

use super::boxed::host_command;
use super::{log, off};
use crate::look::{self, Mark, Stage, Tone, agent, sentence};

/// Something that is not right.
struct Issue {
    /// It does not work. Otherwise it only needs a look.
    failed: bool,
    what: String,
    /// Why, and how to put it right.
    then: String,
}

/// So many agents are named with how fast each one answers. More are, too,
/// when a pipe reads it.
const NAMED: usize = 3;

/// What was found.
#[derive(Default)]
struct Found {
    issues: Vec<Issue>,
    /// What works, in a word or two each.
    working: Vec<String>,
    /// The agents whose hook answered, and how fast.
    answering: Vec<(String, Duration)>,
    /// `rv setup` can repair it.
    setup_helps: bool,
}

/// Claude knows two kinds of hooks, and rv is only in one.
const NOT_IN_SKILLS: &str = "Claude is guarded, but not inside skills";
/// What that means, and what to do.
pub(super) const SKILLS: &str =
    "A command inside a skill runs without asking rv. Setup adds the part that is missing.";

impl Found {
    fn as_json(&self) -> serde_json::Value {
        let issue = |issue: &Issue| json!({"failed": issue.failed, "what": issue.what, "then": look::plain(&issue.then)});
        let agents = |(name, took): &(String, Duration)| json!({"agent": name, "micros": u64::try_from(took.as_micros()).unwrap_or(u64::MAX)});
        json!({
            "works": self.issues.is_empty(),
            "issues": self.issues.iter().map(issue).collect::<Vec<_>>(),
            "answering": self.answering.iter().map(agents).collect::<Vec<_>>(),
            "working": self.working,
        })
    }

    fn working(&self) -> Vec<String> {
        let each = |(name, took): &(String, Duration)| format!("{name} (answers in {took:.0?})");
        let mut all: Vec<String> = self.answering.iter().map(each).collect();
        let slowest = self.answering.iter().map(|(_, took)| *took).max();
        if let Some(slowest) = slowest.filter(|_| all.len() > NAMED)
            && look::wrapped(&all.join(" · "), 2).len() > 1
        {
            all = vec![format!("{} agents (each answers within {slowest:.0?})", all.len())];
        }
        all.extend(self.working.iter().cloned());
        all
    }

    fn works(&mut self, what: impl Into<String>) {
        self.working.push(what.into());
    }

    fn failed(&mut self, what: impl Into<String>, then: &str) {
        self.issue(true, what.into(), then);
    }

    fn look(&mut self, what: impl Into<String>, then: &str) {
        self.issue(false, what.into(), then);
    }

    fn issue(&mut self, failed: bool, what: String, then: &str) {
        let end = if then.ends_with(['.', '!', '?']) { "" } else { "." };
        self.issues.push(Issue { failed, what, then: format!("{}{end}", sentence(then)) });
    }
}

/// Each agent's hook, a real call through it, the log folder, the key store
/// and whether boxes can run, with the one command that fixes each problem.
pub(super) fn show(json: bool, paths: &Paths) -> Result<ExitCode> {
    if !json {
        look::header("doctor", "");
    }
    let mut found = Found::default();
    let stage = if json { Stage::silent() } else { Stage::new() };
    let mut any = false;
    if is_not_set_up(paths) {
        any = true;
        not_set_up(paths, &stage, &mut found);
    } else {
        for host in Host::ALL {
            any |= check(host, paths, &stage, &mut found);
        }
    }
    if !any {
        found.look(
            "There is no agent on this computer",
            &format!("Install one, such as Claude Code, and run {COMMAND_NAME} setup"),
        );
    }
    let step = stage.step("", "Checking keys, log and boxes");
    agents_that_are_off_here(paths, &mut found);
    settings_elsewhere(paths, &mut found);
    unknown_tools(paths, &mut found);
    command(paths, &mut found);
    log(paths, &mut found);
    keys(paths, &mut found);
    if let Some((is_well, text)) = super::mcp::check(paths) {
        if is_well {
            found.works(text);
        } else {
            found.look("Your servers need a look", &format!("{text}. Run {COMMAND_NAME} mcp fix"));
        }
    }
    match rv_box::readiness(paths) {
        Readiness::Ready { .. } => found.works("boxes"),
        Readiness::No(why) => {
            // The start of a box said the same. New is what still works.
            let is_plain = |(name, _): &&(String, Duration)| name == agent(Host::Claude);
            let plain = found.answering.iter().find(is_plain).or(found.answering.first());
            let host =
                plain.and_then(|(name, _)| Host::ALL.into_iter().find(|host| agent(*host) == name));
            let end = if why.ends_with(['.', '!', '?']) { "" } else { "." };
            let still = host.map(|host| {
                format!("{end} Plain {} is still guarded, without a box", host_command(host))
            });
            found.look("Boxes can't start here", &format!("{why}{}", still.unwrap_or_default()));
        }
    }
    tools(paths, &mut found);
    step.shown();
    drop(stage);
    if json {
        look::data(&log::escaped(&found.as_json()));
        let has_failed = found.issues.iter().any(|issue| issue.failed);
        return Ok(if has_failed { ExitCode::FAILURE } else { ExitCode::SUCCESS });
    }
    Ok(report(&found))
}

/// Above the problems, how many there are of each kind.
fn verdict(failed: usize, looks: usize) -> String {
    let things = |many| if many == 1 { "thing" } else { "things" };
    let not = match failed {
        1 => "One thing doesn't work".to_owned(),
        many => format!("{} things don't work", look::number(many)),
    };
    let needs = if looks == 1 { "needs" } else { "need" };
    match (failed, looks) {
        (0, _) => format!("{} {} {needs} you", look::number(looks), things(looks)),
        (_, 0) => not,
        _ => format!("{not}, and {} {needs} you", look::lower(&look::number(looks))),
    }
}

fn report(found: &Found) -> ExitCode {
    // What failed comes first.
    let (failed, looks): (Vec<&Issue>, Vec<&Issue>) =
        found.issues.iter().partition(|issue| issue.failed);
    let checks =
        format!("{} checks", found.answering.len() + found.working.len() + found.issues.len());
    match (failed.len(), looks.len()) {
        (0, 0) => look::success("Everything works", &checks),
        (0, looks) => look::result(Mark::Partly, &verdict(0, looks), &checks),
        (failed, looks) => look::result(Mark::Stopped, &verdict(failed, looks), &checks),
    }
    for issue in failed.iter().chain(&looks) {
        look::blank();
        let tone = if issue.failed { Tone::Red } else { Tone::Amber };
        look::bar(tone, &issue.what, "", &look::plain(&issue.then));
    }
    let working = found.working();
    if !working.is_empty() {
        look::blank();
        look::detail(&format!("Working: {}", working.join(" · ")));
    }
    if found.setup_helps && found.issues.iter().all(|issue| issue.what == NOT_IN_SKILLS) {
        look::next("Guard them too", "rv setup");
    } else if found.setup_helps {
        look::next("Repair the agents", "rv setup");
    } else if found.issues.is_empty() {
        look::next("See what agents did", "rv log");
    } else {
        look::next("Check again", "rv doctor");
    }
    if failed.is_empty() { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

/// Whether there are agents, and rv was never set up for any of them.
pub(super) fn is_not_set_up(paths: &Paths) -> bool {
    let all = Host::ALL.map(|host| wiring::check(host, paths));
    let is_open = |one: &Result<Wired>| matches!(one, Ok(Wired::No));
    all.iter().any(is_open)
        && all.iter().all(|one| is_open(one) || matches!(one, Ok(Wired::NoAgent)))
}

/// One thing to say instead of one for each agent. A project may still guard
/// Claude by itself.
fn not_set_up(paths: &Paths, stage: &Stage, found: &mut Found) {
    let here = std::env::current_dir().unwrap_or_default();
    let name = agent(Host::Claude);
    let step = stage.step("", &format!("Asking {name}'s hook"));
    let proved = match wiring::check_project(&here, paths) {
        Ok(Wired::Yes) => wiring::prove(Host::Claude, paths).map(Some),
        Ok(Wired::Broken(why)) => Err(why),
        Ok(_) => Ok(None),
        Err(error) => Err(look::plainly(&error, paths.home())),
    };
    step.shown();
    let then = format!("Run {COMMAND_NAME} setup to guard every agent, in every folder");
    match proved {
        Ok(Some(took)) => {
            found.works(format!("{name} in this folder (answers in {took:.0?})"));
            found.look("rv guards only this folder", &then);
        }
        Ok(None) => found.failed("rv guards no agent yet", &then),
        Err(why) => {
            found.failed(format!("{name} is not guarded in this folder"), &why);
            found.look("rv guards no agent outside it", &then);
        }
    }
}

/// One agent. `false` when it is not on this computer.
fn check(host: Host, paths: &Paths, stage: &Stage, found: &mut Found) -> bool {
    let name = agent(host);
    let not_guarded = format!("{name} is not guarded");
    let is_partly = host == Host::Claude && wiring::misses_only_skills(paths).unwrap_or(false);
    let wired = match wiring::check(host, paths) {
        Ok(Wired::Broken(_)) if is_partly => {
            found.setup_helps = true;
            found.look(NOT_IN_SKILLS, SKILLS);
            Ok(Wired::Yes)
        }
        wired => wired,
    };
    let wired = match wired {
        Ok(wired) => wired,
        Err(error) => {
            found.failed(not_guarded, &look::plainly(&error, paths.home()));
            return true;
        }
    };
    if wired == Wired::NoAgent {
        return false;
    }
    let step = stage.step("", &format!("Asking {name}'s hook"));
    match wired {
        Wired::NoAgent => {}
        Wired::No => {
            found.setup_helps = true;
            found.failed(not_guarded, "Its settings do not name rv");
        }
        Wired::Broken(why) => {
            found.setup_helps |= !why.starts_with("its settings");
            found.failed(not_guarded, &why);
        }
        Wired::Yes | Wired::Waiting(_) => match (wiring::prove(host, paths), wired) {
            (Err(why), _) => {
                found.setup_helps = true;
                found.failed(not_guarded, &why);
            }
            (Ok(_), Wired::Waiting(what)) => {
                found.look(format!("{name} waits for your yes"), &waits(host, &what));
            }
            (Ok(took), _) => found.answering.push((name.to_owned(), took)),
        },
    }
    if let Some((what, then)) = too_old(host, paths) {
        found.look(what, &then);
    }
    step.shown();
    true
}

/// An agent that asks rv about less than a newer one would, and what to do.
pub(super) fn too_old(host: Host, paths: &Paths) -> Option<(String, String)> {
    if host != Host::Claude {
        return None;
    }
    let within = wiring::skills_run_unasked(paths).ok()??;
    let (name, there) = match within {
        Some(app) if app.contains(agent(host)) => (app.to_owned(), None),
        Some(app) => (format!("the {} in {app}", agent(host)), Some(app)),
        None => (format!("this {}", agent(host)), None),
    };
    let what = format!("{} is too old to ask rv about commands in skills", look::sentence(&name));
    let update = match there {
        Some(app) => format!("Update it there, or remove it from {app}"),
        None => "Update it".to_owned(),
    };
    Some((what, format!("{update}, then run {COMMAND_NAME} setup once more")))
}

/// What the person has to do before the agent asks rv.
pub(super) fn waits(host: Host, otherwise: &str) -> String {
    match host {
        Host::Codex => format!("Open Codex, type {} and say yes to rv", "/hooks"),
        _ => otherwise.to_owned(),
    }
}

fn agents_that_are_off_here(paths: &Paths, found: &mut Found) {
    let here = std::env::current_dir().unwrap_or_default();
    for off in off::here(&here, paths) {
        found.failed(off.says(), &off.then);
    }
}

fn settings_elsewhere(paths: &Paths, found: &mut Found) {
    for (host, why) in off::elsewhere(paths) {
        found.look(format!("{} reads its settings from elsewhere", agent(host)), &why);
    }
}

/// Tools that agents used this week and rv does not know, though they may be a
/// shell under a new name.
fn unknown_tools(paths: &Paths, found: &mut Found) {
    const WEEK: i64 = 7 * 24;
    let Ok(entries) = Log::at(paths.log()).entries() else { return };
    let now = Timestamp::now();
    let is_recent = |entry: &Entry| now.duration_since(entry.at).as_hours() < WEEK;
    let mut used: BTreeMap<&str, BTreeSet<String>> = BTreeMap::new();
    for entry in entries.map_while(Result::ok).take_while(is_recent) {
        if let (Some(host), Event::Unchecked { tool }) = (entry.host, entry.event)
            // A newer rv may know it by now.
            && !knows_tool(&tool)
        {
            used.entry(agent(host)).or_default().insert(look::plain(&tool));
        }
    }
    for (name, tools) in used {
        let all = tools.iter().take(NAMED).cloned().collect::<Vec<_>>().join(", ");
        let (what, it) = match tools.len() {
            1 => ("a tool", "It"),
            _ => ("tools", "Each"),
        };
        let then = format!(
            "{all}. {it} may run commands, and rv doesn't check them. A newer rv may know more: \
             {COMMAND_NAME} upgrade"
        );
        found.look(format!("{name} uses {what} that rv doesn't know"), &then);
    }
}

/// Whether the command can be typed.
fn command(paths: &Paths, found: &mut Found) {
    let on_path = std::env::var_os("PATH").is_some_and(|path| {
        std::env::split_paths(&path).any(|folder| {
            let program = std::fs::canonicalize(folder.join(COMMAND_NAME));
            program.is_ok_and(|program| Some(program) == paths.binary().canonicalize().ok())
        })
    });
    if on_path {
        found.works("command");
    } else {
        found.look(
            format!("{COMMAND_NAME} can't be typed everywhere"),
            "Add ~/.local/bin to the PATH in your shell's settings",
        );
    }
}

/// The tools the person turned on.
fn tools(paths: &Paths, found: &mut Found) {
    let config = Config::load_or_last(&paths.config());
    if Config::load(&paths.config()).is_err() {
        let file = look::place(&paths.config(), paths.home());
        if config.packs.is_empty() {
            let then = format!(
                "{file} is damaged. Turn them on again with {COMMAND_NAME} protect and the \
                 tool's name"
            );
            found.failed("The tools you turned on are off", &then);
        } else {
            let then = format!(
                "{file} can't be read, so rv goes by what it saved last. {COMMAND_NAME} protect \
                 writes it anew"
            );
            found.look("The list of your tools is damaged", &then);
        }
    }
    let on = rv_packs::PACKS.iter().filter(|pack| config.packs.contains(pack.id));
    on.for_each(|pack| found.works(pack.title));
}

/// Which keys rv keeps. Not whether they open: that may ask the person.
fn keys(paths: &Paths, found: &mut Found) {
    match rv_keys::index::load(&paths.keys()) {
        Ok(kept) if kept.is_empty() => {}
        Ok(kept) => found.works(look::count(kept.len(), "key", "keys")),
        Err(error) => {
            found.failed("rv can't read its list of keys", &look::plainly(&error, paths.home()));
        }
    }
}

/// Whether a line can be added to this month's file, or a file to the folder.
fn log(paths: &Paths, found: &mut Found) {
    let folder = paths.log();
    match try_log(&folder) {
        Ok(()) => found.works("log"),
        Err(error) => {
            let folder = look::place(&folder, paths.home());
            found.failed(
                "rv can't write its log",
                &format!("{folder} can't be written: {}", rv_core::error::said(&error)),
            );
        }
    }
}

fn try_log(folder: &Path) -> std::io::Result<()> {
    let newest = std::fs::read_dir(folder)
        .ok()
        .and_then(|all| all.filter_map(|entry| Some(entry.ok()?.path())).max());
    let trial = folder.join(format!(".doctor-{}", std::process::id()));
    std::fs::create_dir_all(folder)?;
    std::fs::write(&trial, "")?;
    std::fs::remove_file(&trial)?;
    if let Some(file) = newest {
        std::fs::OpenOptions::new().append(true).open(file)?;
    }
    Ok(())
}
