//! `rv doctor`: the answer first, then only what needs the person.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use rv_box::Readiness;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Config, Host, Paths, Result};
use rv_guard::rules::agent_settings::turns_hooks_off;
use rv_hooks::wiring::{self, Wired};

use crate::look::{self, Mark, Stage, Tone, agent, sentence};

/// Something that is not right.
struct Issue {
    /// It does not work. Otherwise it only needs a look.
    failed: bool,
    what: String,
    /// Why, and how to put it right.
    then: String,
}

/// What was found.
#[derive(Default)]
struct Found {
    issues: Vec<Issue>,
    /// What works, in a word or two each.
    working: Vec<String>,
    /// `rv setup` can repair it.
    setup_helps: bool,
}

impl Found {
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
pub(super) fn show(paths: &Paths) -> Result<ExitCode> {
    look::header("doctor", "");
    let mut found = Found::default();
    let stage = Stage::new();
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
    hooks_turned_off_here(paths, &mut found);
    settings_elsewhere(paths, &mut found);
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
        Readiness::No(why) => found.look("Boxes can't start here", &why),
    }
    tools(paths, &mut found);
    step.shown();
    drop(stage);
    Ok(report(&found))
}

fn report(found: &Found) -> ExitCode {
    // What failed comes first.
    let (failed, looks): (Vec<&Issue>, Vec<&Issue>) =
        found.issues.iter().partition(|issue| issue.failed);
    let checks = format!("{} checks", found.working.len() + found.issues.len());
    match (failed.len(), looks.len()) {
        (0, 0) => look::success("Everything works", &checks),
        (0, 1) => look::result(Mark::Partly, "One thing needs you", &checks),
        (0, many) => {
            look::result(Mark::Partly, &format!("{} things need you", look::number(many)), &checks);
        }
        (1, _) => look::result(Mark::Stopped, "One thing doesn't work", &checks),
        (many, _) => {
            let text = format!("{} things don't work", look::number(many));
            look::result(Mark::Stopped, &text, &checks);
        }
    }
    for issue in failed.iter().chain(&looks) {
        look::blank();
        let tone = if issue.failed { Tone::Red } else { Tone::Amber };
        look::bar(tone, &issue.what, "", &look::plain(&issue.then));
    }
    if !found.working.is_empty() {
        look::blank();
        look::detail(&format!("Working: {}", found.working.join(" · ")));
    }
    if found.setup_helps {
        look::next("Repair the agents", "rv setup");
    } else if found.issues.is_empty() {
        look::next("See what agents did", "rv log");
    } else {
        look::next("Check again", "rv doctor");
    }
    if failed.is_empty() { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

/// Whether there are agents, and rv was never set up for any of them.
fn is_not_set_up(paths: &Paths) -> bool {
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
    let wired = match wiring::check(host, paths) {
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
            (Ok(took), _) => found.works(format!("{name} (answers in {took:.0?})")),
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
    let is_old = host == Host::Claude && wiring::skills_run_unasked(paths).unwrap_or(false);
    let what = format!("This {} is too old to ask rv about commands in skills", agent(host));
    is_old.then(|| (what, format!("Update it, then run {COMMAND_NAME} setup once more")))
}

/// What the person has to do before the agent asks rv.
pub(super) fn waits(host: Host, otherwise: &str) -> String {
    match host {
        Host::Codex => format!("Open Codex, type {} and say yes to rv", "/hooks"),
        _ => otherwise.to_owned(),
    }
}

/// What rv says about a project that turns Claude's hooks off.
pub(super) const OFF_HERE: &str = "This project keeps Claude from asking rv";

/// The settings, for this folder, that turn hooks off for Claude. A project
/// can bring them along with a clone.
pub(super) fn hooks_off_in(here: &Path, paths: &Paths) -> Vec<String> {
    let mut found = Vec::new();
    for folder in here.ancestors().take_while(|folder| *folder != paths.home()) {
        for file in ["settings.json", "settings.local.json"] {
            let file = folder.join(".claude").join(file);
            if std::fs::read_to_string(&file).is_ok_and(|text| turns_hooks_off(&text)) {
                found.push(look::place(&file, paths.home()));
            }
        }
    }
    found
}

/// How to have rv asked again in such a project.
pub(super) fn turn_on(files: &[String]) -> String {
    format!("Take disableAllHooks out of {}", look::and(files))
}

fn hooks_turned_off_here(paths: &Paths, found: &mut Found) {
    let here = std::env::current_dir().unwrap_or_default();
    let files = hooks_off_in(&here, paths);
    if !files.is_empty() {
        found.failed(OFF_HERE, &turn_on(&files));
    }
}

/// Variables that make an agent read its settings from another folder than
/// the one `rv setup` writes to.
fn settings_elsewhere(paths: &Paths, found: &mut Found) {
    for (variable, host, usual) in [
        ("CLAUDE_CONFIG_DIR", Host::Claude, ".claude"),
        ("CODEX_HOME", Host::Codex, ".codex"),
        ("OPENCODE_CONFIG_DIR", Host::Opencode, ".config/opencode"),
        ("PI_CODING_AGENT_DIR", Host::Pi, ".pi/agent"),
        ("HERMES_HOME", Host::Hermes, ".hermes"),
        ("OPENCLAW_STATE_DIR", Host::Openclaw, ".openclaw"),
    ] {
        let Some(folder) = std::env::var_os(variable).map(PathBuf::from) else { continue };
        if folder.as_os_str().is_empty() || folder == paths.home().join(usual) {
            continue;
        }
        let then = format!("{variable} is set, and rv does not wire the folder it names");
        found.look(format!("{} reads its settings from elsewhere", agent(host)), &then);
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
    match Config::load(&paths.config()) {
        Ok(config) => {
            let on = rv_packs::PACKS.iter().filter(|pack| config.packs.contains(pack.id));
            on.for_each(|pack| found.works(pack.title));
        }
        Err(_) => {
            let file = look::place(&paths.config(), paths.home());
            let then = format!(
                "{file} is damaged. Turn them on again with {COMMAND_NAME} protect and the \
                 tool's name"
            );
            found.failed("The tools you turned on are off", &then);
        }
    }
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
            found.failed("rv can't write its log", &format!("{folder} can't be written: {error}"));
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
