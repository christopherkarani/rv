//! `rv upgrade`: the newest rv, or the one before.
//!
//! The new one has to show what it does before it guards anything: it is
//! asked about what every rv stops, and about what agents ran here last. Once
//! it is in place every hook is asked. When one of these fails, the rv that
//! was there stays, or comes back.

use std::collections::HashMap;
use std::io::BufRead as _;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};

use jiff::{SignedDuration, Timestamp};
use rv_box::run::Run;
use rv_core::{CallKind, Error, Host, Paths, Result, Takes, ToolCall};
use rv_guard::{DEADLINE, judge_in_time};
use rv_hooks::wiring::{self, Wired};
use rv_log::{Event, Log};
use serde::{Deserialize, Serialize};

use crate::args::Inner;
use crate::look::{self, Arrived, Mark, Question, Stage, Tone, agent, grey};
use crate::release::{self, New, Release, Version};
use crate::{hook, person};

pub(super) fn show(undo: bool, list: bool, paths: &Paths) -> Result<ExitCode> {
    if list {
        self::list(paths);
        return Ok(ExitCode::SUCCESS);
    }
    person::check(if undo { "go back to an earlier rv" } else { "upgrade rv" })?;
    if undo { back(paths) } else { newest(paths) }
}

fn list(paths: &Paths) {
    let own = Version::own();
    look::header("upgrade", "on this computer");
    let kept = release::kept(paths);
    let row = |mark, version: &Version, text| {
        look::say(&look::line(mark, &version.to_string(), text, ""));
    };
    for version in kept.iter().filter(|version| **version > own) {
        row(Mark::Off, version, "kept");
    }
    row(Mark::On, &own, "on");
    for version in kept.iter().filter(|version| **version < own) {
        row(Mark::Off, version, "kept");
    }
    if kept.iter().any(|version| *version < own) {
        look::next("Go back to the one before", "rv upgrade --undo");
    } else {
        look::next("Get the newest", "rv upgrade");
    }
}

fn newest(paths: &Paths) -> Result<ExitCode> {
    let own = Version::own();
    look::header("upgrade", &format!("from {own}"));
    let stage = Stage::new();
    let step = stage.step("Newest", "Asking for the newest rv");
    let release = Release::newest(paths)?;
    if release.version <= own {
        drop(step);
        drop(stage);
        look::result(Mark::Done, &format!("rv {own} is the newest"), "");
        return Ok(ExitCode::SUCCESS);
    }
    let version = release.version.clone();
    step.done(&format!("rv {version}"));

    let step = stage.step("Download", &format!("Getting rv {version}"));
    let mut arrived = Arrived::new();
    let new = release.get(&mut |now, all| {
        if all > 0 {
            arrived.now(now, all);
            step.bar(&arrived);
        }
    })?;
    step.done("signed by rv's release key");

    let step = stage.step("Test stop", &format!("Asking rv {version} about harmful commands"));
    if let Some(why) = new.wrong_answer() {
        step.became(Mark::Stopped, &look::lower(&why));
        drop(stage);
        not_switched(&own, &format!("{why}. Nothing changed."));
        return Ok(ExitCode::FAILURE);
    }
    step.done(&format!("rv {version} stops what it must"));

    let step = stage.step("Rehearsal", "Asking it about what your agents ran last week");
    match rehearsal(&new, paths) {
        Rehearsal::Nothing => drop(step),
        Rehearsal::Failed => {
            step.became(Mark::Stopped, "it gave no answers");
            drop(stage);
            not_switched(&own, &format!("rv {version} did not answer. Nothing changed."));
            return Ok(ExitCode::FAILURE);
        }
        Rehearsal::Done { asked, others } if others.is_empty() => step.done(&format!(
            "the same answers to your last {}",
            look::count(asked, "command", "commands")
        )),
        Rehearsal::Done { asked, others } => {
            let many = look::count(others.len(), "gets another answer", "get another answer");
            step.became(
                Mark::Partly,
                &format!("of your last {}, {many}", look::count(asked, "command", "commands")),
            );
            drop(stage);
            show_others(&others);
            look::blank();
            if Question::yes(&format!("Switch to rv {version}?")).put() != 0 {
                look::detail(&format!("Nothing changed. rv {own} is still guarding."));
                return Ok(ExitCode::SUCCESS);
            }
            return switch(Stage::new(), &new, paths);
        }
    }
    switch(stage, &new, paths)
}

fn back(paths: &Paths) -> Result<ExitCode> {
    let own = Version::own();
    let Some(old) = release::before(paths) else {
        return Err(Error::NotFound {
            what: format!("There is no version before {own} on this computer."),
            try_this: Some("rv upgrade --list"),
        });
    };
    look::header("upgrade", &format!("{own} → {}", old.version));
    let stage = Stage::new();
    let step =
        stage.step("Test stop", &format!("Asking rv {} about harmful commands", old.version));
    if let Some(why) = old.wrong_answer() {
        step.became(Mark::Stopped, &look::lower(&why));
        drop(stage);
        not_switched(&own, &format!("{why}. Nothing changed."));
        return Ok(ExitCode::FAILURE);
    }
    step.done(&format!("rv {} stops what it must", old.version));
    switch(stage, &old, paths)
}

/// Puts `new` in place and has it ask every hook. When one fails, this rv
/// comes back.
fn switch(stage: Stage, new: &New, paths: &Paths) -> Result<ExitCode> {
    let (own, version) = (Version::own(), &new.version);
    let guarded: Vec<Host> = Host::ALL
        .into_iter()
        .filter(|host| matches!(wiring::check(*host, paths), Ok(Wired::Yes | Wired::Waiting(_))))
        .collect();
    let step = stage.step("Switch", &format!("Switching to rv {version}"));
    new.switch(paths)?;
    if let Err(why) = settled(&guarded, paths) {
        step.doing(&format!("Going back to rv {own}"));
        let came_back = release::of(&own, paths).take_place(paths);
        let came_back =
            came_back.map_err(|e| e.to_string()).and_then(|()| settled(&guarded, paths));
        step.became(Mark::Stopped, &look::plain(&why));
        drop(stage);
        return match came_back {
            Ok(()) => {
                not_switched(&own, &format!("{why}. rv {own} is back."));
                Ok(ExitCode::FAILURE)
            }
            Err(more) => {
                look::blank();
                look::result(Mark::Stopped, "rv may not be guarding your agents", "");
                look::detail(&format!("{why}. Going back failed too: {more}."));
                look::next("Repair it", "rv setup");
                Ok(ExitCode::FAILURE)
            }
        };
    }
    release::clear_old(version, paths);
    step.done(&match guarded.len() {
        0 => "done".to_owned(),
        _ => "every hook answers".to_owned(),
    });
    drop(stage);
    look::blank();
    let names: Vec<String> = guarded.iter().map(|host| agent(*host).to_owned()).collect();
    if names.is_empty() {
        look::success(&format!("rv {version} is in place"), "");
    } else {
        look::success(&format!("rv {version} is guarding {}", look::agents(&names, 24)), "");
    }
    let boxes = Run::others(paths).map_or(0, |others| others.count);
    if boxes > 0 {
        let what = look::count(boxes, "box that is open keeps", "boxes that are open keep");
        look::detail(&format!("{what} rv {own} until the agent ends."));
    }
    if *version > own {
        look::next("Changed your mind", "rv upgrade --undo");
    } else {
        look::next("Go forward again", "rv upgrade");
    }
    Ok(ExitCode::SUCCESS)
}

fn not_switched(own: &Version, why: &str) {
    look::blank();
    look::result(Mark::Partly, &format!("rv {own} is still guarding"), "");
    look::detail(why);
}

/// Has the rv that is in place write and ask the hooks of these agents.
fn settled(hosts: &[Host], paths: &Paths) -> Result<(), String> {
    let mut rv = Command::new(paths.binary());
    rv.args(["upgrade", "settle"]).args(hosts.iter().map(|host| host.word()));
    let said = rv
        .stdin(Stdio::null())
        .output()
        .map_err(|why| format!("It does not start: {}", rv_core::error::said(&why)))?;
    if said.status.success() {
        return Ok(());
    }
    let text = String::from_utf8_lossy(&said.stdout);
    let why = text.lines().next().filter(|line| !line.is_empty());
    Err(why.unwrap_or("It ended before every hook answered").trim_end_matches('.').to_owned())
}

pub(super) fn inner(asked: &Inner, paths: &Paths) -> Result<ExitCode> {
    match asked {
        Inner::Rehearse { root } => rehearse(root),
        Inner::Settle { hosts } => {
            for host in hosts.iter().filter_map(|word| Host::from_word(word)) {
                let settled = wiring::install(host, paths)
                    .map_err(|error| look::plainly(&error, paths.home()))
                    .and_then(|()| wiring::prove(host, paths).map(drop));
                if let Err(why) = settled {
                    look::data(&look::plain(&format!("{}: {why}", agent(host))));
                    return Ok(ExitCode::FAILURE);
                }
            }
            Ok(ExitCode::SUCCESS)
        }
    }
}

/// A command that an agent ran, as both versions are asked about it. The names
/// are what an earlier rv sends to a later one, so they stay.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
struct Asked {
    host: Host,
    cwd: Option<PathBuf>,
    command: String,
}

impl Asked {
    fn is_stopped(&self, paths: &Paths) -> bool {
        let call = ToolCall {
            host: self.host,
            session: None,
            cwd: self.cwd.clone(),
            kind: CallKind::Shell(self.command.clone()),
            takes: Takes::default(),
        };
        judge_in_time(&call, &hook::around(&call, Some(paths)), DEADLINE).stops()
    }
}

/// Answers for the rv in `root`, which may be another version. It reads every
/// question before it answers, and runs nothing.
pub(super) fn rehearse(root: &Path) -> Result<ExitCode> {
    let paths = Paths::at(root, root.parent().unwrap_or(root));
    let lines: Vec<String> = std::io::stdin()
        .lock()
        .lines()
        .collect::<Result<_, _>>()
        .map_err(Error::file("Reading", Path::new("the calls")))?;
    for line in lines {
        let asked: Asked = serde_json::from_str(&line)
            .map_err(|e| Error::NotHere(format!("This is no call: {e}")))?;
        look::data(&asked.is_stopped(&paths).to_string());
    }
    Ok(ExitCode::SUCCESS)
}

enum Rehearsal {
    /// No agent ran anything.
    Nothing,
    Failed,
    Done {
        asked: usize,
        others: Vec<Other>,
    },
}

/// A command that the new rv answers differently.
struct Other {
    command: String,
    stops_now: bool,
    times: usize,
}

/// Asks both versions about the commands of the last week.
fn rehearsal(new: &New, paths: &Paths) -> Rehearsal {
    const DAYS: i64 = 7;
    /// Different ones. Both versions answer thousands in a few seconds.
    const MOST: usize = 2_000;
    let since = Timestamp::now() - SignedDuration::from_hours(DAYS * 24);
    let mut calls: Vec<Asked> = Vec::new();
    let mut times: HashMap<Asked, usize> = HashMap::new();
    for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
        if entry.at < since || calls.len() >= MOST {
            break;
        }
        let Event::Judged { kind, what, .. } = entry.event else { continue };
        let Some(host) = entry.host.filter(|_| kind == "shell") else { continue };
        let asked = Asked { host, cwd: entry.cwd, command: what };
        let seen = times.entry(asked.clone()).or_insert(0);
        *seen += 1;
        if *seen == 1 {
            calls.push(asked);
        }
    }
    if calls.is_empty() {
        return Rehearsal::Nothing;
    }
    let lines: Option<String> =
        calls.iter().map(|call| serde_json::to_string(call).ok().map(|line| line + "\n")).collect();
    let Some(theirs) = lines.and_then(|lines| new.rehearse(&lines, paths)) else {
        return Rehearsal::Failed;
    };
    if theirs.len() != calls.len() {
        return Rehearsal::Failed;
    }
    let others = calls.iter().zip(theirs).filter(|(call, stops)| call.is_stopped(paths) != *stops);
    let others = others.map(|(call, stops_now)| Other {
        command: call.command.clone(),
        stops_now,
        times: times.get(call).copied().unwrap_or(1),
    });
    Rehearsal::Done { asked: times.values().sum(), others: others.collect() }
}

fn show_others(all: &[Other]) {
    const MOST: usize = 8;
    for other in all.iter().take(MOST) {
        let (tone, says) =
            if other.stops_now { (Tone::Red, "now stops") } else { (Tone::Green, "now runs") };
        let command = look::cut(&look::plain(&other.command), 44);
        let times = if other.times == 1 { String::new() } else { format!("{}×", other.times) };
        let line = format!("{}{command}", grey(&look::pad(says, 11)));
        look::say(&look::beside(&look::bar_line(tone, &line), &grey(&times)));
    }
    if let Some(more) = all.len().checked_sub(MOST).filter(|more| *more > 0) {
        look::detail(&format!("and {}", look::count(more, "more", "more")));
    }
}
