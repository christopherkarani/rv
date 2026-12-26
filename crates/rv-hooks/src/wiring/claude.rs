//! Which Claude Codes are on this computer.
//!
//! Claude 2.1.332 asks its hooks about the commands in a skill's text, under a
//! new name. Older ones do not take that name well: 2.1.331 complains at every
//! start, and 2.1.20 throws all of its settings away, rv's hook with them. All
//! of them read the same file. So the name goes in only when each Claude that
//! rv finds knows it, and goes out again only when rv finds an older one.

use std::ffi::OsStr;
use std::fs;
use std::io::{ErrorKind, Read as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use rv_core::Paths;
use serde_json::Value;

type Version = (u64, u64, u64);

/// The first that asks about the commands in skills.
const ASKS: Version = (2, 1, 332);

const PACKAGE: &str = "@anthropic-ai/claude-code";

/// How long a program may take to say its version.
const PATIENCE: Duration = Duration::from_secs(5);

/// Editors that may hold a Claude: their folder, their name, and their app on
/// a Mac.
const EDITORS: [(&str, &str, Option<&str>); 5] = [
    (".vscode", "VS Code", Some("Visual Studio Code.app")),
    (".vscode-insiders", "VS Code Insiders", Some("Visual Studio Code - Insiders.app")),
    (".vscode-server", "VS Code's server", None),
    (".cursor", "Cursor", Some("Cursor.app")),
    (".windsurf", "Windsurf", Some("Windsurf.app")),
];

/// A Claude on this computer.
struct Found {
    /// The app it is in.
    within: Option<&'static str>,
    /// `None` when it does not say.
    version: Option<Version>,
}

/// Whether every Claude here asks its hooks about the commands in skills.
/// `None` when rv finds none, as in a shell that does not know where it is, or
/// one that does not say what it is.
pub(super) fn asks_about_skills(paths: &Paths, path: Option<&OsStr>) -> Option<bool> {
    asks(&all(paths, path, apps(paths.home()).as_deref()))
}

/// The first Claude here that does not ask, by the app it is in.
pub(super) fn too_old(paths: &Paths, path: Option<&OsStr>) -> Option<Option<&'static str>> {
    let found = all(paths, path, apps(paths.home()).as_deref());
    found.iter().find(|one| one.is_too_old()).map(|one| one.within)
}

fn asks(found: &[Found]) -> Option<bool> {
    if found.iter().any(Found::is_too_old) {
        return Some(false);
    }
    (!found.is_empty() && found.iter().all(|one| one.version.is_some())).then_some(true)
}

impl Found {
    fn is_too_old(&self) -> bool {
        self.version.is_some_and(|version| version < ASKS)
    }
}

/// Where a Mac keeps its apps.
fn apps(home: &Path) -> Option<Vec<PathBuf>> {
    cfg!(target_os = "macos").then(|| vec!["/Applications".into(), home.join("Applications")])
}

/// Every Claude here. An editor that is gone leaves its folder behind, and the
/// Claude in there never runs again.
fn all(paths: &Paths, path: Option<&OsStr>, apps: Option<&[PathBuf]>) -> Vec<Found> {
    let home = paths.home();
    let mut folders: Vec<PathBuf> =
        path.map(|path| std::env::split_paths(path).collect()).unwrap_or_default();
    // An app starts Claude with a PATH of its own.
    folders.extend([home.join(".local/bin"), home.join(".claude/local")]);
    // Never the one that lies in the folder where rv is typed.
    let programs = folders.iter().filter(|f| f.is_absolute()).map(|f| f.join("claude"));
    let mut found: Vec<Found> = programs
        .filter(|program| program.is_file())
        .map(|program| of_program(&program).or_else(|| said(&program)))
        .map(|version| Found { within: None, version })
        .collect();
    let mut add = |within, folder: PathBuf, before| {
        let version = newest(&folder, before);
        found.extend(version.map(|version| Found { within: Some(within), version: Some(version) }));
    };
    for (folder, name, app) in EDITORS {
        let is_gone = apps
            .zip(app)
            .is_some_and(|(apps, app)| !apps.iter().any(|folder| folder.join(app).exists()));
        if !is_gone {
            add(name, home.join(folder).join("extensions"), "anthropic.claude-code-");
        }
    }
    add("the Claude app", home.join("Library/Application Support/Claude/claude-code"), "");
    found
}

/// What a program is, from where it is: its maker's installer and Homebrew
/// name the folder or the file after the version, and npm keeps a
/// `package.json`.
fn of_program(program: &Path) -> Option<Version> {
    let real = fs::canonicalize(program).ok()?;
    let by_npm = real.ancestors().skip(1).take(4).find_map(|folder| {
        let package = fs::read(folder.join("package.json")).ok()?;
        let package: Value = serde_json::from_slice(&package).ok()?;
        let is_claude = package.get("name")?.as_str()?.starts_with(PACKAGE);
        version(package.get("version")?.as_str()?).filter(|_| is_claude)
    });
    by_npm.or_else(|| {
        let mut above = "";
        real.iter().filter_map(OsStr::to_str).find_map(|name| {
            let is_named = ["versions", "claude-code"].contains(&above);
            above = name;
            version(name).filter(|_| is_named)
        })
    })
}

/// What a program says itself, for the small scripts that version managers put
/// in its place.
fn said(program: &Path) -> Option<Version> {
    let mut asked = Command::new(program);
    asked.arg("--version").current_dir("/");
    asked.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    let start = Instant::now();
    let mut child = loop {
        match asked.spawn() {
            Ok(child) => break child,
            // Somebody is still writing it: an update, or a process that took
            // the open file along for a moment.
            Err(error)
                if error.kind() == ErrorKind::ExecutableFileBusy && start.elapsed() < PATIENCE =>
            {
                std::thread::sleep(Duration::from_millis(5));
            }
            Err(_) => return None,
        }
    };
    let ended = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.success(),
            Ok(None) if start.elapsed() < PATIENCE => std::thread::sleep(Duration::from_millis(5)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    // One read: what it started may hold the other end open.
    let mut text = [0; 64];
    let length = child.stdout.take()?.read(&mut text).ok()?;
    let text = std::str::from_utf8(text.get(..length)?).ok()?;
    version(text.trim()).filter(|_| ended)
}

/// The newest version in a folder that keeps old ones for a while.
fn newest(folder: &Path, before: &str) -> Option<Version> {
    let names =
        fs::read_dir(folder).ok()?.filter_map(|entry| entry.ok()?.file_name().into_string().ok());
    names.filter_map(|name| version(name.strip_prefix(before)?)).max()
}

/// `2.1.358`, also with something after it: `2.1.358-darwin-arm64`.
fn version(text: &str) -> Option<Version> {
    let mut parts = text.split(['-', '+', ' ']).next()?.split('.').map(|part| part.parse().ok());
    let version = (parts.next()??, parts.next()??, parts.next()??);
    parts.next().is_none().then_some(version)
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::{PermissionsExt as _, symlink};

    use super::*;

    struct Computer(tempfile::TempDir);

    impl Computer {
        fn put(&self, file: &str, text: &str) {
            let file = self.0.path().join(file);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, text).unwrap();
        }

        fn script(&self, file: &str, line: &str) {
            self.put(file, &format!("#!/bin/sh\n{line}\n"));
            let run = fs::Permissions::from_mode(0o755);
            fs::set_permissions(self.0.path().join(file), run).unwrap();
        }

        fn link(&self, to: &str, from: &str) {
            let from = self.0.path().join(from);
            fs::create_dir_all(from.parent().unwrap()).unwrap();
            symlink(self.0.path().join(to), from).unwrap();
        }

        fn asks(&self) -> Option<bool> {
            asks(&self.all(None))
        }

        fn all(&self, apps: Option<&[PathBuf]>) -> Vec<Found> {
            let home = self.0.path();
            let path = std::env::join_paths([home.join("bin"), home.join("brew/bin")]).unwrap();
            all(&Paths::at(home.join(".rv2"), home), Some(&path), apps)
        }
    }

    fn computer() -> Computer {
        Computer(tempfile::tempdir().unwrap())
    }

    #[test]
    fn each_way_to_install_it_says_its_version() {
        for (new, old, link) in [
            (
                ".local/share/claude/versions/2.1.358",
                ".local/share/claude/versions/2.1.331",
                ".local/bin/claude",
            ),
            (
                "brew/Caskroom/claude-code/2.1.332/claude",
                "brew/Caskroom/claude-code/2.0.60/claude",
                "brew/bin/claude",
            ),
        ] {
            for (program, wanted) in [(new, true), (old, false)] {
                let computer = computer();
                computer.put(program, "");
                computer.link(program, link);
                assert_eq!(computer.asks(), Some(wanted), "{program}");
            }
        }
        for (version, wanted) in [("2.1.358", true), ("2.1.331", false), ("2.0.0", false)] {
            let computer = computer();
            let package = "node/22.1.0/lib/node_modules/@anthropic-ai/claude-code";
            computer.put(&format!("{package}/bin/claude.exe"), "");
            let about = format!(r#"{{"name": "{PACKAGE}", "version": "{version}"}}"#);
            computer.put(&format!("{package}/package.json"), &about);
            computer.link(&format!("{package}/bin/claude.exe"), "bin/claude");
            assert_eq!(computer.asks(), Some(wanted), "{version}");
        }
    }

    #[test]
    fn one_old_claude_is_enough_to_say_no() {
        let computer = computer();
        assert_eq!(computer.asks(), None, "none at all");
        computer.put("Library/Application Support/Claude/claude-code/2.1.350/claude", "");
        computer.put("Library/Application Support/Claude/claude-code/2.1.200/claude", "");
        assert_eq!(computer.asks(), Some(true));
        computer.put(".vscode/extensions/anthropic.claude-code-2.1.340-darwin-arm64/a", "");
        computer.put(".vscode/extensions/other.thing-1.0.0/a", "");
        assert_eq!(computer.asks(), Some(true));
        computer.put(".cursor/extensions/anthropic.claude-code-2.1.300-darwin-arm64/a", "");
        assert_eq!(computer.asks(), Some(false));
        computer.put(".cursor/extensions/anthropic.claude-code-2.1.345-darwin-arm64/a", "");
        assert_eq!(computer.asks(), Some(true));
        computer.script("bin/claude", "exit 1");
        assert_eq!(computer.asks(), None, "it does not say what it is");
    }

    #[test]
    fn what_an_editor_left_behind_does_not_count() {
        let computer = computer();
        computer.script("bin/claude", "echo '2.1.358 (Claude Code)'");
        computer.put(".windsurf/extensions/anthropic.claude-code-1.0.24-universal/a", "");
        let apps = [computer.0.path().join("Applications")];
        assert_eq!(asks(&computer.all(None)), Some(false));
        assert_eq!(asks(&computer.all(Some(&apps))), Some(true));
        computer.put("Applications/Windsurf.app/a", "");
        let found = computer.all(Some(&apps));
        assert_eq!(asks(&found), Some(false));
        let old: Vec<_> = found.iter().filter(|one| one.is_too_old()).collect();
        assert_eq!(old.iter().map(|one| one.within).collect::<Vec<_>>(), [Some("Windsurf")]);
        // One on another computer has no app here.
        computer.put(".vscode-server/extensions/anthropic.claude-code-2.0.1/a", "");
        assert_eq!(computer.all(Some(&apps)).len(), 3);
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn one_that_is_being_written_is_asked_a_moment_later() {
        let computer = computer();
        computer.script("bin/claude", "echo '2.1.358 (Claude Code)'");
        let program = computer.0.path().join("bin/claude");
        let writes = fs::File::options().append(true).open(program).unwrap();
        let done = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            drop(writes);
        });
        assert_eq!(computer.asks(), Some(true));
        done.join().unwrap();
    }

    #[test]
    fn a_script_in_its_place_is_asked() {
        for (says, wanted) in [
            ("echo '2.1.358 (Claude Code)'", Some(true)),
            ("echo '2.1.20 (Claude Code)'", Some(false)),
            ("echo 'No version is set for claude'", None),
            ("echo '2.1.358 (Claude Code)'; exit 3", None),
        ] {
            let computer = computer();
            computer.script("bin/claude", says);
            assert_eq!(computer.asks(), wanted, "{says}");
        }
    }
}
