//! Puts rv's hook into an agent's settings, and takes it out again.

mod boxed;
mod claude;
mod codex;
mod json;
mod keep;
mod look;
mod off;
mod parts;
mod prove;
pub mod servers;
mod toml;
mod yaml;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use rv_core::{Host, Paths, Result};

pub use boxed::install_in_box;
use keep::Kept;
pub use look::{InBox, look, look_in_box};
pub use off::{commands_in_settings, leaves_out_opencode_plugin, turns_codex_hooks_off};
pub use parts::above_projects;
use parts::{Part, State};
pub use prove::{is_proof, prove};

/// The line that goes into the settings of an agent that runs its hooks in a
/// shell.
///
/// `rv hook` ends with 0, or with 2 for an agent that reads a stop from
/// that. Any other end means that rv is missing, was killed or broke, and
/// Claude would then run the command. So the line itself turns every other
/// end into 2, which Claude and the agents that copy it read as "stop".
///
/// Antigravity runs the command on every end but 0, so there the line says
/// "deny" itself.
#[must_use]
pub fn shell_line(host: Host, paths: &Paths) -> String {
    let rv = paths.binary().display().to_string().replace('\'', r"'\''");
    let broken = "rv is missing or broken, so nothing ran. Ask your user to install rv again.";
    if host == Host::Antigravity {
        return format!(
            "said=$('{rv}' hook {host}) && printf '%s\\n' \"$said\" || \
             echo '{{\"decision\":\"deny\",\"reason\":\"{broken}\"}}'"
        );
    }
    format!(
        "'{rv}' hook {host}; case $? in 0) ;; 2) exit 2 ;; *) echo '{broken}' >&2; exit 2 ;; esac"
    )
}

/// The line for what an agent tells beside its calls. It prints nothing and
/// ends well, also when rv is gone: Claude and Codex would keep a message from
/// the agent, or the agent from ending, for anything else.
#[must_use]
pub fn ear_line(host: Host, paths: &Paths) -> String {
    let rv = paths.binary().display().to_string().replace('\'', r"'\''");
    format!("'{rv}' hear {host} >/dev/null 2>&1 || :")
}

/// Whether an agent calls rv.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Wired {
    /// The agent's settings call this rv.
    Yes,
    /// They do, and the agent will not listen until the person says so in
    /// the agent. The text says what to do.
    Waiting(String),
    /// The agent is installed and does not call rv.
    No,
    /// The settings call something else in rv's place, name an rv that is no
    /// longer there, or switch hooks off. The text says which.
    Broken(String),
    /// The agent is not on this machine.
    NoAgent,
}

/// Looks at an agent's settings, for the guard alone. [`hears`] is for the
/// rest.
///
/// # Errors
///
/// When the settings exist and cannot be read or understood.
pub fn check(host: Host, paths: &Paths) -> Result<Wired> {
    let parts = guard(host, paths)?;
    let mut states = Vec::new();
    for part in &parts {
        states.push(part.state(keep::read(&part.file)?.as_deref(), host)?);
    }
    let is = |wanted: State| states.iter().filter(|state| **state == wanted).count();
    // What rv leaves alone when it is there already does not count.
    if is(State::Other) == 0 && !calls_rv(host, &parts)? {
        let path = std::env::var_os("PATH");
        let is_here = parts::is_here(host, paths, path.as_deref());
        return Ok(if is_here { Wired::No } else { Wired::NoAgent });
    }
    if is(State::There) < states.len() {
        let why = if is(State::Other) > 0 {
            "its hook is not the one this rv writes"
        } else {
            "a part of rv's hook is missing"
        };
        return Ok(Wired::Broken(why.to_owned()));
    }
    if !paths.binary().is_file() {
        return Ok(Wired::Broken(format!("{} is not there", paths.binary().display())));
    }
    switched_off(host, paths)
}

/// The parts that the guard needs.
fn guard(host: Host, paths: &Paths) -> Result<Vec<Part>> {
    let mut parts = parts::of(host, paths)?;
    parts.retain(|part| !part.is_ear);
    Ok(parts)
}

/// Whether an agent that rv guards also tells it what the person asked and
/// how that ended. `NoAgent` for one that can't. An agent that was set up by
/// an older rv does not, and its guard is whole.
///
/// # Errors
///
/// When the settings exist and cannot be read or understood.
pub fn hears(host: Host, paths: &Paths) -> Result<Wired> {
    let mut parts = parts::of(host, paths)?;
    parts.retain(|part| part.is_ear);
    if parts.is_empty() {
        return Ok(Wired::NoAgent);
    }
    for part in &parts {
        if part.state(keep::read(&part.file)?.as_deref(), host)? != State::There {
            return Ok(Wired::No);
        }
    }
    if host == Host::Codex { codex::tells(paths) } else { Ok(Wired::Yes) }
}

/// Whether rv's hook in Claude misses nothing but the lists that only a newer
/// Claude knows. Then rv guards every command Claude runs, but not the ones
/// inside its skills.
///
/// # Errors
///
/// When the settings exist and cannot be read or understood.
pub fn misses_only_skills(paths: &Paths) -> Result<bool> {
    let mut misses = false;
    for part in guard(Host::Claude, paths)? {
        match part.state(keep::read(&part.file)?.as_deref(), Host::Claude)? {
            State::There => {}
            State::Missing if part.is_for_newer() => misses |= part.is_for_skills(),
            _ => return Ok(false),
        }
    }
    let listens = || Ok(switched_off(Host::Claude, paths)? == Wired::Yes);
    Ok(misses && paths.binary().is_file() && listens()?)
}

/// The first Claude here that runs the commands in its skills without asking a
/// hook, by the app it is in. A newer one asks, and then `check` misses rv's
/// hook for them.
///
/// # Errors
///
/// When rv's own line cannot be made.
pub fn skills_run_unasked(paths: &Paths) -> Result<Option<Option<&'static str>>> {
    let is_old = parts::of(Host::Claude, paths)?.iter().any(Part::is_unknown);
    let path = std::env::var_os("PATH");
    Ok(is_old.then(|| claude::too_old(paths, path.as_deref()).flatten()))
}

/// Whether Claude calls rv in this project alone: from the project's own
/// settings, in `here` or a folder above it. `NoAgent` when they do not name
/// rv.
///
/// # Errors
///
/// When those settings cannot be read or understood.
pub fn check_project(here: &Path, paths: &Paths) -> Result<Wired> {
    let mut parts = None;
    for folder in here.ancestors().take_while(|folder| *folder != paths.home()) {
        for name in ["settings.json", "settings.local.json"] {
            let file = folder.join(".claude").join(name);
            let text = keep::read(&file)?.unwrap_or_default();
            if text.is_empty() {
                continue;
            }
            let parts = match &mut parts {
                Some(parts) => parts,
                None => parts.insert(guard(Host::Claude, paths)?),
            };
            if !parts.iter().any(|part| part.is_in(&text, Host::Claude)) {
                continue;
            }
            for part in &*parts {
                if part.state(Some(&text), Host::Claude)? != State::There {
                    let why = "its hook in this project is not the one this rv writes";
                    return Ok(Wired::Broken(why.to_owned()));
                }
            }
            return Ok(Wired::Yes);
        }
    }
    Ok(Wired::NoAgent)
}

/// Whether anything of rv's own is in the agent's settings.
fn calls_rv(host: Host, parts: &[Part]) -> Result<bool> {
    for part in parts {
        let text = keep::read(&part.file)?.unwrap_or_default();
        if part.is_in(&text, host) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// The settings can call rv, and tell the agent not to listen.
fn switched_off(host: Host, paths: &Paths) -> Result<Wired> {
    let read = |file: &str| keep::read(&paths.home().join(file));
    let is = |text: &str, names: &[&str], wanted: bool| {
        json::parse(text)
            .is_ok_and(|root| root.at(names).is_some_and(|node| node.value() == wanted))
    };
    match host {
        Host::Claude => {
            let text = read(".claude/settings.json")?.unwrap_or_default();
            if is(&text, &["disableAllHooks"], true) {
                let why = "its settings turn all hooks off (disableAllHooks)";
                return Ok(Wired::Broken(why.to_owned()));
            }
        }
        Host::Openclaw => {
            let text = read(".openclaw/openclaw.json")?.unwrap_or_default();
            if is(&text, &["plugins", "enabled"], false) {
                return Ok(Wired::Broken("its settings turn all plugins off".to_owned()));
            }
        }
        Host::Codex => return codex::listens(paths),
        Host::Opencode => {
            for file in ["opencode.json", "opencode.jsonc"] {
                let text = read(&format!(".config/opencode/{file}"))?.unwrap_or_default();
                if let Some(entry) = leaves_out_opencode_plugin(&text) {
                    let why = format!("its settings leave rv's plugin out ({entry})");
                    return Ok(Wired::Broken(why));
                }
            }
        }
        _ => {}
    }
    Ok(Wired::Yes)
}

/// Adds rv's hook, by its full path, and leaves every other setting and its
/// order alone. The Swift rv's hook, when there is one, stays: during the
/// side-by-side time both may be asked, and either may stop a command.
///
/// Shell hooks go into the agent's settings file. OpenCode, Pi, Hermes and
/// OpenClaw load a small script.
///
/// # Errors
///
/// When the settings cannot be read, understood or written.
pub fn install(host: Host, paths: &Paths) -> Result<()> {
    let mut kept = Kept::load(paths);
    for (file, parts) in by_file(host, paths)? {
        let now = keep::read(&file)?;
        let mut after = now.clone();
        // From the first line of an older rv on they go out and come back in,
        // so that they stand in one order. What stands before keeps its place:
        // Codex's yes to the guard is for a place.
        let mut is_old = false;
        let mut old = Vec::new();
        for part in &parts {
            is_old = is_old || part.state(now.as_deref(), host)? == State::Other;
            old.extend((is_old && !part.stays_as_found()).then_some(part));
        }
        let before = kept.before(&file);
        for part in old.into_iter().rev() {
            after = match after {
                Some(text) => part.take_out(&text, before, host)?,
                None => None,
            };
        }
        for part in &parts {
            after = part.put_in(after.as_deref(), host)?;
        }
        if let Some(after) = after.filter(|after| now.as_ref() != Some(after)) {
            let without = match &now {
                Some(now) => without(now, &file, &parts, &kept, host)?,
                None => None,
            };
            kept.write(&file, now.as_deref(), without.as_deref(), &after)?;
            kept.save(paths)?;
        }
    }
    Ok(())
}

/// What is in a file when rv is taken out: the old bytes while it is as rv
/// left it, and otherwise all but rv's own piece. `None` when nothing is left.
fn without(
    now: &str,
    file: &Path,
    parts: &[Part],
    kept: &Kept,
    host: Host,
) -> Result<Option<String>> {
    if let Some(before) = kept.untouched(file, now) {
        return Ok(before.map(str::to_owned));
    }
    let before = kept.before(file);
    let mut text = Some(now.to_owned());
    for part in parts.iter().rev() {
        text = match text {
            Some(text) => part.take_out(&text, before, host)?,
            None => None,
        };
    }
    Ok(text)
}

/// Takes rv's hook out and leaves everything else as it was.
///
/// # Errors
///
/// When the settings cannot be read, understood or written.
pub fn remove(host: Host, paths: &Paths) -> Result<()> {
    let mut kept = Kept::load(paths);
    let mut files = by_file(host, paths)?;
    // What calls rv goes before what it calls.
    files.reverse();
    for (file, parts) in files {
        let Some(now) = keep::read(&file)? else { continue };
        let left = without(&now, &file, &parts, &kept, host)?;
        if left.as_ref() != Some(&now) {
            kept.put_back(&file, left.as_deref())?;
            kept.save(paths)?;
        }
    }
    Ok(())
}

/// The parts, one file at a time, in the order they are written.
fn by_file(host: Host, paths: &Paths) -> Result<Vec<(PathBuf, Vec<Part>)>> {
    let mut order = Vec::new();
    let mut files: BTreeMap<PathBuf, Vec<Part>> = BTreeMap::new();
    for part in parts::of(host, paths)? {
        if !order.contains(&part.file) {
            order.push(part.file.clone());
        }
        files.entry(part.file.clone()).or_default().push(part);
    }
    Ok(order.into_iter().filter_map(|file| files.remove_entry(&file)).collect())
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::*;

    fn run(line: &str) -> (Option<i32>, String, String) {
        let output = Command::new("/bin/sh").args(["-c", line]).output().unwrap();
        let text = |bytes: &[u8]| String::from_utf8_lossy(bytes).into_owned();
        (output.status.code(), text(&output.stdout), text(&output.stderr))
    }

    /// A folder with a quote in its name, which someone will have.
    fn paths() -> (std::path::PathBuf, Paths) {
        let home = std::env::temp_dir().join(format!("rv ann's {}", std::process::id()));
        std::fs::create_dir_all(home.join(".rv2/bin")).unwrap();
        (home.clone(), Paths::at(home.join(".rv2"), home))
    }

    #[test]
    fn a_missing_or_broken_rv_stops() {
        let (home, paths) = paths();
        let line = shell_line(Host::Claude, &paths);
        let (code, _, said) = run(&line);
        assert_eq!(code, Some(2));
        assert!(said.contains("install rv again"), "{said}");
        // Antigravity listens to words and not to exit codes.
        let says_no = shell_line(Host::Antigravity, &paths);
        let (code, said, _) = run(&says_no);
        assert_eq!(code, Some(0));
        let said: serde_json::Value = serde_json::from_str(&said).unwrap();
        assert_eq!(said["decision"], "deny");

        for (link, code, denies) in [("/usr/bin/false", 2, true), ("/usr/bin/true", 0, false)] {
            std::os::unix::fs::symlink(link, paths.binary()).unwrap();
            assert_eq!(run(&line).0, Some(code), "{link}");
            assert_eq!(run(&says_no).1.contains("deny"), denies, "{link}");
            std::fs::remove_file(paths.binary()).unwrap();
        }
        // Killed while it answers: what it said so far does not count.
        let half = "#!/bin/sh\necho '{\"decision\":'\nkill -9 $$\n";
        std::fs::write(paths.binary(), half).unwrap();
        let mode = std::os::unix::fs::PermissionsExt::from_mode(0o755);
        std::fs::set_permissions(paths.binary(), mode).unwrap();
        assert_eq!(run(&line).0, Some(2));
        assert!(run(&says_no).1.starts_with("{\"decision\":\"deny\""));
        std::fs::remove_dir_all(home).unwrap();
    }
}
