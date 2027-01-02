//! `rv run`.
//!
//! What rv says goes to standard error, so that a program's output can still
//! be piped. Exit codes are the program's own; 125, 126 and 127 mean what
//! they mean for `env` and `nohup`: rv refused, the program cannot be
//! started, and there is no such program.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::io::ErrorKind;
use std::os::unix::process::ExitStatusExt as _;
use std::path::Path;
use std::process::{ExitCode, ExitStatus};
use std::sync::{Arc, Mutex, PoisonError};

use rv_core::{Error, Paths, Result, redact};
use rv_keys::proxy::Use;
use rv_keys::store::{self, Store};
use rv_keys::{Key, Loan, Session, follow, index};

use super::keys::uses::{Recorder, is_turned_away};
use super::keys::{called, files_with_keys, here, word_for};
use crate::look::{self, Tone};

const REFUSED: u8 = 125;
const NOT_STARTED: u8 = 126;
const NO_PROGRAM: u8 = 127;

/// Where the real keys went.
#[derive(Default)]
pub(super) struct Calls {
    /// Writes them down too.
    recorder: Option<Recorder>,
    number: usize,
    keys: BTreeMap<String, OfKey>,
    hosts: BTreeSet<String>,
    /// Why rv kept a key to itself, each reason once.
    refused: Vec<String>,
}

/// The calls with one key.
#[derive(Debug, Default)]
struct OfKey {
    number: usize,
    /// What came back last.
    status: Option<u16>,
}

impl Calls {
    pub(super) fn recorded(recorder: Recorder) -> Self {
        Self { recorder: Some(recorder), ..Self::default() }
    }

    /// The box opened a connection to this host.
    pub(super) fn reached(&self, host: &str) {
        self.recorder.iter().for_each(|recorder| recorder.reached(host));
    }

    pub(super) fn saw(&mut self, one: &Use) {
        self.recorder.iter().for_each(|recorder| recorder.saw(one));
        match &one.refused {
            Some(why) if !self.refused.contains(why) => self.refused.push(why.clone()),
            Some(_) => {}
            None if one.keys.is_empty() => {}
            None => {
                self.number += 1;
                self.hosts.insert(one.host.clone());
                for key in &one.keys {
                    let of = self.keys.entry(key.clone()).or_default();
                    of.number += 1;
                    // A call that got no answer says nothing about the key.
                    of.status = one.status.or(of.status);
                }
            }
        }
    }

    fn count(&self) -> String {
        look::count(self.number, "call", "calls")
    }

    fn hosts(&self) -> String {
        const MOST: usize = 3;
        let mut hosts: Vec<String> = self.hosts.iter().cloned().collect();
        if hosts.len() > MOST {
            hosts = vec![look::count(hosts.len(), "site", "sites")];
        }
        look::and(&hosts)
    }

    /// `STRIPE_SECRET_KEY, 4 calls to api.stripe.com`. `None` without a call.
    pub(super) fn of_box(&self) -> Option<String> {
        let keys: Vec<String> = self.keys.keys().cloned().collect();
        (self.number > 0).then(|| format!("{}, {} to {}", few(&keys), self.count(), self.hosts()))
    }
}

/// `A, B and 3 more`
pub(super) fn few(names: &[String]) -> String {
    match names {
        [first, second, more @ ..] if more.len() > 1 => {
            format!("{first}, {second} and {} more", more.len())
        }
        all => look::and(all),
    }
}

/// Runs a program with stand-ins for the keys rv holds, and ends as it did.
pub(super) fn show(program: &[OsString], paths: &Paths) -> Result<ExitCode> {
    let recorder = Recorder::new(paths, None, std::env::current_dir().ok());
    let calls = Arc::new(Mutex::new(Calls::recorded(recorder)));
    let (session, keys) = match prepare(program, paths, &calls) {
        Ok(prepared) => prepared,
        Err(why) => return Ok(stop(&why, REFUSED)),
    };
    let ended = session.run(program);
    let calls = std::mem::take(&mut *calls.lock().unwrap_or_else(PoisonError::into_inner));
    let name = program.first().map(|name| name.to_string_lossy()).unwrap_or_default();
    Ok(match ended {
        Ok(status) => {
            tell(&calls, &keys);
            ExitCode::from(code(status))
        }
        Err(Error::File { source, .. }) if source.kind() == ErrorKind::NotFound => {
            stop(&Error::NotHere(format!("There is no program called {name}.")), NO_PROGRAM)
        }
        Err(Error::File { source, .. }) => stop(
            &Error::NotHere(format!("{name} does not start: {}.", rv_core::error::said(&source))),
            NOT_STARTED,
        ),
        Err(why) => stop(&why, REFUSED),
    })
}

/// What rv says after the program: what each service did with its key.
fn tell(calls: &Calls, keys: &[Key]) {
    if (calls.number > 0 || !calls.refused.is_empty()) && look::is_for_a_person() {
        look::note("");
    }
    let mut turned = Vec::new();
    for (name, of) in &calls.keys {
        let Some(key) = keys.iter().find(|key| key.name == *name) else { continue };
        let called = called(key);
        if is_turned_away(of.status) {
            turned.push((called, key));
        } else {
            look::aside(Tone::Green, &said_of(&called, of));
        }
    }
    let all: Vec<&Key> = keys.iter().collect();
    for (called, key) in turned {
        look::aside_plain(
            Tone::Amber,
            &format!("{called} turned its key away (401). It is too old, or was deleted."),
        );
        let way = look::way("Swap it", &format!("rv keys swap {}", word_for(key, &all)));
        look::note(&format!("       {way}"));
    }
    for why in &calls.refused {
        look::aside(Tone::Red, &look::plain(why));
    }
}

/// `Stripe took its key: 4 calls`
fn said_of(called: &str, of: &OfKey) -> String {
    let calls = look::count(of.number, "call", "calls");
    match of.status {
        Some(_) => format!("{called} took its key: {calls}"),
        None => format!("{called} did not answer: {calls}"),
    }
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

fn prepare(
    program: &[OsString],
    paths: &Paths,
    calls: &Arc<Mutex<Calls>>,
) -> Result<(Session, Vec<Key>)> {
    let folder = paths.keys();
    let here = here()?;
    let keys = store::known_in(&folder, &here)?;
    if keys.is_empty() {
        return Err(nothing_here(&folder)?);
    }
    let store: Arc<dyn Store> = store::open(&folder)?.into();
    let loans: Vec<Loan> =
        keys.iter().map(|key| store::lend(store.as_ref(), key)).collect::<Result<_>>()?;
    let lending = follow(loans.clone(), &folder, Some(&here), store);

    let seen = Arc::clone(calls);
    let on_use = Arc::new(move |one: Use| {
        seen.lock().unwrap_or_else(PoisonError::into_inner).saw(&one);
    });
    let session = Session::start(lending, &std::env::temp_dir(), on_use)?;
    let names: Vec<String> = loans.iter().map(|loan| loan.key.name.clone()).collect();
    let stand_in = if names.len() == 1 { "a stand-in" } else { "stand-ins" };
    let line = format!("{} gets {stand_in} for {}", said(program), few(&names));
    look::aside(Tone::Green, &line);
    if !session.removed().is_empty() {
        let names: Vec<String> =
            session.removed().iter().map(|name| name.to_string_lossy().into_owned()).collect();
        look::aside(
            Tone::Amber,
            &format!("left out {}, because a real key is in it", look::and(&names)),
        );
    }
    for (file, name, line) in files_with_keys(&loans, &here) {
        let at = line.map(|line| format!(" on line {line}")).unwrap_or_default();
        look::aside(Tone::Amber, &format!("{file} still holds the real {name}{at}"));
    }
    if look::is_for_a_person() {
        look::note("");
    }
    Ok((session, keys))
}

/// The program as it was typed, for the middle of a sentence.
fn said(program: &[OsString]) -> String {
    let words: Vec<String> =
        program.iter().map(|word| look::quoted(&word.to_string_lossy())).collect();
    look::cut(&look::plain(&redact::command(&words.join(" "))), 32)
}

/// Why a run would hold no key at all.
fn nothing_here(folder: &Path) -> Result<Error> {
    let elsewhere: Vec<String> =
        index::load(folder)?.into_iter().map(|kept| kept.key.name).collect();
    Ok(if elsewhere.is_empty() {
        Error::NotFound {
            what: "rv keeps no key yet, so there is nothing to lend.".to_owned(),
            try_this: Some("rv keys add"),
        }
    } else {
        Error::NotFound {
            what: format!("No key works in this folder.\nElsewhere: {}.", look::and(&elsewhere)),
            try_this: Some("rv keys add <name>"),
        }
    })
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    #[test]
    fn calls_are_told_in_a_few_words() {
        let mut calls = Calls::default();
        assert_eq!(calls.of_box(), None);
        let mut one = Use {
            keys: vec!["A_KEY".to_owned()],
            host: "api.a.test".to_owned(),
            method: "GET".to_owned(),
            path: "/".to_owned(),
            status: None,
            scrubbed: 0,
            refused: None,
        };
        let said = |calls: &Calls| said_of("Acme", &calls.keys["A_KEY"]);
        calls.saw(&one);
        assert_eq!(said(&calls), "Acme did not answer: 1 call");
        one.status = Some(200);
        calls.saw(&one);
        assert_eq!(said(&calls), "Acme took its key: 2 calls");
        assert_eq!(calls.of_box().unwrap(), "A_KEY, 2 calls to api.a.test");
        // The last answer counts.
        one.status = Some(401);
        calls.saw(&one);
        assert!(is_turned_away(calls.keys["A_KEY"].status));
        one.host = "b.test".to_owned();
        one.keys = vec!["B".to_owned()];
        calls.saw(&one);
        assert_eq!(calls.of_box().unwrap(), "A_KEY and B, 4 calls to api.a.test and b.test");
        // What rv kept to itself is no call.
        one.refused = Some("no".to_owned());
        calls.saw(&one);
        calls.saw(&one);
        assert_eq!((calls.number, &*calls.refused), (4, &["no".to_owned()][..]));
    }
}
