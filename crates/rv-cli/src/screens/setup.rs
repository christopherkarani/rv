//! `rv setup` and `rv uninstall`.

mod boxes;
mod found;
mod more;
mod seen;

use std::path::PathBuf;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::Readiness;
use rv_browser::Logins;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Error, Host, Paths, Result};
use rv_hooks::wiring::{self, Wired};
use rv_log::Log;
use rv_undo::Keeper;

use found::Found;

use super::{doctor, log, test};
use crate::analytics;
use crate::look::{self, Answer, Mark, Question, Stage, Tone, agent, line};
use crate::person;

/// Finds the agents on this computer and puts rv's hook into each, and
/// proves it: every hook is asked about a harmful command. Then the servers
/// of the apps, the keys that agents can read, and the box, each in a
/// section of its own. A second setup asks only about what is new.
///
/// After install.sh it goes on below what that printed, makes the shell find
/// rv, and shows once what a stop looks like.
pub(super) fn show(installed: bool, yes: bool, paths: &Paths) -> Result<ExitCode> {
    let began = Instant::now();
    if !installed {
        look::header("setup", "");
    }
    look::section("Agents");
    let stage = Stage::new();
    stage.in_sections();
    let step = stage.step("Found", "Looking for agents");
    let is_here = |host: &Host| !matches!(wiring::check(*host, paths), Ok(Wired::NoAgent));
    let hosts: Vec<Host> = Host::ALL.into_iter().filter(is_here).collect();
    if hosts.is_empty() {
        drop(step);
        if installed {
            command_row(&stage, paths);
        }
        drop(stage);
        look::result(Mark::Off, "There is no agent on this computer", "");
        look::detail("Install one, such as Claude Code.");
        look::next("Then", "rv setup");
        return Ok(ExitCode::SUCCESS);
    }
    let names: Vec<String> = hosts.iter().map(|host| agent(*host).to_owned()).collect();
    step.done(&look::agents(&names, 18));

    let step = stage.step("Guarded", "Adding rv to each one");
    let mut guarded = Vec::new();
    let mut waiting = Vec::new();
    let mut said = Vec::new();
    let mut failed = false;
    for host in &hosts {
        let name = agent(*host);
        match set_up(*host, paths) {
            Ok(None) => guarded.push((*host, name.to_owned())),
            Ok(Some(what)) => {
                said.push((Mark::Partly, name, look::lower(&what)));
                waiting.push(*host);
            }
            Err(why) => {
                said.push((Mark::Stopped, name, look::plain(&why)));
                failed = true;
            }
        }
    }
    let asks: Vec<String> = guarded.iter().map(|(_, name)| name.clone()).collect();
    match asks.len() {
        0 => drop(step),
        many if many > 1 && many == hosts.len() => {
            step.done(&format!("{} ask rv first", all(many)));
        }
        _ => step.done(&format!(
            "{} {}",
            look::and(&asks),
            if asks.len() == 1 { "asks rv first" } else { "ask rv first" }
        )),
    }
    for (mark, name, what) in said {
        stage.tell(mark, name, &what, None);
    }
    for host in waiting {
        if let Err(why) = wiring::prove(host, paths) {
            stage.tell(Mark::Stopped, agent(host), &look::plain(&why), None);
            failed = true;
        }
    }
    let mut proved = Vec::new();
    if !guarded.is_empty() {
        let step = stage.step("Test stop", "Trying a pretend harmful command");
        let mut slowest = Duration::ZERO;
        let mut broken = None;
        for (host, name) in guarded {
            match wiring::prove(host, paths) {
                Ok(took) => {
                    slowest = slowest.max(took);
                    proved.push(name);
                }
                Err(why) => broken = broken.or(Some(format!("{name}: {why}"))),
            }
        }
        match broken {
            None => {
                step.shown();
                stage.tell(Mark::Done, "Test stop", "stopped before it ran", Some(slowest));
            }
            Some(why) => {
                step.became(Mark::Stopped, &look::plain(&why));
                failed = true;
            }
        }
    }
    let step = stage.step("Servers", "Giving every agent your servers");
    match super::mcp::put_back(paths) {
        None => drop(step),
        // The servers' section says how many every agent has.
        Some((true, _)) => step.shown(),
        Some((false, why)) => {
            step.became(Mark::Stopped, &look::plain(&why));
            failed = true;
        }
    }
    let is_later = installed && command_row(&stage, paths);
    drop(stage);
    if installed && !proved.is_empty() && !failed {
        look::blank();
        what_a_stop_is(paths);
    }
    if failed {
        look::next("See what is wrong", "rv doctor");
        return Ok(ExitCode::FAILURE);
    }
    let asked = if yes { Answer::Suggested } else { Answer::Asked };
    let brought = if person::can_ask() || (yes && person::is_alone()) {
        more::bring(paths, asked)?
    } else {
        Some(more::only_show(paths))
    };
    let Some(brought) = brought else {
        look::blank();
        look::detail("Stopped there. What is above is done.");
        return Ok(ExitCode::SUCCESS);
    };
    the_end(paths, &proved, &brought, is_later, began.elapsed());
    Ok(ExitCode::SUCCESS)
}

/// `all four`
fn all(many: usize) -> String {
    const WORDS: [&str; 9] =
        ["two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"];
    match many {
        2 => "both".to_owned(),
        _ => format!(
            "all {}",
            many.checked_sub(2)
                .and_then(|at| WORDS.get(at))
                .map_or_else(|| many.to_string(), |word| (*word).to_owned())
        ),
    }
}

/// `✓ Ready  rv guards 4 agents · 5 servers · 3 keys  [41s]`, what is left
/// to the person, and the next step.
fn the_end(
    paths: &Paths,
    proved: &[String],
    brought: &more::Brought,
    is_later: bool,
    took: Duration,
) {
    let mut parts = vec![look::count(proved.len(), "agent", "agents")];
    if brought.servers > 0 {
        parts.push(look::count(brought.servers, "server", "servers"));
    }
    if brought.keys > 0 {
        parts.push(look::count(brought.keys, "key", "keys"));
    }
    look::blank();
    let stage = Stage::new();
    stage.in_sections();
    stage.tell(Mark::Done, "Ready", &format!("rv guards {}", parts.join(" · ")), Some(took));
    drop(stage);
    for (text, below) in &brought.left {
        look::blank();
        look::left(text, below);
    }
    look::blank();
    look::info("Restart the agents that are open now.");
    if let Some((what, then)) = doctor::too_old(Host::Claude, paths) {
        look::info(&format!("{what}. {then}."));
    }
    // rv's new hooks for the log. The guard has its yes already.
    let is_guarded = matches!(wiring::check(Host::Codex, paths), Ok(Wired::Yes));
    if is_guarded && matches!(wiring::hears(Host::Codex, paths), Ok(Wired::Waiting(_))) {
        look::info("Codex has new hooks of rv. Open it, type /hooks and say yes to them.");
    }
    if analytics::is_news(paths) && analytics::begin(true, paths).is_ok() {
        let out = look::typed("rv analytics off");
        look::detail(&format!("Anonymized analytics on · opt out: {out}"));
    }
    let (say, command) = match rv_box::readiness(paths) {
        Readiness::Ready { .. } => ("Start Claude in a box", "rv claude"),
        Readiness::No(_) => ("See what agents do", "rv log"),
    };
    look::next(if is_later { "Open a new terminal, and then" } else { say }, command);
}

/// `rv setup --get-box`: the box's download, which setup leaves running.
pub(super) fn get_box(paths: &Paths) -> Result<ExitCode> {
    boxes::get(paths);
    Ok(ExitCode::SUCCESS)
}

/// Whether the command `rv` is there only from the next terminal on.
fn command_row(stage: &Stage, paths: &Paths) -> bool {
    let step = stage.step("Command", "Making your shell find rv");
    match found::make_found(paths) {
        Ok(Found::Already) => {
            drop(step);
            false
        }
        Ok(Found::Next(file)) => {
            let file = look::place(&file, paths.home());
            step.done(&format!("{COMMAND_NAME} works in every new terminal · a line in {file}"));
            true
        }
        Ok(Found::Unknown) => {
            step.became(Mark::Partly, "add ~/.local/bin to your PATH, so that your shell finds rv");
            false
        }
        Err(why) => {
            step.became(Mark::Partly, &look::plainly(&why, paths.home()));
            false
        }
    }
}

/// A stop as an agent would get it, so that the first one is no surprise.
fn what_a_stop_is(paths: &Paths) {
    const COMMAND: &str = "rm -rf ~";
    if let Some(why) = test::why_stopped(COMMAND, paths) {
        look::point("This is how it looks when an agent tries:");
        look::blank();
        look::bar(Tone::Red, COMMAND, "only asked, not run", &why);
        look::blank();
    }
}

/// Wires one agent. What is left for the person to do, if anything.
fn set_up(host: Host, paths: &Paths) -> Result<Option<String>, String> {
    let plain = |error: Error| look::plainly(&error, paths.home());
    wiring::install(host, paths).map_err(plain)?;
    match wiring::check(host, paths).map_err(plain)? {
        Wired::Broken(why) => Err(why),
        Wired::Waiting(what) => Ok(Some(doctor::waits(host, &what))),
        _ => Ok(None),
    }
}

/// Takes the hooks out, then rv's folder. The one question lists what goes
/// and what stays.
///
/// The hooks go first. A hook that calls an rv that is gone stops every
/// command of its agent, so when one cannot be taken out, rv stays.
pub(super) fn uninstall(paths: &Paths) -> Result<ExitCode> {
    if rv_box::run::has_work(paths)? {
        return Err(Error::NotHere(
            "A box still runs, or its work has not come home yet.\nEnd it, or start the agent \
             once more, and then uninstall."
                .to_owned(),
        ));
    }
    let deed = "take rv off this computer";
    person::check(deed)?;
    look::header("uninstall", &so_far(paths));
    let hooked = Host::ALL
        .into_iter()
        .filter(|host| !matches!(wiring::check(*host, paths), Ok(Wired::NoAgent | Wired::No)));
    let hooked: Vec<String> = hooked.map(|host| agent(host).to_owned()).collect();
    let copies = Keeper::at(paths.undo()).list().unwrap_or_default();
    if !hooked.is_empty() {
        look::fact("Goes", &format!("rv's hook in {}", look::agents(&hooked, 25)));
    }
    let apps: Vec<String> =
        super::mcp::with_rv(paths).iter().map(|app| app.name().to_owned()).collect();
    if !apps.is_empty() {
        let label = if hooked.is_empty() { "Goes" } else { "" };
        look::fact(label, &format!("rv's servers in {}. Their own come back", look::and(&apps)));
    }
    let root = look::place(paths.root(), paths.home());
    let kept = if copies.is_empty() {
        root
    } else {
        let bytes: u64 = copies.iter().map(|copy| copy.bytes).sum();
        let size =
            look::grey(&format!("{} MB", look::megabytes(bytes.next_multiple_of(1_000_000))));
        let copies = look::count(copies.len(), "copy", "copies");
        format!("{root}, with {copies} for undo  {size}")
    };
    look::fact(if hooked.is_empty() && apps.is_empty() { "Goes" } else { "" }, &kept);
    let sites = Logins::count(paths);
    if sites > 0 {
        look::fact("", &look::count(sites, "website sign-in", "website sign-ins"));
    }
    look::fact("Stays", &stays(paths));
    look::blank();
    let this = if cfg!(target_os = "macos") {
        "Take rv off this Mac?"
    } else {
        "Take rv off this computer?"
    };
    if !person::agrees(deed, &Question::no(this))? {
        look::detail("Nothing changed. rv is still guarding.");
        return Ok(ExitCode::SUCCESS);
    }
    take_off(paths, &rv_mcp::Vault::new(paths))
}

/// `31 stops and 4 things brought back since 24 December`
fn so_far(paths: &Paths) -> String {
    let (mut stops, mut first) = (0, None);
    for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
        stops += usize::from(log::was_stopped(&entry));
        first = Some(entry.at);
    }
    let copies = Keeper::at(paths.undo()).list().unwrap_or_default();
    let back = copies.iter().filter(|c| c.put_back.is_some() && c.undoes.is_none()).count();
    let mut parts = Vec::new();
    if stops > 0 {
        parts.push(look::count(stops, "stop", "stops"));
    }
    if back > 0 {
        parts.push(look::count(back, "thing brought back", "things brought back"));
    }
    let Some(first) = first.filter(|_| !parts.is_empty()) else { return String::new() };
    let since = match look::day(first, Timestamp::now()).as_str() {
        "Today" => "today".to_owned(),
        "Yesterday" => "since yesterday".to_owned(),
        _ => format!("since {}", look::date(first)),
    };
    format!("{} {since}", look::and(&parts))
}

fn stays(paths: &Paths) -> String {
    let mut parts = vec!["your projects".to_owned()];
    let keys = rv_keys::index::load(&paths.keys()).map_or(0, |keys| keys.len());
    if keys > 0 {
        parts.push(look::count(keys, "key", "keys"));
    }
    let held = rv_box::run::held(paths);
    if held.exists() {
        parts.push(format!("held files in {}", look::place(&held, paths.home())));
    }
    parts.join(" · ")
}

/// What `rv uninstall` does once the person has answered.
fn take_off(paths: &Paths, vault: &rv_mcp::Vault) -> Result<ExitCode> {
    let stage = Stage::new();
    // An app that starts an rv that is gone only misses its servers, but they
    // are in rv's folder, and so is what it takes to give them back.
    let step = stage.step("Servers", "Giving your apps their own servers back");
    let gave_back = super::mcp::give_back(paths, vault)?;
    let names: Vec<String> = gave_back.already.iter().map(|app| app.name().to_owned()).collect();
    match &*names {
        [] => drop(step),
        [one] => step.done(&format!("{one} starts its own again")),
        all => step.done(&format!("{} start their own again", look::agents(all, 36))),
    }
    let mut stuck: Vec<String> = Vec::new();
    for (app, why) in gave_back.failed {
        stuck.push(line(Mark::Stopped, app.name(), &look::plain(&why), ""));
    }
    let step = stage.step("Hooks", "Taking the hooks out");
    let mut out = Vec::new();
    for host in Host::ALL {
        let was = wiring::check(host, paths);
        match (was, wiring::remove(host, paths)) {
            (_, Err(error)) => {
                let why = look::plain(&look::plainly(&error, paths.home()));
                stuck.push(line(Mark::Stopped, agent(host), &why, ""));
            }
            (Ok(Wired::NoAgent | Wired::No), Ok(())) => {}
            (_, Ok(())) => out.push(agent(host).to_owned()),
        }
    }
    if stuck.is_empty() {
        step.done(&match &*out {
            [] => "none were left".to_owned(),
            [one] => format!("{one} no longer asks rv"),
            all => format!("{} no longer ask rv", look::agents(all, 29)),
        });
    } else {
        drop(step);
        stage.print(&stuck);
        drop(stage);
        look::blank();
        look::result(Mark::Stopped, "rv stays for now", "");
        look::detail("A hook that calls a missing rv stops every command of its agent.");
        look::next("Repair those settings, then", "rv uninstall");
        return Ok(ExitCode::FAILURE);
    }
    analytics::farewell(paths);
    let root = look::place(paths.root(), paths.home());
    let step = stage.step("Files", &format!("Deleting {root}"));
    let held = rv_box::run::held(paths);
    // The values are in the keychain, and only rv knows under which names.
    let has_keys = paths.keys().join("index.json").exists();
    let kept = [(has_keys, paths.keys()), (held.exists(), held)];
    let kept: Vec<PathBuf> =
        kept.into_iter().filter_map(|(keep, folder)| keep.then_some(folder)).collect();
    // Before their folder goes: without it rv does not know of their key.
    Logins::forget_all(paths)?;
    take_away(paths, &kept)?;
    step.done(&if kept.is_empty() {
        format!("{root} is gone")
    } else {
        let kept: Vec<String> = kept.iter().map(|at| look::place(at, paths.home())).collect();
        format!("gone, but for {}", look::and(&kept))
    });
    drop(stage);
    look::blank();
    let this = if cfg!(target_os = "macos") { "this Mac" } else { "this computer" };
    look::result(Mark::Done, &format!("rv is off {this}"), "");
    look::detail(
        "Restart the agents that are open now. Until then rv's old hook can stop all their commands.",
    );
    Ok(ExitCode::SUCCESS)
}

/// Deletes rv's folder but for what is kept, and the command's name on the
/// path when it leads here.
fn take_away(paths: &Paths, kept: &[PathBuf]) -> Result<()> {
    let link = paths.home().join(".local/bin").join(COMMAND_NAME);
    if std::fs::read_link(&link).is_ok_and(|to| to.starts_with(paths.root())) {
        std::fs::remove_file(&link).map_err(Error::file("Deleting", &link))?;
    }
    found::forget(paths.home())?;
    let root = paths.root();
    let entries = std::fs::read_dir(root).map_err(Error::file("Reading", root))?;
    for entry in entries {
        let at = entry.map_err(Error::file("Reading", root))?.path();
        if kept.contains(&at) {
            continue;
        }
        let is_folder = std::fs::symlink_metadata(&at).is_ok_and(|what| what.is_dir());
        let gone = if is_folder { std::fs::remove_dir_all(&at) } else { std::fs::remove_file(&at) };
        gone.map_err(Error::file("Deleting", &at))?;
    }
    if kept.is_empty() {
        std::fs::remove_dir(root).map_err(Error::file("Deleting", root))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use std::fs;

    use super::*;

    /// A home folder with an rv that answers, and agents that ask it.
    fn wired() -> (tempfile::TempDir, Paths) {
        let home = tempfile::tempdir().unwrap();
        let at = |file: &str| home.path().join(file);
        fs::create_dir_all(at(".rv2/bin")).unwrap();
        fs::write(at(".rv2/bin/rv"), "").unwrap();
        fs::create_dir_all(at(".local/bin")).unwrap();
        std::os::unix::fs::symlink(at(".rv2/bin/rv"), at(".local/bin/rv2")).unwrap();
        fs::create_dir_all(at(".claude")).unwrap();
        fs::write(at(".claude/settings.json"), "{\"model\": \"x\"}").unwrap();
        fs::create_dir_all(at(".pi")).unwrap();
        fs::create_dir_all(at(".rv2/undo/one")).unwrap();
        let paths = Paths::at(at(".rv2"), home.path());
        wiring::install(Host::Claude, &paths).unwrap();
        wiring::install(Host::Pi, &paths).unwrap();
        (home, paths)
    }

    #[test]
    fn rv_goes_and_the_agents_stay() {
        let (home, paths) = wired();
        take_off(&paths, &rv_mcp::Vault::quiet(&paths)).unwrap();
        assert!(!paths.root().exists());
        assert!(!home.path().join(".local/bin/rv2").is_symlink());
        assert!(!home.path().join(".pi/agent").exists());
        let settings = fs::read_to_string(home.path().join(".claude/settings.json")).unwrap();
        assert_eq!(settings, "{\"model\": \"x\"}");
    }

    /// Without rv, a hook that is left behind stops every command.
    #[test]
    fn rv_stays_when_a_hook_stays() {
        let (home, paths) = wired();
        let settings = home.path().join(".claude/settings.json");
        let broken = fs::read_to_string(&settings).unwrap() + "}";
        fs::write(&settings, &broken).unwrap();
        take_off(&paths, &rv_mcp::Vault::quiet(&paths)).unwrap();
        assert!(paths.binary().exists());
        assert_eq!(fs::read_to_string(&settings).unwrap(), broken);
    }
}
