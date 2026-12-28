//! `rv hook <agent>`: one call in, one answer out.
//!
//! No other process takes part. The order is fixed: read, judge, keep a copy
//! when the command runs and takes something away, write the log, answer.
//! Whatever fails after the judgement fails quietly; the answer stands. Once
//! an hour, after the answer, old copies are thrown away.

mod answer;

use std::ffi::OsStr;
use std::fs::File;
use std::io::{ErrorKind, Read as _};
use std::iter;
use std::os::unix::process::CommandExt as _;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::time::{Duration, Instant, SystemTime};

use jiff::Timestamp;
use rv_core::{CallKind, Config, Deed, Host, Judgement, Paths, Stop, ToolCall, Verdict};
use rv_guard::{Around, DEADLINE, judge_in_time, places, settings_files};
use rv_hooks::heard::{self, Aside};
use rv_hooks::wiring::{commands_in_settings, is_proof};
use rv_hooks::{Request, card, codec};
use rv_log::{Entry, Event, Log, NotKept, new_id};
use rv_undo::{Budget, Folders, Keeper, Loss, Losses, losses, losses_in_scripts};

use self::answer::Answer;
use crate::screens::boxed;
use crate::{analytics, hear, release};

/// More than any agent sends for a command the guard would read. The rest is
/// left unread, the JSON does not parse, and the call is stopped.
const MOST_INPUT: u64 = 16 * 1024 * 1024;

/// What rv starts beside itself, and no agent is called.
const SWEEP: &str = "sweep";
pub(crate) const REPORT: &str = "report";
/// How much of a command the log and the copy show.
const MOST_SHOWN: usize = 8 * 1024;

const BETWEEN_SWEEPS: Duration = Duration::from_secs(60 * 60);

pub(crate) fn answer(host: Option<&OsStr>) -> ExitCode {
    if host.is_some_and(|word| word == SWEEP) {
        // Nobody is there to read a fault. `rv undo` works without a sweep.
        let _ = Paths::installed().and_then(|paths| Keeper::at(paths.undo()).sweep());
        return ExitCode::SUCCESS;
    }
    if host.is_some_and(|word| word == REPORT) {
        let _ = Paths::installed().and_then(|paths| analytics::report(&paths));
        return ExitCode::SUCCESS;
    }
    if host.is_some_and(|word| word == release::LOOK) {
        let _ = Paths::installed().and_then(|paths| release::look(&paths));
        return ExitCode::SUCCESS;
    }
    let Some(host) = host.and_then(OsStr::to_str).and_then(Host::from_word) else {
        // A hook that names no agent rv knows was not written by rv.
        return ExitCode::from(64);
    };
    let codec = codec(host);
    let answer = Answer::begin(codec.stop(&too_slow(), None));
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
        Request::Call(call) => match judged(&call, &input, &|stop| {
            answer.will_be(stop.map_or_else(|| codec.run(), |stop| codec.stop(stop, None)));
        }) {
            Err(stop) => codec.stop(&stop, None),
            Ok(None) => codec.run(),
            Ok(Some(line)) => codec.run_and_tell(&line),
        },
        Request::Settings(call) => match changed(call, &|stop, file| {
            answer.will_be(stop.map_or_else(|| codec.run(), |stop| codec.keep_out(stop, file)));
        }) {
            Some((stop, file)) => codec.keep_out(&stop, &file),
            None => codec.run(),
        },
    };
    let code = answer.is(reply);
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let paths = Paths::installed().ok()?;
        sweep_now_and_then(&paths);
        analytics::now_and_then(&paths)
    }));
    code
}

/// Throws old copies away, at most once an hour. A process of its own does
/// it: the agent waits until this one ends.
fn sweep_now_and_then(paths: &Paths) -> Option<()> {
    // Without this folder there are no copies.
    let marker = paths.undo().join(".swept");
    let swept = marker.metadata().and_then(|m| m.modified()).ok();
    // A time in the future is a clock that was wrong.
    let age = swept.and_then(|at| SystemTime::now().duration_since(at).ok());
    if age.is_some_and(|age| age < BETWEEN_SWEEPS) {
        return None;
    }
    // First the marker: when it cannot be written, not every hook must sweep.
    std::fs::write(&marker, "\n").ok()?;
    beside(SWEEP, paths);
    Some(())
}

/// Starts rv once more, for what nobody waits for.
pub(crate) fn beside(word: &str, paths: &Paths) {
    let mut rv = Command::new(paths.binary());
    rv.args(["hook", word]).process_group(0).current_dir(paths.root());
    let _ = rv.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn();
}

/// Whether a running agent may take up its settings as they are now, however
/// they got there: a copied file shows its text to no other rule. Gives the
/// stop and the file, and tells `known` before.
fn changed(
    mut call: ToolCall,
    known: &dyn Fn(Option<&Stop>, &Path),
) -> Option<(Box<Stop>, PathBuf)> {
    let CallKind::Write(files) = &call.kind else { return None };
    let around = around(&call, Paths::installed().ok().as_ref());
    let path = places::of_file(files.first()?, &call, &around);
    known(Some(&Stop { instead: None, ..too_slow() }), &path);
    let mut text = String::new();
    match File::open(&path) {
        // Nothing is left to take up.
        Err(error) if error.kind() == ErrorKind::NotFound => return None,
        Ok(file) if file.metadata().is_ok_and(|it| it.is_file() && it.len() <= MOST_INPUT) => {
            if file.take(MOST_INPUT).read_to_string(&mut text).is_err() {
                return Some((no_text(), path));
            }
        }
        _ => return Some((no_text(), path)),
    }
    let commands = commands_in_settings(&text);
    call.kind = CallKind::Settings { path: path.clone(), text, commands };
    let stop = judged(&call, &[], &|stop| known(stop, &path)).err()?;
    Some((stop, path))
}

fn no_text() -> Box<Stop> {
    Box::new(Stop { reason: "can't be read by rv".to_owned(), instead: None, ..unreadable() })
}

/// The stop for a call, or the line about what rv kept, when that is worth a
/// word. `input` is what the agent sent. What there is to log and to keep is
/// in place by then. `known` hears of the stop, or that there is none, before
/// that.
fn judged(
    call: &ToolCall,
    input: &[u8],
    known: &dyn Fn(Option<&Stop>),
) -> Result<Option<String>, Box<Stop>> {
    if matches!(call.kind, CallKind::Other(_)) {
        let _ = catch_unwind(AssertUnwindSafe(|| unchecked(call, input)));
        return Ok(None);
    }
    // Without its folder rv still guards: every pack that is always on, for a
    // home folder taken from the binary's own place.
    let paths = Paths::installed().ok();
    let around = around(call, paths.as_ref());
    let start = Instant::now();
    let judgement = judge_in_time(call, &around, DEADLINE);
    let micros = u64::try_from(start.elapsed().as_micros()).unwrap_or(u64::MAX);
    known(match &judgement.verdict {
        Verdict::Stop(stop) => Some(stop),
        Verdict::Run => None,
    });
    let mut kept = None;
    if let Some(paths) = paths.as_ref().filter(|_| !is_proof(call)) {
        // A fault in keeping a copy or writing the log must not lose the
        // answer: without one, the agent runs the command. And what is only for
        // the log must not lose the copy.
        let aside = AssertUnwindSafe(|| heard::aside(call.host, input, !judgement.stops()));
        let aside = catch_unwind(aside).unwrap_or_default();
        // Before the call, whose job this is.
        let _ = catch_unwind(AssertUnwindSafe(|| hear::asked(&aside, call, paths)));
        let recorded =
            catch_unwind(AssertUnwindSafe(|| record(call, &aside, &judgement, micros, paths)));
        // What a box brings home comes back as a whole.
        if !boxed::is_inside(paths) {
            kept = recorded.unwrap_or(None);
        }
    }
    match judgement.verdict {
        Verdict::Stop(stop) => Err(stop),
        Verdict::Run => {
            if let (Host::Claude, CallKind::Shell(command), Some(paths)) =
                (call.host, &call.kind, paths)
            {
                boxed::make_scratch(command, &paths);
            }
            Ok(kept)
        }
    }
}

/// Writes down that a call ran without a judgement, when rv does not know the
/// tool and it may be a shell under a new name. `rv doctor` tells the person.
fn unchecked(call: &ToolCall, input: &[u8]) -> Option<()> {
    let tool = heard::unknown_tool(input)?;
    let paths = Paths::installed().ok()?;
    let now = Timestamp::now();
    let entry = Entry {
        id: new_id(now),
        at: now,
        host: Some(call.host),
        session: call.session.clone(),
        cwd: call.cwd.clone(),
        in_box: boxed::name_of_this(&paths),
        event: Event::Unchecked { tool: rv_core::redact::command(&tool) },
    };
    Log::at(paths.log()).add(&entry).ok()
}

/// What the guard needs to know about this computer.
pub(crate) fn around(call: &ToolCall, paths: Option<&Paths>) -> Around {
    let nowhere = PathBuf::from("/nonexistent");
    let home = paths.map_or_else(|| nowhere.clone(), |p| p.home().to_owned());
    Around {
        config: paths.map(|p| Config::load_or_last(&p.config())).unwrap_or_default(),
        far_databases: far_databases(call, &home),
        home,
        rv_root: paths.map_or(nowhere, |p| p.root().to_owned()),
        project: call.cwd.as_deref().and_then(project),
    }
}

/// Where the settings of the folders that this command works in put their
/// database. Few commands ask, so few files are read.
fn far_databases(call: &ToolCall, home: &Path) -> Vec<(PathBuf, &'static str)> {
    // More is no settings file, and a pipe would never end.
    const MOST: u64 = 1 << 20;
    let read = |file: &Path| {
        let about = std::fs::metadata(file).ok()?;
        let text = (about.is_file() && about.len() <= MOST).then(|| std::fs::read(file))?.ok()?;
        Some(rv_packs::far_databases(&String::from_utf8_lossy(&text)))
    };
    let files = settings_files(call, home).into_iter();
    files
        .filter_map(|(folder, file)| Some((folder, read(&file)?)))
        .flat_map(|(folder, names)| names.into_iter().map(move |name| (folder.clone(), name)))
        .collect()
}

/// The nearest folder at or above `from` that holds `.git`.
pub(crate) fn project(from: &Path) -> Option<PathBuf> {
    from.ancestors().find(|folder| folder.join(".git").exists()).map(Path::to_owned)
}

/// Gives back the line about what it kept, when that is worth a word.
fn record(
    call: &ToolCall,
    aside: &Aside,
    judgement: &Judgement,
    micros: u64,
    paths: &Paths,
) -> Option<String> {
    let now = Timestamp::now();
    let id = new_id(now);
    let (kind, what) = match &call.kind {
        CallKind::Shell(text) => ("shell", shown(text)),
        // A file's name can hold a key too.
        CallKind::Read(path) => ("read", shown(&path.display().to_string())),
        CallKind::Write(paths) | CallKind::WriteText { paths, .. } => {
            let all: Vec<String> = paths.iter().map(|p| p.display().to_string()).collect();
            let deletes = call.takes.replaced.is_empty() && *paths == call.takes.deleted;
            (if deletes { "delete" } else { "write" }, shown(&all.join(" ")))
        }
        // What wrote it stands in the log already.
        CallKind::Settings { path, .. } if judgement.stops() => {
            ("write", shown(&path.display().to_string()))
        }
        CallKind::Settings { .. } | CallKind::Other(_) => return None,
    };
    let (Kept { copy, why_not, to_tell }, stop) = match &judgement.verdict {
        Verdict::Run => {
            let named = if kind == "shell" { what.clone() } else { format!("{kind} {what}") };
            (keep(call, &id, &named, paths), None)
        }
        Verdict::Stop(stop) => (Kept::default(), Some(stop.clone())),
    };
    let changes = if judgement.stops() || aside.written.is_empty() {
        Vec::new()
    } else {
        let changes = || hear::changes(aside, call, &around(call, Some(paths)));
        catch_unwind(AssertUnwindSafe(changes)).unwrap_or_default()
    };
    let entry = Entry {
        id,
        at: now,
        host: Some(call.host),
        session: call.session.clone(),
        cwd: call.cwd.clone(),
        in_box: boxed::name_of_this(paths),
        event: Event::Judged {
            kind: kind.to_owned(),
            what,
            stopped: judgement.stops(),
            stop,
            unread: judgement.unread.clone(),
            kept: copy,
            not_kept: why_not,
            micros,
            call: aside.call.clone(),
            changes,
        },
    };
    // A full disk must not stop work, and there is nobody here to tell.
    // `rv doctor` checks that the log can be written.
    let _ = Log::at(paths.log()).add(&entry);
    to_tell
}

/// The text without credentials, and without the end when it is long. The cut
/// is between two words, so that no half of a key is left, which redaction
/// would not know.
pub(crate) fn shown(text: &str) -> String {
    let Some(start) = text.get(..text.floor_char_boundary(MOST_SHOWN)).filter(|s| *s != text)
    else {
        return rv_core::redact::command(text);
    };
    let start = start.rsplit_once(char::is_whitespace).map_or("", |(start, _)| start);
    let more = (text.len() - start.len()).div_ceil(1024);
    format!("{} … and {more} KB more", rv_core::redact::command(start))
}

/// What became of the copy for a call.
#[derive(Default)]
struct Kept {
    /// Its id.
    copy: Option<String>,
    /// Why there is none when the call deletes something, so that nobody
    /// counts on `rv undo` for it.
    why_not: Option<NotKept>,
    /// The line for the person when the call deletes files that no tool makes
    /// again.
    to_tell: Option<String>,
}

/// Keeps a copy of what the call takes away. Its id is the log line's.
fn keep(call: &ToolCall, id: &str, shown: &str, paths: &Paths) -> Kept {
    let mut keeper = Keeper::at(paths.undo()).with_home(paths.home());
    if let Some(start) = &call.cwd {
        keeper = keeper.started_in(start);
    }
    let losses = match (&call.kind, call.cwd.as_deref()) {
        (CallKind::Shell(text), Some(start)) => {
            let project = project(start);
            let known = Folders { start, home: paths.home(), project: project.as_deref() };
            let reading = rv_guard::read(text);
            losses(&reading, &known).and(losses_in_scripts(&reading, &known, &rv_guard::read))
        }
        (CallKind::Write(_) | CallKind::WriteText { .. }, _) if !call.takes.is_empty() => {
            let around = around(call, Some(paths));
            let place = |path: &PathBuf| places::of_file(path, call, &around);
            let gone = Loss::Exactly(call.takes.deleted.iter().map(place).collect());
            let written = call.takes.replaced.iter().map(place);
            let written = written.map(|at| Loss::Onto { at, from: Vec::new(), moves: false });
            Losses::from(iter::once(gone).chain(written).collect::<Vec<_>>())
        }
        // Without a folder no relative name can be told.
        _ => return Kept::default(),
    };
    match keeper.keep(id, call.host, shown, &losses, Budget::default()) {
        // Without the project in it, the copy itself says what else had no name.
        Ok(Some(copy)) => {
            if copy.is_in_case() {
                // Each is as large as a project where files can't be cloned.
                beside(SWEEP, paths);
            }
            let is_unsure = losses.has_unnamed() && copy.is_in_case();
            // One in case says nothing about what the command deletes.
            let tells = !copy.is_in_case() && losses.named.iter().any(Loss::deletes);
            // A name can hold a key.
            let lost = copy.lost.as_deref().map(rv_core::redact::command);
            let files = copy.worth_telling();
            Kept {
                to_tell: (tells && (files > 0 || lost.is_some()))
                    .then(|| card::kept(files, lost.as_deref())),
                copy: Some(copy.id),
                why_not: is_unsure.then_some(NotKept::Elsewhere),
            }
        }
        Ok(None) => {
            Kept { why_not: losses.has_unnamed().then_some(NotKept::Unnamed), ..Kept::default() }
        }
        Err(_) => Kept { why_not: Some(NotKept::Failed), ..Kept::default() },
    }
}

fn unreadable() -> Stop {
    Stop {
        rule: None,
        reason: "rv couldn't read this request, so nothing ran".to_owned(),
        instead: Some(format!("{} doctor", rv_core::paths::COMMAND_NAME)),
        instead_note: Some("finds and fixes it".to_owned()),
        yours_to_run: true,
        excerpt: String::new(),
        deed: Deed::Run,
        names: Vec::new(),
    }
}

/// Something holds rv up before it knows more: a request without an end, or one
/// that takes long to read.
fn too_slow() -> Stop {
    Stop {
        reason: "took rv too long to check".to_owned(),
        instead: Some("split it into smaller parts".to_owned()),
        instead_note: None,
        ..unreadable()
    }
}
