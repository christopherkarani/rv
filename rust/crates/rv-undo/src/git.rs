//! Asks the user's own Git, in a way that no project can use to start
//! something else.
//!
//! A project's `.git/config` can name programs that Git runs: hooks, a file
//! watcher, filters for file contents. All of them are switched off here. So
//! is everything that writes, unless `rv undo` asks for it.

use std::ffi::{OsStr, OsString};
use std::io::{Read as _, Write as _};
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// Where Git is looked for first. On a Mac, `/usr/bin/git` only opens a window
/// that offers to install it when it is missing.
const PROGRAMS: &[&str] = if cfg!(target_vendor = "apple") {
    &[
        "/opt/homebrew/bin/git",
        "/usr/local/bin/git",
        "/Library/Developer/CommandLineTools/usr/bin/git",
        "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
    ]
} else {
    &["/usr/bin/git", "/usr/local/bin/git", "/bin/git"]
};

/// Settings for every call.
const ALWAYS: [&str; 13] = [
    "core.hooksPath=/dev/null",
    "core.fsmonitor=false",
    "core.untrackedCache=false",
    "core.attributesFile=/dev/null",
    "submodule.recurse=false",
    "protocol.allow=never",
    "credential.helper=",
    "gc.auto=0",
    "maintenance.auto=false",
    "log.showSignature=false",
    "commit.gpgSign=false",
    "advice.detachedHead=false",
    "safe.directory=*",
];

/// The most an answer of Git may hold. Twenty times the longest list of a
/// very large project.
const MOST_ANSWER: u64 = 512 * 1024 * 1024;

/// Where the parts of a Git project are.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    /// The folder with the project's files. `None` for a bare one.
    pub(crate) top: Option<PathBuf>,
    /// This working folder's own Git data: `HEAD`, `index`.
    pub(crate) dir: PathBuf,
    /// The data all its working folders share: branches, commits.
    pub(crate) common: PathBuf,
}

/// Finds the Git project a folder is in, without Git.
pub(crate) fn find(within: &Path) -> Option<Place> {
    let within = within.canonicalize().ok()?;
    within.ancestors().find_map(|folder| {
        let dot = folder.join(".git");
        let dir = match dot.metadata() {
            Ok(meta) if meta.is_dir() => dot.canonicalize().ok(),
            Ok(meta) if meta.is_file() && meta.len() < 8192 => {
                let text = std::fs::read(&dot).ok()?;
                let to = text.strip_prefix(b"gitdir: ")?;
                folder.join(OsStr::from_bytes(to.trim_ascii_end())).canonicalize().ok()
            }
            _ => None,
        };
        let (top, dir) = match dir.filter(|dir| is_git_data(dir)) {
            Some(dir) => (Some(folder.to_owned()), dir),
            // A bare project, or a folder inside `.git`.
            None if is_git_data(folder) => (None, folder.to_owned()),
            None => return None,
        };
        let common = std::fs::read(dir.join("commondir")).ok();
        let common = common.and_then(|text| {
            dir.join(OsStr::from_bytes(text.trim_ascii_end())).canonicalize().ok()
        });
        Some(Place { top, common: common.unwrap_or_else(|| dir.clone()), dir })
    })
}

fn is_git_data(folder: &Path) -> bool {
    folder.join("HEAD").symlink_metadata().is_ok()
        && (folder.join("commondir").is_file() || folder.join("objects").is_dir())
}

/// The user's Git, set to one project.
#[derive(Debug, Clone)]
pub(crate) struct Git {
    program: PathBuf,
    /// The folder it runs in.
    within: PathBuf,
    home: Option<PathBuf>,
    pub(crate) place: Place,
    /// Settings that switch the project's own programs off.
    off: Vec<String>,
    /// The project's settings and the user's, as `git config` lists them.
    settings: Vec<(String, String)>,
}

impl Git {
    /// `Err` says, in a plain sentence, why Git cannot be asked. `Ok(None)`
    /// means that the folder is in no Git project.
    pub(crate) fn open(
        within: &Path,
        home: Option<&Path>,
        deadline: Instant,
    ) -> Result<Option<Self>, String> {
        let Some(place) = find(within) else { return Ok(None) };
        let program = program(place.top.as_deref())
            .ok_or("Git was not found, so rv could not ask it what would be lost.")?;
        let mut git = Self {
            program,
            within: within.to_owned(),
            home: home.map(Path::to_owned),
            place,
            off: Vec::new(),
            settings: Vec::new(),
        };
        // The one call that reads the user's own settings; it starts nothing.
        let mut command = git.bare_command();
        command.env_remove("GIT_CONFIG_GLOBAL").env_remove("GIT_CONFIG_NOSYSTEM");
        command.args(["-c", "safe.directory=*", "config", "-z", "--list"]);
        let listed = ask(&mut command, None, deadline).map_err(|why| {
            format!("Git did not answer, so rv could not ask it what would be lost: {why}")
        })?;
        for entry in String::from_utf8_lossy(&listed).split('\0').filter(|e| !e.is_empty()) {
            let (key, value) = entry.split_once('\n').unwrap_or((entry, "true"));
            git.settings.push((key.to_owned(), value.to_owned()));
        }
        for (key, value) in &git.settings {
            // These say how files are read. They may be the user's own.
            if matches!(key.as_str(), "core.excludesfile" | "core.autocrlf" | "core.eol") {
                git.off.push(format!("{key}={value}"));
            }
            let Some(name) = key.strip_prefix("filter.").and_then(|k| k.rsplit_once('.')) else {
                continue;
            };
            let (name, _) = name;
            // `-c` ends a name at its first `=`.
            if name.contains('=') {
                return Err(
                    "This project's Git settings name a filter program that rv cannot switch \
                            off, so rv did not ask Git what would be lost."
                        .to_owned(),
                );
            }
            if git.off.iter().any(|off| off.starts_with(&format!("filter.{name}.clean="))) {
                continue;
            }
            git.off.extend(
                ["clean=", "smudge=", "process=", "required=false"]
                    .map(|o| format!("filter.{name}.{o}")),
            );
        }
        Ok(Some(git))
    }

    /// Asks Git something. `Err` is what Git said, or that it took too long.
    pub(crate) fn ask(
        &self,
        words: &[&str],
        input: Option<Vec<u8>>,
        deadline: Instant,
    ) -> Result<Vec<u8>, String> {
        ask(&mut self.command(words), input, deadline)
    }

    /// The same with paths behind a `--`.
    pub(crate) fn ask_about(
        &self,
        words: &[&str],
        only: &[String],
        deadline: Instant,
    ) -> Result<Vec<u8>, String> {
        let mut command = self.command(words);
        command.arg("--").args(only);
        ask(&mut command, None, deadline)
    }

    /// One line of an answer. `None` when Git says no.
    pub(crate) fn line(&self, words: &[&str], deadline: Instant) -> Option<String> {
        let answer = self.ask(words, None, deadline).ok()?;
        let line = String::from_utf8_lossy(&answer).trim_end().to_owned();
        (!line.is_empty()).then_some(line)
    }

    /// The commit a name stands for.
    pub(crate) fn commit(&self, name: &str, deadline: Instant) -> Option<String> {
        let name = format!("{name}^{{commit}}");
        self.line(&["rev-parse", "--verify", "--quiet", "--end-of-options", &name], deadline)
    }

    /// The same, with another list of staged files than the project's own.
    pub(crate) fn ask_index(
        &self,
        index: Option<&Path>,
        words: &[&str],
        only: &[String],
        deadline: Instant,
    ) -> Result<Vec<u8>, String> {
        let mut command = self.command(words);
        command.arg("--").args(only);
        if let Some(index) = index {
            command.env("GIT_INDEX_FILE", index);
        }
        ask(&mut command, None, deadline)
    }

    pub(crate) fn setting(&self, key: &str) -> Option<&str> {
        self.settings.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }

    /// A branch's own settings.
    pub(crate) fn settings_of(&self, branch: &str) -> Vec<(String, String)> {
        let start = format!("branch.{branch}.");
        let own = |key: &str| key.strip_prefix(&start).is_some_and(|last| !last.contains('.'));
        self.settings.iter().filter(|(key, _)| own(key)).cloned().collect()
    }

    fn command(&self, words: &[&str]) -> Command {
        let mut command = self.bare_command();
        for setting in ALWAYS.iter().copied().chain(self.off.iter().map(String::as_str)) {
            command.args(["-c", setting]);
        }
        command.args(words);
        command
    }

    /// Git without the settings that switch things off.
    fn bare_command(&self) -> Command {
        let mut command = Command::new(&self.program);
        command.env_clear();
        for (name, value) in [
            ("PATH", "/usr/bin:/bin"),
            ("LC_ALL", "C"),
            ("GIT_CONFIG_NOSYSTEM", "1"),
            ("GIT_CONFIG_GLOBAL", "/dev/null"),
            ("GIT_ATTR_NOSYSTEM", "1"),
            ("GIT_OPTIONAL_LOCKS", "0"),
            ("GIT_NO_LAZY_FETCH", "1"),
            ("GIT_ALLOW_PROTOCOL", "none"),
            ("GIT_TERMINAL_PROMPT", "0"),
            ("GIT_AUTHOR_NAME", "rv undo"),
            ("GIT_AUTHOR_EMAIL", "rv@localhost"),
            ("GIT_COMMITTER_NAME", "rv undo"),
            ("GIT_COMMITTER_EMAIL", "rv@localhost"),
        ] {
            command.env(name, value);
        }
        if let Some(home) = &self.home {
            command.env("HOME", home);
        }
        command.current_dir(&self.within).args(["--no-optional-locks", "--no-pager"]);
        command
    }
}

fn program(project: Option<&Path>) -> Option<PathBuf> {
    let known = PROGRAMS.iter().map(PathBuf::from);
    let path = std::env::var_os("PATH").unwrap_or_default();
    let shim = cfg!(target_vendor = "apple").then(|| Path::new("/usr/bin"));
    let others = std::env::split_paths(&path)
        // A project must not bring its own.
        .filter(|folder| folder.is_absolute() && Some(folder.as_path()) != shim)
        .filter(|folder| project.is_none_or(|project| !folder.starts_with(project)))
        .map(|folder| folder.join("git"))
        .collect::<Vec<_>>();
    known.chain(others).find(|program| program.is_file())
}

/// Runs a program and gives what it writes. It is stopped at `deadline`.
pub(crate) fn ask(
    command: &mut Command,
    input: Option<Vec<u8>>,
    deadline: Instant,
) -> Result<Vec<u8>, String> {
    let stdin = if input.is_some() { Stdio::piped() } else { Stdio::null() };
    let started = command.stdin(stdin).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn();
    let mut child = started.map_err(|e| e.to_string())?;
    if let (Some(mut to), Some(text)) = (child.stdin.take(), input) {
        std::thread::spawn(move || drop(to.write_all(&text)));
    }
    let answer = child.stdout.take().map(|from| gather(from, MOST_ANSWER));
    let said = child.stderr.take().map(|from| gather(from, 4096));
    let left = |at_least| deadline.saturating_duration_since(Instant::now()).max(at_least);
    let answer = answer.and_then(|a| a.recv_timeout(left(Duration::ZERO)).ok());
    if answer.is_none() {
        let _ = child.kill();
        let _ = child.wait();
        return Err("it took too long".to_owned());
    }
    // It has closed its output, so it is about to end.
    let ended = child.wait().map_err(|e| e.to_string())?;
    if ended.success() {
        return answer.flatten().ok_or_else(|| "its answer could not be read".to_owned());
    }
    let said = said.and_then(|s| s.recv_timeout(Duration::from_millis(50)).ok()).flatten();
    let said = String::from_utf8_lossy(&said.unwrap_or_default()).into_owned();
    let line = said.lines().next().unwrap_or("it failed");
    let line = ["fatal: ", "error: "].iter().find_map(|m| line.strip_prefix(m)).unwrap_or(line);
    Err(line.replace(char::is_control, "?"))
}

/// Reads to the end on another thread, so that a program that never ends
/// cannot hold rv up.
fn gather(from: impl std::io::Read + Send + 'static, most: u64) -> mpsc::Receiver<Option<Vec<u8>>> {
    let (send, receive) = mpsc::channel();
    std::thread::spawn(move || {
        let mut text = Vec::new();
        let read = from.take(most).read_to_end(&mut text);
        let _ = send.send(
            read.ok()
                .filter(|_| u64::try_from(text.len()).is_ok_and(|l| l < most) || most < MOST_ANSWER)
                .map(|_| text),
        );
    });
    receive
}

/// The parts of an answer that end in a zero byte.
pub(crate) fn parts(answer: &[u8]) -> impl Iterator<Item = &[u8]> {
    answer.split(|b| *b == 0).filter(|part| !part.is_empty())
}

pub(crate) fn path(bytes: &[u8]) -> PathBuf {
    PathBuf::from(OsString::from(OsStr::from_bytes(bytes)))
}

/// One entry of the stash.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Stashed {
    pub(crate) commit: String,
    pub(crate) message: String,
}

/// The stash, newest first, read from Git's own list of it.
pub(crate) fn stash(place: &Place) -> Vec<Stashed> {
    let list = std::fs::read(place.common.join("logs/refs/stash")).unwrap_or_default();
    let list = String::from_utf8_lossy(&list).into_owned();
    let entry = |line: &str| {
        let (head, message) = line.split_once('\t').unwrap_or((line, ""));
        let commit = head.split(' ').nth(1).filter(|c| c.len() >= 40)?;
        Some(Stashed { commit: commit.to_owned(), message: message.to_owned() })
    };
    list.lines().rev().filter_map(entry).collect()
}

/// Whether the last thing that happened to a branch, or to `HEAD`, was a move
/// from `old` to `new`.
pub(crate) fn moved_once(log: &Path, old: &str, new: &str) -> bool {
    let log = std::fs::read(log).unwrap_or_default();
    let last = log.trim_ascii_end().rsplit(|b| *b == b'\n').next().unwrap_or(b"");
    last.starts_with(format!("{old} {new} ").as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_that_does_not_end_is_stopped() {
        let start = Instant::now();
        let deadline = start + Duration::from_millis(100);
        let answer = ask(Command::new("sleep").arg("30"), None, deadline);
        assert_eq!(answer, Err("it took too long".to_owned()));
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_program_gets_its_input_and_says_what_failed() {
        let soon = Instant::now() + Duration::from_secs(20);
        let long = vec![b'x'; 1 << 20];
        assert_eq!(ask(&mut Command::new("cat"), Some(long.clone()), soon).unwrap(), long);
        let failed = ask(
            Command::new("sh").args(["-c", "echo 'fatal: no such thing' >&2; exit 1"]),
            None,
            soon,
        );
        assert_eq!(failed, Err("no such thing".to_owned()));
    }
}
