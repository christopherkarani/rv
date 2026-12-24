//! The checks, in order.

use std::collections::BTreeMap;

use rv_core::{
    COMMAND_BYTE_CAP, CallKind, Hit, Judgement, RuleId, Severity, Stop, ToolCall, Verdict,
};
use rv_shell::{Joint, Limits, Reading, Run, Unread};

use crate::packs::{Pack, Rule, Scope, Spent, Text};
use crate::{Around, cuts, data, packs, rules};

/// The answer for one call.
///
/// Runs unless a stop-list rule matches, or the command is too long or too
/// tangled to finish reading. This function does not time itself; the hook
/// calls [`crate::judge_in_time`].
pub fn judge(call: &ToolCall, around: &Around) -> Judgement {
    match &call.kind {
        CallKind::Shell(text) => shell(text, call, around),
        CallKind::Read(path) => files(rules::on_read(path, call, around)),
        CallKind::Write(paths) => {
            files(paths.iter().flat_map(|path| rules::on_write(path, call, around)).collect())
        }
        CallKind::WriteText { paths, text } => files(
            paths
                .iter()
                .flat_map(|path| {
                    let mut found = rules::on_write(path, call, around);
                    found.extend(rules::agent_settings::on_new_text(path, text, call, around));
                    found
                })
                .collect(),
        ),
        CallKind::Other(_) => Judgement::run(),
    }
}

fn files(hits: Vec<Found>) -> Judgement {
    settle(hits, Vec::new())
}

fn shell(text: &str, call: &ToolCall, around: &Around) -> Judgement {
    // 1. Length.
    if text.len() > COMMAND_BYTE_CAP {
        return unfinished("is too long for rv to read", "write it to a file and run the file");
    }
    // 2. Reading. Text that does not parse is still read piece by piece.
    let reading = rv_shell::read(text, &Limits::default());
    if reading.gave_up {
        return unfinished("is too tangled for rv to read", "split it into smaller commands");
    }
    // 3. to 5. Rules.
    match search(text, &reading, call, around) {
        Ok(found) => settle(found, reading.unread),
        Err(Spent) => unfinished("took rv too long to check", "split it into smaller commands"),
    }
}

/// A match, with what the stop card needs.
#[derive(Debug, Clone)]
pub struct Found {
    /// The hit as it is logged.
    pub hit: Hit,
    /// The card's reason.
    pub harm: String,
    /// The card's way out.
    pub instead: Option<String>,
    /// Why that is safer.
    pub instead_note: Option<String>,
    /// Whether a person could sensibly run it.
    pub yours_to_run: bool,
}

impl Found {
    /// A match of a pack rule on one part of the command.
    #[must_use]
    pub fn pack(pack: &Pack, rule: &Rule, part: &str) -> Self {
        Self {
            hit: Hit {
                rule: RuleId::new(pack.id, rule.name),
                severity: rule.severity,
                part: one_line(part),
                let_go: None,
            },
            harm: rule.harm.to_owned(),
            instead: rule.instead.map(str::to_owned),
            instead_note: rule.instead_note.map(str::to_owned),
            // Most rules say nothing here; one says that nobody should.
            yours_to_run: rule.who_acts.is_none_or(|who| who.starts_with("you")),
        }
    }
}

fn search(
    text: &str,
    reading: &Reading,
    call: &ToolCall,
    around: &Around,
) -> Result<Vec<Found>, Spent> {
    let on = || packs::all().iter().filter(|pack| around.config.has_pack(pack.id));
    let weigh = |mut one: Found, run: Option<&Run>| {
        one.hit.let_go = cuts::cut(&one.hit, run, &reading.runs, call, around);
        one
    };
    let mut found: Vec<Found> = Vec::new();
    let mut texts = Joined::default();
    for (at, run) in reading.runs.iter().enumerate() {
        // 3. Rules in code: rv itself, key files, agent settings, Git, homes.
        let by_code = found.len();
        found.extend(rules::on_run(run, call, around).into_iter().map(|one| weigh(one, Some(run))));
        // 4. Pack rules, on the command alone, with quoted data left out.
        if data::asks_for_help(run) {
            continue;
        }
        let line = data::without_data(run);
        let short = data::without_texts(run);
        let part = Text::new(&line);
        let core = short.as_deref().map(Text::new);
        for pack in on() {
            let core = core.as_ref().filter(|_| pack.id.starts_with("core."));
            for rule in pack.search(core.unwrap_or(&part), Scope::Command)? {
                let one = Found::pack(pack, rule, &line);
                // Code may have raised this very rule for this very command.
                let known = found.iter().skip(by_code).any(|other| other.hit.rule == one.hit.rule);
                if !known {
                    found.push(weigh(one, Some(run)));
                }
            }
        }
        // Text that goes into a pipe is no longer just printed.
        let feeds = reading.runs.get(at + 1).is_some_and(|next| next.joint == Joint::Pipe);
        texts.add(run, &if feeds { run.line() } else { short.unwrap_or(line) });
    }
    // Text that did not parse is also looked at as it was written. A rule
    // that a piece of it met already has its answer from there.
    if reading.unread.contains(&Unread::BadSyntax) {
        let written = Text::new(text);
        for pack in on() {
            for rule in pack.search(&written, Scope::Command)? {
                let one = Found::pack(pack, rule, text);
                if !found.iter().any(|other| other.hit.rule == one.hit.rule) {
                    found.push(weigh(one, None));
                }
            }
        }
    }
    // 5. Pack rules that name an operator, on the commands joined together.
    // The same goes for a rule that one command met on its own.
    for joined in texts.finish() {
        let whole = Text::new(&joined);
        for pack in on() {
            for rule in pack.search(&whole, Scope::Joined)? {
                let one = Found::pack(pack, rule, &joined);
                if !found.iter().any(|other| other.hit.rule == one.hit.rule) {
                    found.push(weigh(one, None));
                }
            }
        }
    }
    found.extend(rules::on_runs(&reading.runs));
    found.extend(rules::on_text(text));
    Ok(found)
}

/// Commands joined back together with their operators, one text for each
/// level: the whole command, and each `$(…)` or `sh -c` on its own.
#[derive(Default)]
struct Joined {
    /// The text being built at each depth, and how many commands it holds.
    open: BTreeMap<u8, (String, usize)>,
    done: Vec<String>,
}

impl Joined {
    fn add(&mut self, run: &Run, line: &str) {
        if run.joint == Joint::First {
            self.close(run.depth);
        }
        let (text, count) = self.open.entry(run.depth).or_default();
        text.push_str(run.joint.symbol());
        for wrapper in &run.under {
            text.push_str(wrapper);
            text.push(' ');
        }
        text.push_str(line);
        *count += 1;
    }

    fn close(&mut self, depth: u8) {
        if let Some((text, count)) = self.open.remove(&depth)
            && count > 1
        {
            self.done.push(text);
        }
    }

    fn finish(mut self) -> Vec<String> {
        for depth in self.open.keys().copied().collect::<Vec<_>>() {
            self.close(depth);
        }
        self.done
    }
}

/// Turns the matches into an answer. The worst one is shown; among equals,
/// the first.
fn settle(mut found: Vec<Found>, unread: Vec<Unread>) -> Judgement {
    for one in &mut found {
        if !one.hit.severity.stops() && one.hit.let_go.is_none() {
            one.hit.let_go = Some(rv_core::verdict::Cut::Minor);
        }
    }
    let worst =
        found.iter().filter(|one| one.hit.let_go.is_none()).fold(None::<&Found>, |best, one| {
            match best {
                Some(best) if best.hit.severity >= one.hit.severity => Some(best),
                _ => Some(one),
            }
        });
    let verdict = worst.map_or(Verdict::Run, |one| {
        Verdict::Stop(Box::new(Stop {
            rule: Some(one.hit.rule.clone()),
            severity: one.hit.severity,
            reason: one.harm.clone(),
            instead: one.instead.clone(),
            instead_note: one.instead_note.clone(),
            yours_to_run: one.yours_to_run,
            excerpt: rv_core::redact::command(&one.hit.part),
        }))
    });
    Judgement { verdict, hits: found.into_iter().map(|one| one.hit).collect(), unread }
}

/// The stop for a command the guard could not finish. Running it instead
/// would let a command be padded or knotted until rv gives up.
pub(crate) fn unfinished(reason: &str, instead: &str) -> Judgement {
    Judgement {
        verdict: Verdict::Stop(Box::new(Stop {
            rule: None,
            severity: Severity::High,
            reason: reason.to_owned(),
            instead: Some(instead.to_owned()),
            instead_note: None,
            yours_to_run: true,
            excerpt: String::new(),
        })),
        hits: Vec::new(),
        unread: Vec::new(),
    }
}

fn one_line(text: &str) -> String {
    const MOST: usize = 200;
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.chars().count() <= MOST {
        return flat;
    }
    flat.chars().take(MOST).chain(['…']).collect()
}
