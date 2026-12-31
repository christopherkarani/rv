//! rv inside a box: gets the agent there, wires the guard, and starts it.

use std::ffi::OsString;
use std::fs::{DirBuilder, File};
use std::io::{IsTerminal as _, Read as _, Write as _};
use std::net::{Shutdown, TcpStream};
use std::os::unix::fs::DirBuilderExt as _;
use std::path::Path;
use std::process::{Command, ExitCode, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::talk::{Note, Stopped, Talk};
use rv_box::terminal::Interrupt;
use rv_box::{Agent, Helpers, Installer, agent};
use rv_core::{App, Error, Host, Paths, Result};
use rv_hooks::wiring::{InBox, install_in_box, look_in_box, servers};
use rv_log::{Entry, Event, Log};

use super::super::log::was_stopped;
use super::seat;
use crate::look::{self, Tone};

/// How long the rv outside may take to say that the agent can draw. It is
/// gone after that, and so is the way out of the box.
const PATIENCE: Duration = Duration::from_secs(30);
/// How long an agent's helpers may take: two small files.
pub(super) const TO_GET: Duration = Duration::from_secs(20);
/// How long OpenCode may take to find Claude and its sign-in.
const TO_FIND: Duration = Duration::from_secs(30);

/// The file in rv's folder that says that this home is a box's.
const IN_A_BOX: &str = "in-a-box";
/// The one that says that OpenCode here knows of Claude's sign-in.
const KNOWS_CLAUDE: &str = "opencode-knows-claude";

/// Whether this rv is one inside a box.
pub(crate) fn is_inside(paths: &Paths) -> bool {
    paths.root().join(IN_A_BOX).exists()
}

/// What says which box this is, to every program in it.
pub(super) const NAME_INSIDE: &str = "RV_BOX";

/// The name of the box this rv is in. The boxes of an agent in one project
/// share a home and write into one log, and this tells their lines apart.
pub(crate) fn name_of_this(paths: &Paths) -> Option<String> {
    let name = std::env::var(NAME_INSIDE).ok().filter(|_| is_inside(paths))?;
    is_id(&name).then_some(name)
}

/// Whether this can be the name of a box, or of a line in its log.
pub(in crate::screens) fn is_id(name: &str) -> bool {
    (6..=16).contains(&name.len()) && name.chars().all(char::is_alphanumeric)
}

/// Every port of a box leads to the rv outside, which goes by the name.
const PORT: u16 = 7070;

/// How many stops of one box are told.
pub(in crate::screens) const MOST_STOPS: usize = 100;

/// Codex shares a program in the background among its windows, and writes down
/// in its home where that one is. Boxes of a project share the home, and another box is
/// another computer: a second Codex there did not start. A Codex that does not
/// know the setting yet passes over it here, but in the computer's settings it
/// would not start because of it.
const NO_DAEMON: [&str; 2] = ["-c", "features.daemon_auto_start=false"];

/// `rv box-inside <agent> <folder of notes> -- <the agent's words>`
pub(crate) fn start(mut words: impl Iterator<Item = OsString>) -> ExitCode {
    let host = words.next().and_then(|word| Host::from_word(&word.to_string_lossy()));
    let known = host.and_then(|host| Some((host, agent(host)?)));
    let (Some((host, agent)), Some(talk)) = (known, words.next()) else {
        return ExitCode::from(64);
    };
    let talk = Talk::at(talk);
    let words: Vec<OsString> = words.skip(1).collect();
    let started = Timestamp::now();
    let ended = prepare(host, &agent, &talk, &words).and_then(|(paths, seen)| {
        if let Some(word) = seen.word {
            look::say(&look::bar_line(Tone::Amber, &word));
        }
        // The agent has a Ctrl-C of its own, and so has a sign-in.
        let _interrupt = Interrupt::listen();
        if let Some((through, model)) = seen.through {
            sign_in(through, &model, &agent, &paths);
        }
        let mut program = Command::new(program(&paths, &agent));
        if host == Host::Codex {
            program.args(NO_DAEMON);
        }
        program.args(&words);
        let status = program.status().map_err(Error::file("Starting", Path::new(agent.program)));
        if host == Host::Opencode {
            seat::give_sign_ins(&paths);
        }
        let status = status?;
        let _ = talk.say(&Note::Ended { stops: stops(&paths, started) });
        Ok(status)
    });
    match ended {
        Ok(status) => ExitCode::from(super::super::run::code(status)),
        Err(why) => {
            let _ = talk.say(&Note::Failed(why.to_string()));
            ExitCode::FAILURE
        }
    }
}

/// `rv mcp serve <app>` inside a box: a pipe to the servers outside. `None`
/// when this is no box.
pub(crate) fn servers(paths: &Paths) -> Option<Result<ExitCode>> {
    is_inside(paths).then(|| {
        let mut outside = TcpStream::connect((rv_mcp::ROOM, PORT))
            .map_err(|_| Error::NotHere("The rv outside this box does not answer.".to_owned()))?;
        let lost = |_| Error::NotHere("The way out of this box is gone.".to_owned());
        outside.set_nodelay(true).map_err(lost)?;
        let mut asks = outside.try_clone().map_err(lost)?;
        // It ends with this process: the agent may keep its side open.
        std::thread::spawn(move || {
            let _ = std::io::copy(&mut std::io::stdin(), &mut asks);
            let _ = asks.shutdown(Shutdown::Write);
        });
        let mut answers = std::io::stdout();
        let mut piece = [0; 16 * 1024];
        while let Ok(length @ 1..) = outside.read(&mut piece) {
            let piece = piece.get(..length).unwrap_or(&[]);
            if answers.write_all(piece).and_then(|()| answers.flush()).is_err() {
                break;
            }
        }
        Ok(ExitCode::SUCCESS)
    })
}

/// Claude is told of a folder for its passing files, and in a new box its
/// first command may be there before the folder is. So rv makes the folder
/// that a command names.
pub(crate) fn make_scratch(command: &str, paths: &Paths) {
    if let Some(folder) = scratch(command).filter(|_| is_inside(paths)) {
        let _ = DirBuilder::new().recursive(true).mode(0o700).create(folder);
    }
}

fn scratch(command: &str) -> Option<&str> {
    const LAST: &str = "/scratchpad";
    let text = command.get(command.find("/tmp/claude-")?..)?;
    let folder = text.get(..text.find(LAST)? + LAST.len())?;
    let is_plain = |c: char| c.is_ascii_alphanumeric() || "/-_.".contains(c);
    (folder.chars().all(is_plain) && !folder.contains("..")).then_some(folder)
}

fn stops(paths: &Paths, since: Timestamp) -> Vec<Stopped> {
    let is_new = |entry: &Entry| was_stopped(entry) && entry.at >= since;
    let mut all = Log::at(paths.log()).newest(MOST_STOPS, is_new).unwrap_or_default();
    all.reverse();
    let told = all.into_iter().filter_map(|entry| match entry.event {
        Event::Judged { kind, what, .. } => {
            Some(Stopped { id: entry.id, at: entry.at, cwd: entry.cwd, kind, what })
        }
        _ => None,
    });
    told.collect()
}

fn program(paths: &Paths, agent: &Agent) -> std::path::PathBuf {
    paths.home().join(".local/bin").join(agent.program)
}

/// Gives back what there is to know before the agent starts.
fn prepare(host: Host, agent: &Agent, talk: &Talk, words: &[OsString]) -> Result<(Paths, InBox)> {
    talk.say(&Note::Booted)?;
    let paths = Paths::installed()?;
    if !program(&paths, agent).exists() {
        talk.say(&Note::Installing(host))?;
        install(agent, &paths)?;
    }
    if let Some(helpers) = agent.helpers.filter(|all| !have_come(all, &paths)) {
        talk.say(&Note::Installing(host))?;
        get_helpers(&helpers, agent, &paths);
    }
    take_config(talk.config().as_deref(), &paths)?;
    let here = std::env::current_dir().unwrap_or_default();
    let guard = |host| {
        let mut projects = [Path::new("/work"), &here].into_iter();
        projects.try_for_each(|at| install_in_box(host, &paths, &at.to_string_lossy()))
    };
    guard(host)?;
    if host == Host::Opencode {
        seat::settle(&paths);
        seat::bring_sign_ins(&paths, &program(&paths, agent), &talk.opencode_before());
        seat::gather_models(&paths);
    }
    let mut seen = look_in_box(host, &paths, talk.look().as_deref())?;
    if host == Host::Opencode {
        seat::hand_out_models(&paths);
    }
    seen.through = seen.through.filter(|_| agent.starts_session(words));
    if let Some((through, model)) = &seen.through
        && let Some(with) = rv_box::agent(*through)
    {
        let has_come = program(&paths, &with).exists() || {
            talk.say(&Note::Installing(*through))?;
            install(&with, &paths).is_ok()
        };
        if has_come {
            // An agent may start it too.
            guard(*through)?;
        } else {
            // Another model does until the next start.
            let name = look::agent(*through);
            seen.word = Some(format!("{name} could not be installed, and {model} needs it."));
            seen.through = None;
        }
    }
    if let Some(app) = App::of(host) {
        let mark = paths.root().join(IN_A_BOX);
        std::fs::write(&mark, "").map_err(Error::file("Writing", &mark))?;
        // Even with none outside: one may be added while the box runs.
        servers::install(app, &paths, &[])?;
    }
    let signed_in = is_signed_in(agent, &paths);
    talk.say(&Note::Ready { signed_in })?;
    let start = Instant::now();
    while !talk.may_go() {
        if start.elapsed() > PATIENCE {
            return Err(Error::NotHere("The rv outside the box is gone.".to_owned()));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Ok((paths, seen))
}

/// Pi makes the file at its first start already, with `{}` in it. rv looks at
/// the size alone.
fn is_signed_in(agent: &Agent, paths: &Paths) -> bool {
    const EMPTY: u64 = 4;
    let size = |file| paths.home().join(file).metadata().map_or(0, |file| file.len());
    agent.sign_in.is_some_and(|file| size(file) > EMPTY)
}

/// Lets the person sign in to the agent that their model runs through, and
/// tells OpenCode of it. Without that, OpenCode starts with another model
/// and says so.
fn sign_in(through: Host, model: &str, opencode: &Agent, paths: &Paths) {
    let Some(with) = agent(through) else { return };
    let claude = || {
        let mut claude = Command::new(program(paths, &with));
        claude.arg("auth");
        claude
    };
    let mut status = claude();
    status.arg("status");
    // It may have a key of the project instead.
    if !is_signed_in(&with, paths) && !is_done(&mut status, TO_GET) {
        if !std::io::stdin().is_terminal() || !std::io::stdout().is_terminal() {
            return;
        }
        let name = look::agent(through);
        let why = format!(
            "Your model {model} runs through it. Every OpenCode box shares the sign-in. \
             Ctrl-C skips it."
        );
        look::bar(Tone::Amber, &format!("Sign in to {name} once"), "", &why);
        look::blank();
        let _ = claude().arg("login").status();
        look::blank();
        if !is_signed_in(&with, paths) {
            return;
        }
    }
    let mark = paths.root().join(KNOWS_CLAUDE);
    if !mark.exists() {
        let mut tells = Command::new(program(paths, opencode));
        tells.args(["auth", "login", "claude-agent", "--method", "claude-login"]);
        if is_done(&mut tells, TO_FIND) {
            let _ = std::fs::write(&mark, "");
        }
    }
}

/// Runs a program without a word. Whether it did what it was to do.
pub(super) fn is_done(command: &mut Command, most: Duration) -> bool {
    command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    let Ok(mut runs) = command.spawn() else { return false };
    let start = Instant::now();
    loop {
        match runs.try_wait() {
            Ok(None) if start.elapsed() < most => std::thread::sleep(Duration::from_millis(20)),
            Ok(Some(status)) => return status.success(),
            _ => {
                let _ = runs.kill();
                let _ = runs.wait();
                return false;
            }
        }
    }
}

/// Puts rv's settings where the hook reads them. An agent in another box may
/// be asking rv at this moment: it finds the old file or the new one.
fn take_config(config: Option<&[u8]>, paths: &Paths) -> Result<()> {
    let file = paths.config();
    if std::fs::read(&file).ok().as_deref() == config {
        return Ok(());
    }
    let half = file.with_extension(format!("half-{}", std::process::id()));
    match config {
        Some(config) => std::fs::write(&half, config).and_then(|()| std::fs::rename(&half, &file)),
        None => std::fs::remove_file(&file),
    }
    .map_err(Error::file("Writing", &file))
}

/// Runs the installer of the agent's makers.
fn install(agent: &Agent, paths: &Paths) -> Result<()> {
    let log = std::env::temp_dir().join("install.log");
    let said = File::create(&log).map_err(Error::file("Writing", &log))?;
    let mut installer = match agent.installer {
        Installer::Npm(package) => {
            let mut npm = Command::new("npm");
            npm.args(["install", "--global", "--no-fund", "--no-audit", package]);
            npm
        }
        Installer::Script(from) => {
            let mut shell = Command::new("bash");
            shell.args([
                "-c",
                "set -e -o pipefail; curl --fail --silent --show-error --location \"$0\" \
                 --output /tmp/install.sh; bash /tmp/install.sh --dir \"$1\"",
                from,
            ]);
            shell.arg(paths.home().join(".local/bin"));
            shell
        }
    };
    installer.stdin(Stdio::null()).current_dir(paths.home());
    installer.stderr(said.try_clone().map_err(Error::file("Writing", &log))?).stdout(said);
    let status = installer.status().map_err(Error::file("Starting", Path::new("the installer")));
    if status.as_ref().is_ok_and(ExitStatus::success) && program(paths, agent).exists() {
        return Ok(());
    }
    let said = std::fs::read_to_string(&log).unwrap_or_default();
    let is_reason = |line: &&str| !line.is_empty() && !line.contains("complete log of this run");
    let last = said.lines().map(str::trim).rfind(is_reason).unwrap_or("it did not say why");
    Err(Error::NotHere(format!("its installer stopped: {}", look::cut(last, 200))))
}

fn have_come(helpers: &Helpers, paths: &Paths) -> bool {
    helpers.files.iter().all(|file| paths.home().join(file).exists())
}

/// Without them the agent starts too, and tries by itself.
fn get_helpers(helpers: &Helpers, agent: &Agent, paths: &Paths) {
    let Installer::Npm(package) = agent.installer else { return };
    let package = paths.home().join(".local/lib/node_modules").join(package);
    let mut node = Command::new("node");
    node.args(["--input-type=module", "--eval", helpers.get]).arg(package);
    let _ = is_done(node.current_dir(paths.home()), TO_GET);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_folder_for_passing_files_is_known_by_its_name() {
        let folder = "/tmp/claude-1000/-work-site/5c09-53d7/scratchpad";
        for command in [
            format!("cd {folder} && magick a.svg a.png"),
            format!("magick a.svg \"{folder}/out/a.png\""),
            format!("python3 - <<'E'\nopen('{folder}/a', 'w')\nE"),
        ] {
            assert_eq!(scratch(&command), Some(folder), "{command}");
        }
        for command in [
            "ls /tmp/claude-1000",
            "echo scratchpad",
            "cat /tmp/claude-$UID/x/scratchpad/a",
            "ls /tmp/claude-1000/../../etc/scratchpad",
            "ls /tmp/claude-1000/a; cd b/scratchpad",
        ] {
            assert_eq!(scratch(command), None, "{command}");
        }
    }

    #[test]
    fn an_empty_sign_in_is_none() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv"), home.path());
        let pi = agent(Host::Pi).unwrap();
        assert!(!is_signed_in(&pi, &paths));
        let file = home.path().join(pi.sign_in.unwrap());
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, "{}\n").unwrap();
        assert!(!is_signed_in(&pi, &paths));
        std::fs::write(&file, r#"{"someone": {}}"#).unwrap();
        assert!(is_signed_in(&pi, &paths));
    }

    #[test]
    fn only_a_box_makes_it() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv"), home.path());
        std::fs::create_dir_all(paths.root()).unwrap();
        // A name of its own, because this is the real `/tmp`.
        let folder = tempfile::Builder::new().prefix("claude-").tempdir_in("/tmp").unwrap();
        let scratch = folder.path().join("s/scratchpad");
        let command = format!("cp a {}/a", scratch.display());
        make_scratch(&command, &paths);
        assert!(!scratch.exists());
        std::fs::write(paths.root().join(IN_A_BOX), "").unwrap();
        make_scratch(&command, &paths);
        assert!(scratch.is_dir());
    }
}
