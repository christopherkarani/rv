//! What happens when nobody is there to end a box: its window was closed, or
//! rv was killed, or the computer went off.
//!
//! Next to every box waits a second rv in a session of its own, for the first
//! one to end. When that one could not finish, it does: ends the box, brings
//! the work home and leaves word for the next `rv`. What not even that one
//! could do, the next start does.

use std::ffi::OsStr;
use std::io::{Read as _, Write as _};
use std::process::{Child, Command, ExitCode, Stdio};

use jiff::Timestamp;
use rv_box::engine::Engine;
use rv_box::home::{Homecoming, Landed};
use rv_box::run::{self, Away, Record, Run};
use rv_box::terminal::Terminal;
use rv_core::{Error, Paths, Result};

use super::end;

/// The second rv.
pub(super) struct Watcher(Child);

impl Watcher {
    pub(super) fn start(paths: &Paths, id: &str) -> Result<Self> {
        let mut watcher = Command::new(paths.binary());
        watcher.args([super::WATCH, id]).current_dir("/");
        // It learns that this rv ended from the pipe, whichever way it did.
        watcher.stdin(Stdio::piped()).stdout(Stdio::null());
        watcher.spawn().map(Self).map_err(|why| {
            Error::NotHere(format!(
                "rv could not start its own second half: {}.",
                rv_core::error::said(&why)
            ))
        })
    }

    /// This rv has said and done all there is.
    pub(super) fn dismiss(mut self) {
        if let Some(mut pipe) = self.0.stdin.take() {
            let _ = pipe.write_all(b".");
        }
        let _ = self.0.wait();
    }
}

/// The second rv itself: `rv box-watch <id>`.
pub(crate) fn watch(id: Option<&OsStr>) -> ExitCode {
    let _ = rustix::process::setsid();
    let terminal = Terminal::now();
    let mut said = Vec::new();
    let _ = std::io::stdin().lock().read_to_end(&mut said);
    let (Some(id), true) = (id.and_then(OsStr::to_str), said.is_empty()) else {
        return ExitCode::SUCCESS;
    };
    let Ok(paths) = Paths::installed() else { return ExitCode::FAILURE };
    let Some(run) = Run::take_over(&paths, id) else {
        run::clear_gone(&paths);
        return ExitCode::SUCCESS;
    };
    let ended = end_alone(&paths, run);
    if let Some(terminal) = terminal {
        terminal.reset_drawing();
    }
    if let Some((id, away)) = ended {
        let _ = away.leave(&paths, &id);
    }
    ExitCode::SUCCESS
}

/// Ends a run without anybody to ask. `None` when no box had started.
pub(in crate::screens) fn end_alone(paths: &Paths, run: Run) -> Option<(String, Away)> {
    let Some(record) = run.record() else {
        let _ = run.done();
        return None;
    };
    let id = run.id.clone();
    let landed = bring_home(paths, &run, &record);
    if landed.is_ok() {
        end::log_end(paths, &run.id, &record);
        let _ = run.done();
    }
    let (host, project) = (record.host, record.copy.project);
    let landed = landed.map_err(|why| why.to_string());
    Some((id, Away { host, project, at: Timestamp::now(), landed }))
}

fn bring_home(paths: &Paths, run: &Run, record: &Record) -> Result<Landed> {
    let engine = Engine::installed(paths);
    // Its agent may be in the middle of something.
    let _ = engine.stop(&run.name());
    run.end_box(&engine)?;
    let _turn = run::turn(paths, "landing")?;
    let work = Homecoming::look(&record.copy)?;
    end::log_stops(paths, run, record);
    end::land(paths, &run.id, record, work)
}

/// What crashes left behind, brought in order at the next start.
pub(super) fn tidy(paths: &Paths, left: Vec<Run>) -> Vec<Away> {
    left.into_iter().filter_map(|run| end_alone(paths, run)).map(|(_, away)| away).collect()
}
