//! The checks, in order.

use rv_core::{COMMAND_BYTE_CAP, CallKind, Deed, Judgement, Stop, ToolCall, Verdict};
use rv_shell::{Limits, Reading, Unread};

use crate::{Around, own_scripts, rules};

/// The answer for one call.
///
/// Runs unless a rule matches, or the command is too long or too tangled to
/// finish reading. This function does not time itself; the hook calls
/// [`crate::judge_in_time`].
pub fn judge(call: &ToolCall, around: &Around) -> Judgement {
    let mut stops = match &call.kind {
        CallKind::Shell(text) => return shell(text, call, around),
        CallKind::Read(path) => rules::on_read(path, call, around),
        CallKind::Write(paths) => {
            paths.iter().flat_map(|path| rules::on_write(path, None, call, around)).collect()
        }
        CallKind::WriteText { paths, text } => {
            paths.iter().flat_map(|path| rules::on_write(path, Some(text), call, around)).collect()
        }
        CallKind::Settings { path, text, commands } => {
            let mut stops = rules::agent_settings::on_new_text(path, text, call, around);
            let judged = commands.iter().map(|command| shell(command, call, around).verdict);
            stops.extend(judged.filter_map(|verdict| match verdict {
                Verdict::Stop(stop) => Some(*stop),
                Verdict::Run => None,
            }));
            stops
        }
        CallKind::Other(_) => Vec::new(),
    };
    let deed = match &call.kind {
        CallKind::Read(_) => Deed::Open,
        CallKind::Write(_) | CallKind::WriteText { .. } => Deed::Change,
        // What settings hold are commands.
        CallKind::Settings { .. } | CallKind::Shell(_) | CallKind::Other(_) => Deed::Run,
    };
    stops.iter_mut().for_each(|stop| stop.deed = deed);
    settle(stops, Vec::new())
}

/// What the guard sees in a command.
pub fn read(text: &str) -> Reading {
    rv_shell::read(text, &LIMITS)
}

const LIMITS: Limits =
    Limits { runs: 2_000, depth: 12, nesting: 100, known: rv_packs::knows, own_run_texts: false };

fn shell(text: &str, call: &ToolCall, around: &Around) -> Judgement {
    // 1. Length.
    if text.len() > COMMAND_BYTE_CAP {
        return unfinished("is too long for rv to read", "write it to a file and run the file");
    }
    // 2. Reading. Text that does not parse is still read piece by piece.
    let mut reading = read(text);
    if own_scripts::run_texts(&reading, text, call, around) {
        reading = rv_shell::read(text, &Limits { own_run_texts: true, ..LIMITS });
    }
    if reading.gave_up {
        return unfinished("is too tangled for rv to read", "split it into smaller commands");
    }
    // 3. Each command on its own, and 4. how they hang together.
    let mut stops = Vec::new();
    for at in 0..reading.runs.len() {
        stops.extend(rules::on_run(at, &reading, call, around));
    }
    stops.extend(rules::on_reading(&reading, text));
    settle(stops, reading.unread)
}

/// Turns the matches into an answer. A command that nobody should run is
/// shown first, and otherwise the first match.
fn settle(stops: Vec<Stop>, unread: Vec<Unread>) -> Judgement {
    let rules = stops.iter().filter_map(|stop| stop.rule.clone()).collect();
    let worst = stops.iter().position(|stop| !stop.yours_to_run).unwrap_or(0);
    let shown = stops.into_iter().nth(worst);
    let verdict = shown.map_or(Verdict::Run, |stop| Verdict::Stop(Box::new(stop)));
    Judgement { verdict, rules, unread }
}

/// The stop for a command the guard could not finish. Running it instead
/// would let a command be padded or knotted until rv gives up.
pub(crate) fn unfinished(reason: &str, instead: &str) -> Judgement {
    let stop = Stop {
        rule: None,
        reason: reason.to_owned(),
        instead: Some(instead.to_owned()),
        instead_note: None,
        yours_to_run: true,
        excerpt: String::new(),
        deed: Deed::Run,
        names: Vec::new(),
    };
    Judgement { verdict: Verdict::Stop(Box::new(stop)), rules: Vec::new(), unread: Vec::new() }
}
