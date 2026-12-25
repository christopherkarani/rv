//! rv inside a box: gets the agent there, wires the guard, and starts it.

use std::ffi::OsString;
use std::fs::File;
use std::io::{Read as _, Write as _};
use std::net::{Shutdown, TcpStream};
use std::path::Path;
use std::process::{Command, ExitCode, ExitStatus, Stdio};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::talk::{Note, Stopped, Talk};
use rv_box::terminal::Interrupt;
use rv_box::{Agent, Installer, agent};
use rv_core::{App, Error, Host, Paths, Result};
use rv_hooks::wiring::{install_in_box, look_in_box, servers};
use rv_log::{Entry, Event, Log};

use super::super::log::was_stopped;
use crate::look;

/// How long the rv outside may take to say that the agent can draw. It is
/// gone after that, and so is the way out of the box.
const PATIENCE: Duration = Duration::from_secs(30);

/// The file in rv's folder that says that this home is a box's.
const IN_A_BOX: &str = "in-a-box";

/// Whether this rv is one inside a box.
pub(crate) fn is_inside(paths: &Paths) -> bool {
    paths.root().join(IN_A_BOX).exists()
}

/// Every port of a box leads to the rv outside, which goes by the name.
const PORT: u16 = 7070;

/// How many stops of one box are told.
pub(super) const MOST_STOPS: usize = 100;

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
    let ended = prepare(host, &agent, &talk).and_then(|paths| {
        let mut program = Command::new(program(&paths, &agent));
        program.args(&words);
        // The agent has a Ctrl-C of its own.
        let _interrupt = Interrupt::listen();
        let status = program.status().map_err(Error::file("Starting", Path::new(agent.program)))?;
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

fn prepare(host: Host, agent: &Agent, talk: &Talk) -> Result<Paths> {
    talk.say(&Note::Booted)?;
    let paths = Paths::installed()?;
    if !program(&paths, agent).exists() {
        talk.say(&Note::Installing)?;
        install(agent, &paths)?;
    }
    take_config(talk.config().as_deref(), &paths)?;
    let here = std::env::current_dir().unwrap_or_default();
    for project in [Path::new("/work"), &here] {
        install_in_box(host, &paths, &project.to_string_lossy())?;
    }
    look_in_box(host, &paths, talk.look().as_deref())?;
    if let Some(app) = App::of(host) {
        let mark = paths.root().join(IN_A_BOX);
        std::fs::write(&mark, "").map_err(Error::file("Writing", &mark))?;
        // Even with none outside: one may be added while the box runs.
        servers::install(app, &paths, &[])?;
    }
    let signed_in = paths.home().join(agent.sign_in).exists();
    talk.say(&Note::Ready { signed_in })?;
    let start = Instant::now();
    while !talk.may_go() {
        if start.elapsed() > PATIENCE {
            return Err(Error::NotHere("The rv outside the box is gone.".to_owned()));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Ok(paths)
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
