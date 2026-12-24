//! `rv hook <agent>`: one call in, one answer out.
//!
//! No other process takes part. The order is fixed: read, judge, keep a copy
//! when the command runs and takes something away, write the log, answer.
//! Whatever fails after the judgement fails quietly; the answer stands.

use std::ffi::OsStr;
use std::io::{Read as _, Write as _};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Instant;

use jiff::Timestamp;
use rv_core::{CallKind, Config, Host, Judgement, Paths, Severity, Stop, ToolCall, Verdict};
use rv_guard::{Around, DEADLINE, judge_in_time};
use rv_hooks::wiring::is_proof;
use rv_hooks::{Codec, Reply, Request, codec};
use rv_log::{Entry, Event, Log, new_id};
use rv_undo::{Budget, Keeper, losses};

/// More than any agent sends for a command the guard would read. The rest is
/// left unread, the JSON does not parse, and the call is stopped.
const MOST_INPUT: u64 = 16 * 1024 * 1024;

pub(crate) fn answer(host: Option<&OsStr>) -> ExitCode {
    let Some(host) = host.and_then(OsStr::to_str).and_then(Host::from_word) else {
        // A hook that names no agent rv knows was not written by rv.
        return ExitCode::from(64);
    };
    let codec = codec(host);
    let mut input = Vec::new();
    let read = std::io::stdin().lock().take(MOST_INPUT).read_to_end(&mut input);
    // A codec that panics has not read the request either.
    let request = match read {
        Ok(_) => {
            catch_unwind(AssertUnwindSafe(|| codec.read(&input))).unwrap_or(Request::Unreadable)
        }
        Err(_) => Request::Unreadable,
    };
    let reply = match request {
        Request::NotForUs => codec.run(),
        Request::Unreadable => codec.stop(&unreadable(), None),
        Request::Call(call) => judged(codec, &call),
    };
    send(&reply)
}

fn judged(codec: &dyn Codec, call: &ToolCall) -> Reply {
    if matches!(call.kind, CallKind::Other(_)) {
        return codec.run();
    }
    // Without its folder rv still guards: every pack that is always on, for a
    // home folder taken from the binary's own place.
    let paths = Paths::installed().ok();
    let around = around(call, paths.as_ref());
    let start = Instant::now();
    let judgement = judge_in_time(call, &around, DEADLINE);
    let micros = u64::try_from(start.elapsed().as_micros()).unwrap_or(u64::MAX);
    if let Some(paths) = paths.as_ref().filter(|_| !is_proof(call)) {
        // A fault in keeping a copy or writing the log must not lose the
        // answer: without one, the agent runs the command.
        let _ = catch_unwind(AssertUnwindSafe(|| record(call, &judgement, micros, paths)));
    }
    match &judgement.verdict {
        Verdict::Run => codec.run(),
        Verdict::Stop(stop) => codec.stop(stop, None),
    }
}

/// What the guard needs to know about this computer.
pub(crate) fn around(call: &ToolCall, paths: Option<&Paths>) -> Around {
    let nowhere = PathBuf::from("/nonexistent");
    Around {
        config: paths.map(|p| Config::load_or_default(&p.config())).unwrap_or_default(),
        home: paths.map_or_else(|| nowhere.clone(), |p| p.home().to_owned()),
        rv_root: paths.map_or(nowhere, |p| p.root().to_owned()),
        project: call.cwd.as_deref().and_then(project),
    }
}

/// The nearest folder at or above `from` that holds `.git`.
fn project(from: &Path) -> Option<PathBuf> {
    from.ancestors().find(|folder| folder.join(".git").exists()).map(Path::to_owned)
}

fn record(call: &ToolCall, judgement: &Judgement, micros: u64, paths: &Paths) {
    let now = Timestamp::now();
    let id = new_id(now);
    let (kind, what) = match &call.kind {
        CallKind::Shell(text) => ("shell", rv_core::redact::command(text)),
        CallKind::Read(path) => ("read", path.display().to_string()),
        CallKind::Write(paths) | CallKind::WriteText { paths, .. } => {
            let all: Vec<String> = paths.iter().map(|p| p.display().to_string()).collect();
            ("write", all.join(" "))
        }
        CallKind::Other(_) => return,
    };
    let kept = if judgement.stops() { None } else { keep(call, &id, &what, paths) };
    let entry = Entry {
        id,
        at: now,
        host: call.host,
        session: call.session.clone(),
        cwd: call.cwd.clone(),
        event: Event::Judged {
            kind: kind.to_owned(),
            what,
            stopped: judgement.stops(),
            rules: judgement.hits.iter().map(Into::into).collect(),
            unread: judgement.unread.clone(),
            kept,
            micros,
        },
    };
    // A full disk must not stop work, and there is nobody here to tell.
    // `rv doctor` checks that the log can be written.
    let _ = Log::at(paths.log()).add(&entry);
}

/// Keeps a copy of what the command takes away. Its id is the log line's.
fn keep(call: &ToolCall, id: &str, shown: &str, paths: &Paths) -> Option<String> {
    let CallKind::Shell(text) = &call.kind else { return None };
    let start = call.cwd.as_deref()?;
    let reading = rv_shell::read(text, &rv_shell::Limits::default());
    let losses = losses(&reading, start, paths.home());
    if losses.is_empty() {
        return None;
    }
    let keeper = Keeper::at(paths.undo());
    let copy = keeper.keep(id, call.host, shown, &losses, Budget::default()).ok()??;
    Some(copy.id)
}

fn unreadable() -> Stop {
    Stop {
        rule: None,
        severity: Severity::High,
        reason: "rv couldn't read this request, so nothing ran".to_owned(),
        instead: Some(format!("{} doctor", rv_core::paths::COMMAND_NAME)),
        instead_note: Some("finds and fixes it".to_owned()),
        yours_to_run: true,
        excerpt: String::new(),
    }
}

fn send(reply: &Reply) -> ExitCode {
    // An agent that closed its end has stopped waiting for the answer.
    if !reply.stdout.is_empty() {
        let _ = writeln!(std::io::stdout(), "{}", reply.stdout);
    }
    if !reply.stderr.is_empty() {
        let _ = writeln!(std::io::stderr(), "{}", reply.stderr);
    }
    ExitCode::from(reply.exit)
}
