//! `rv run`. Lane C.
//!
//! What rv says goes to standard error, so that a program's output can still
//! be piped. Exit codes are the program's own; 125, 126 and 127 mean what
//! they mean for `env` and `nohup`: rv refused, the program cannot be
//! started, and there is no such program.

use std::ffi::OsString;
use std::io::ErrorKind;
use std::os::unix::process::ExitStatusExt as _;
use std::path::Path;
use std::process::{ExitCode, ExitStatus};
use std::sync::{Arc, Mutex, PoisonError};

use anstream::eprintln;
use rv_core::{Error, Paths, Result};
use rv_keys::{Loan, Session, index, store};

use super::keys::{here, places, sentence, warn_about_files};
use crate::look::{self, BOLD, GREY};

const REFUSED: u8 = 125;
const NOT_STARTED: u8 = 126;
const NO_PROGRAM: u8 = 127;

/// Runs a program with stand-ins for the keys rv holds, and ends as it did.
pub(super) fn show(program: &[OsString], paths: &Paths) -> Result<ExitCode> {
    let problems = Arc::new(Mutex::new(Vec::new()));
    let session = match prepare(paths, &problems) {
        Ok(session) => session,
        Err(why) => return Ok(stop(&why, REFUSED)),
    };
    let ended = session.run(program);
    let mut problems =
        std::mem::take(&mut *problems.lock().unwrap_or_else(PoisonError::into_inner));
    problems.dedup();
    for why in problems {
        look::error(&Error::NotHere(why));
    }
    let name = program.first().map(|name| name.to_string_lossy()).unwrap_or_default();
    Ok(match ended {
        Ok(status) => ExitCode::from(code(status)),
        Err(Error::File { source, .. }) if source.kind() == ErrorKind::NotFound => {
            stop(&Error::NotHere(format!("There is no program called {name}.")), NO_PROGRAM)
        }
        Err(Error::File { source, .. }) => {
            stop(&Error::NotHere(format!("{name} does not start: {source}.")), NOT_STARTED)
        }
        Err(why) => stop(&why, REFUSED),
    })
}

fn stop(why: &Error, code: u8) -> ExitCode {
    look::error(why);
    ExitCode::from(code)
}

/// As a shell reports it: 128 and the signal's number for a program that was
/// stopped by one.
pub(super) fn code(status: ExitStatus) -> u8 {
    let number = status.code().or_else(|| status.signal().map(|signal| 128 + signal));
    number.and_then(|number| u8::try_from(number).ok()).unwrap_or(1)
}

fn prepare(paths: &Paths, problems: &Arc<Mutex<Vec<String>>>) -> Result<Session> {
    let folder = paths.keys();
    let here = here()?;
    let keys = store::known_in(&folder, &here)?;
    if keys.is_empty() {
        return Err(nothing_here(&folder)?);
    }
    let store = store::open(&folder)?;
    let loans: Vec<Loan> =
        keys.iter().map(|key| store::lend(store.as_ref(), key)).collect::<Result<_>>()?;
    drop(store);

    let seen = Arc::clone(problems);
    let on_use = Arc::new(move |one: rv_keys::proxy::Use| {
        if let Some(why) = one.refused {
            let mut seen = seen.lock().unwrap_or_else(PoisonError::into_inner);
            if !seen.contains(&why) {
                seen.push(why);
            }
        }
    });
    let session = Session::start(loans.clone(), &std::env::temp_dir(), on_use)?;
    for loan in &loans {
        let (name, places) = (&loan.key.name, places(&loan.key.sites));
        eprintln!(
            "{BOLD}◆ rv{BOLD:#} {GREY}{name} is a stand-in here. The real one goes only to \
             {places}.{GREY:#}"
        );
    }
    if !session.removed().is_empty() {
        let names: Vec<String> =
            session.removed().iter().map(|name| name.to_string_lossy().into_owned()).collect();
        let names = sentence(&names);
        eprintln!(
            "{BOLD}◆ rv{BOLD:#} {GREY}Left out, because a real key is in it: {names}.{GREY:#}"
        );
    }
    warn_about_files(&loans, &here);
    Ok(session)
}

/// Why a run would hold no key at all.
fn nothing_here(folder: &Path) -> Result<Error> {
    let elsewhere: Vec<String> =
        index::load(folder)?.into_iter().map(|kept| kept.key.name).collect();
    Ok(if elsewhere.is_empty() {
        Error::NotFound {
            what: "rv keeps no key yet, so there is nothing to lend.".to_owned(),
            try_this: Some("rv keys add STRIPE_SECRET_KEY"),
        }
    } else {
        Error::NotFound {
            what: format!("No key works in this folder. Elsewhere: {}.", sentence(&elsewhere)),
            try_this: Some("rv keys add <name>"),
        }
    })
}
