//! Puts rv's hook into an agent's settings, and takes it out again.

use rv_core::{Host, Paths, Result};

/// The line that goes into the settings of an agent that runs its hooks in a
/// shell.
///
/// `rv hook` ends with 0, or with 2 for an agent that reads a stop from
/// that. Any other end means that rv is missing, was killed or broke, and
/// Claude would then run the command. So the line itself turns every other
/// end into 2, which Claude and the agents that copy it read as "stop".
#[must_use]
pub fn shell_line(host: Host, paths: &Paths) -> String {
    let rv = paths.binary().display().to_string().replace('\'', r"'\''");
    format!(
        "'{rv}' hook {host}; case $? in 0) ;; 2) exit 2 ;; *) \
         echo 'rv is missing or broken, so nothing ran. Install rv again, or take \
         its hook out of the settings of this agent.' >&2; exit 2 ;; esac"
    )
}

/// Whether an agent calls rv.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Wired {
    /// The agent's settings call this rv.
    Yes,
    /// The agent is installed and does not call rv.
    No,
    /// The settings call something else in rv's place, or name an rv that is
    /// no longer there. The text says which.
    Broken(String),
    /// The agent is not on this machine.
    NoAgent,
}

/// Looks at an agent's settings.
///
/// # Errors
///
/// When the settings exist and cannot be read.
pub fn check(_host: Host, _paths: &Paths) -> Result<Wired> {
    todo!("lane B")
}

/// Adds rv's hook, by its full path, and leaves every other setting and its
/// order alone. The Swift rv's hook, when there is one, stays: during the
/// side-by-side time both may be asked, and either may stop a command.
///
/// Shell hooks go into the agent's settings file. OpenCode, Pi and OpenClaw
/// need a small JavaScript file; the templates in `Sources/RVHooks` are used
/// as they are, with the path filled in.
///
/// # Errors
///
/// When the settings cannot be read, understood or written.
pub fn install(_host: Host, _paths: &Paths) -> Result<()> {
    todo!("lane B")
}

/// Takes rv's hook out and leaves everything else as it was.
///
/// # Errors
///
/// When the settings cannot be read, understood or written.
pub fn remove(_host: Host, _paths: &Paths) -> Result<()> {
    todo!("lane B")
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::*;

    fn run(line: &str) -> (Option<i32>, String) {
        let output = Command::new("/bin/sh").args(["-c", line]).output().unwrap();
        (output.status.code(), String::from_utf8_lossy(&output.stderr).into_owned())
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
        let (code, said) = run(&line);
        assert_eq!(code, Some(2));
        assert!(said.contains("Install rv again"), "{said}");

        for (link, code) in [("/bin/false", 2), ("/bin/true", 0)] {
            std::os::unix::fs::symlink(link, paths.binary()).unwrap();
            assert_eq!(run(&line).0, Some(code), "{link}");
            std::fs::remove_file(paths.binary()).unwrap();
        }
        std::fs::remove_dir_all(home).unwrap();
    }
}
