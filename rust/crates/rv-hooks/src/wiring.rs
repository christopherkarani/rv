//! Puts rv's hook into an agent's settings, and takes it out again.

mod json;
mod keep;
mod parts;
mod prove;
mod yaml;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use rv_core::{Host, Paths, Result};

use keep::Kept;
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

/// Looks at an agent's settings.
///
/// # Errors
///
/// When the settings exist and cannot be read or understood.
pub fn check(host: Host, paths: &Paths) -> Result<Wired> {
    let mut states = Vec::new();
    for part in parts::of(host, paths)? {
        states.push(part.state(keep::read(&part.file)?.as_deref(), host)?);
    }
    let is = |wanted: State| states.iter().filter(|state| **state == wanted).count();
    // What rv leaves alone when it is there already does not count.
    if is(State::Other) == 0 && !calls_rv(host, paths)? {
        let path = std::env::var_os("PATH");
        let is_here = parts::is_here(host, paths, path.as_deref());
        return Ok(if is_here { Wired::No } else { Wired::NoAgent });
    }
    if is(State::There) < states.len() {
        return Ok(Wired::Broken("its hook is not the one this rv writes".to_owned()));
    }
    if !paths.binary().is_file() {
        return Ok(Wired::Broken(format!("{} is not there", paths.binary().display())));
    }
    switched_off(host, paths)
}

/// Whether anything of rv's own is in the agent's settings.
fn calls_rv(host: Host, paths: &Paths) -> Result<bool> {
    for part in parts::of(host, paths)? {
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
        Host::Codex => {
            let text = read(".codex/config.toml")?.unwrap_or_default();
            let mut section = "";
            for line in text.lines().map(str::trim) {
                if line.starts_with('[') {
                    section = line;
                }
                let off = line.replace(' ', "");
                let is_hooks = section == "[features]" && off.starts_with("hooks=false")
                    || off.starts_with("features.hooks=false");
                if is_hooks {
                    return Ok(Wired::Broken("its settings turn all hooks off".to_owned()));
                }
            }
            if !codex_trusts(&text, paths)? {
                return Ok(Wired::Waiting("open Codex and say yes to rv's hook".to_owned()));
            }
        }
        _ => {}
    }
    Ok(Wired::Yes)
}

/// Codex runs a hook only after the person has said yes to it, and writes
/// that down with the hook's place in the file.
fn codex_trusts(settings: &str, paths: &Paths) -> Result<bool> {
    let file = paths.home().join(".codex/hooks.json");
    let text = keep::read(&file)?.unwrap_or_default();
    let line = shell_line(Host::Codex, paths);
    let place = json::parse(&text).ok().and_then(|root| {
        let groups = root.at(&["hooks", "PreToolUse"])?.value();
        groups.as_array()?.iter().enumerate().find_map(|(group, value)| {
            let hooks = value.get("hooks")?.as_array()?;
            let at = hooks.iter().position(|hook| hook["command"] == line.as_str())?;
            Some(format!("hooks.json:pre_tool_use:{group}:{at}"))
        })
    });
    let Some(place) = place else { return Ok(false) };
    let after = settings.split_once(&place).map_or("", |(_, after)| after);
    let entry = after.split("\n[").next().unwrap_or("");
    Ok(entry.contains("trusted_hash") && !entry.replace(' ', "").contains("enabled=false"))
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

        for (link, code, denies) in [("/bin/false", 2, true), ("/bin/true", 0, false)] {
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
