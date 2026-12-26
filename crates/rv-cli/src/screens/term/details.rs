//! What there is to know about one step or one line of the log: beside the
//! list in a wide window, and under the line in a small one.

use super::draw::{lines_of, mark, wrap};
use super::log::{Group, Row, What};
use super::page::{hour, short};
use super::state::Term;
use super::world::{Did, Run, Step};
use crate::look::{Line, Mark, Tone, count, cut, pad};

/// Beside the log.
pub(super) fn of_row(term: &Term, row: &Row, w: usize) -> Vec<Line> {
    let Some(run) = term.world.runs.get(row.run) else { return Vec::new() };
    match &row.what {
        What::Quiet(group) => of_group(term, run, row, group, w),
        What::Step(at, times) => {
            let Some(step) = run.steps.get(*at) else { return Vec::new() };
            if step.is_loud() || *times == 1 {
                return beside(term, run, step, w, false);
            }
            again(term, run, step, *times, w)
        }
    }
}

/// About the same quiet step a few times.
pub(super) fn again(term: &Term, run: &Run, step: &Step, times: usize, w: usize) -> Vec<Line> {
    let says = format!("{} {times} times", title(step.did));
    let mut out = vec![top(term, Line::new().bold(&says), step, w), Line::new()];
    out.extend(bold(&step.what, w));
    out.extend([Line::new(), place(term, run)]);
    out
}

fn of_group(term: &Term, run: &Run, row: &Row, group: &Group, w: usize) -> Vec<Line> {
    const MOST: usize = 14;
    // Too many to name each: what it wrote and ran, and how much it read.
    let short = (group.items.len() > MOST)
        .then(|| Group { items: short(group.items.clone()), ..Group::default() });
    let shown = short.as_ref().unwrap_or(group);
    let when = Line::new().grey(&term.world.when(row.at));
    let says = Line::new().bold(&count(group.many, "quiet step", "quiet steps"));
    let mut out = vec![says.beside(when, w), Line::new()];
    out.extend(whole(shown).into_iter().take(MOST));
    if shown.items.len() > MOST {
        out.push(Line::new().grey(&format!("{} more", shown.items.len() - MOST)));
    }
    out.extend([Line::new(), Line::new().grey("Nothing rv had to stop or keep.")]);
    out.extend([Line::new(), place(term, run)]);
    out
}

/// Each quiet step of a group once.
pub(super) fn whole(group: &Group) -> Vec<Line> {
    let line = |(did, what, times): &(Did, String, usize)| {
        let line = Line::new().grey(&pad(did.verb(), 6)).plain(what);
        if *times > 1 { line.plain(" ").grey(&format!("×{times}")) } else { line }
    };
    group.items.iter().map(line).collect()
}

/// About one step. `is_alone` when the other steps stand beside it anyway.
pub(super) fn beside(term: &Term, run: &Run, step: &Step, w: usize, is_alone: bool) -> Vec<Line> {
    let mut out = vec![top(term, verdict(step), step, w), Line::new()];
    let grey = |text: &str| Line::new().grey(text);
    if step.did == Did::Home {
        out.extend(bold(&format!("{}, into {}", step.much_or_what(), run.place), w));
    } else {
        out.extend(bold(&step.what, w));
    }
    if let Some(stop) = &step.stop {
        out.push(Line::new());
        out.extend(harm(&stop.harm, w));
        if !stop.safer.is_empty() {
            out.extend([Line::new(), grey("Safer")]);
            out.extend(wrap(&stop.safer, w).iter().map(|line| Line::new().blue(line)));
            if !stop.note.is_empty() {
                out.extend(wrap(&stop.note, w).iter().map(|line| grey(line)));
            }
        }
    } else if let Some(back) = &step.back {
        out.push(Line::new());
        if back.undone {
            let again = if step.did == Did::Home { "brings it in" } else { "takes it away" };
            out.push(grey(&format!("u {again} again.")));
        } else {
            let will = if step.did == Did::Home {
                format!("{} can go back", back.much)
            } else {
                back.will.clone()
            };
            let line = wrap(&will, w.saturating_sub(2));
            for (at, line) in line.iter().enumerate() {
                let ahead = Line::new();
                let ahead = if at == 0 { ahead.mark(Mark::Kept) } else { ahead.plain(" ") };
                out.push(ahead.plain(" ").blue(line));
            }
            out.extend(changed_since(term, &back.copy, w));
            out.extend(missing(&back.missing, w));
        }
    } else if step.did == Did::Used {
        out.push(Line::new());
        out.extend(wrap(stand_in(run), w).iter().map(|line| grey(line)));
    } else if let Some(why) = step.no_copy {
        out.push(Line::new());
        out.extend(missing(why, w));
    }
    if step.did == Did::Home {
        out.push(Line::new());
        out.extend(files(run, w, 12));
    } else {
        around(run, step, w, is_alone, &mut out);
    }
    out.extend([Line::new(), place(term, run)]);
    if let Some(stop) = step.stop.as_ref().filter(|stop| !stop.rule.is_empty()) {
        let took = match stop.micros {
            0 => String::new(),
            micros => format!(" · checked in {} ms", micros.div_ceil(1000)),
        };
        out.push(grey(&cut(&format!("{}{took}", stop.rule), w)));
    }
    out
}

const ONLY_THE_BOX_KNOWS: &str = "rv in the box stopped it. The words alone do not say why.";

/// Who had only a stand-in. Not every key is used from a box.
const fn stand_in(run: &Run) -> &'static str {
    if run.in_box {
        "The box holds only a stand-in. rv put the real key in on the way out."
    } else {
        "The program had only a stand-in. rv put the real key in on the way out."
    }
}

/// What the agent did before and after.
fn around(run: &Run, step: &Step, w: usize, is_alone: bool, out: &mut Vec<Line>) {
    let safer = run.took_the_safer(step);
    let is_safer = |one: &Step| safer.is_some_and(|safer| safer.id == one.id);
    if is_alone {
        if safer.is_some() {
            let line = Line::new().mark(Mark::Done).plain(" ");
            out.extend([Line::new(), line.plain(&format!("{} did that next.", run.who))]);
        }
        return;
    }
    let at = run.steps.iter().position(|one| one.id == step.id).unwrap_or(0);
    let first = at.saturating_sub(2);
    let steps: Vec<&Step> = run.steps.iter().skip(first).take(at + 4 - first).collect();
    if steps.len() < 2 {
        return;
    }
    out.extend([Line::new(), Line::new().grey(&format!("What {} did around it", run.who))]);
    for one in steps {
        let mark = if is_safer(one) { Mark::Done } else { mark(one) };
        let line = Line::new().mark(mark).plain(" ").grey(&hour(one)).plain(" ");
        let what = cut(one.brief(), w.saturating_sub(9));
        out.push(if one.id == step.id {
            line.bold(&what)
        } else if is_safer(one) {
            line.plain(&what)
        } else {
            line.grey(&what)
        });
    }
    if safer.is_some() {
        out.push(Line::new().green(&format!("{} took the safer way.", run.who)));
    }
}

/// The same facts in a small window, opened under the line.
pub(super) fn opened(term: &Term, run: &Run, step: &Step, w: usize) -> Vec<Line> {
    let mut out = Vec::new();
    let bar = || Line::new().bar(Tone::Red);
    if let Some(stop) = &step.stop {
        out.extend(harm(&stop.harm, w));
        if !stop.safer.is_empty() {
            let safer = cut(&stop.safer, w.saturating_sub(10));
            out.push(bar().plain(" ").grey("Safer").plain("  ").blue(&safer));
            if !stop.note.is_empty() {
                let note = wrap(&stop.note, w.saturating_sub(9));
                out.extend(note.iter().map(|line| bar().plain("        ").grey(line)));
            }
        }
        if let Some(safer) = run.took_the_safer(step) {
            let line = Line::new().mark(Mark::Done).plain(" ");
            out.push(line.plain(&format!("{} did that next, at {}.", run.who, hour(safer))));
        }
        let place = place_word(term, run);
        let rule = if stop.rule.is_empty() { String::new() } else { format!(" · {}", stop.rule) };
        out.push(Line::new().grey(&cut(&format!("{place}{rule}"), w)));
        return out;
    }
    if step.did == Did::Home {
        out.extend(files(run, w.min(44), 6));
        if let Some(back) = step.back.as_ref().filter(|back| !back.undone) {
            out.extend(changed_since(term, &back.copy, w));
            out.extend(missing(&back.missing, w));
        }
        return out;
    }
    let says = match (&step.back, step.no_copy, step.did) {
        (Some(back), ..) => format!("It ran. rv kept {} first.", back.much),
        (_, Some(why), _) => why.to_owned(),
        (.., Did::Used) => stand_in(run).to_owned(),
        _ => "Nothing in it is on the list of what rv stops.".to_owned(),
    };
    out.extend(wrap(&says, w.saturating_sub(2)).iter().map(|line| Line::new().grey(line)));
    out
}

fn harm(harm: &str, w: usize) -> Vec<Line> {
    let harm = if harm.is_empty() { ONLY_THE_BOX_KNOWS } else { harm };
    let lines = wrap(harm, w.saturating_sub(2));
    lines.iter().map(|line| Line::new().bar(Tone::Red).plain(" ").plain(line)).collect()
}

/// `▌ src/api.ts was changed after this.`
fn changed_since(term: &Term, copy: &str, w: usize) -> Vec<Line> {
    let since = term.world.since.get(copy);
    since.map(|since| missing(&format!("{} this.", since.says), w)).unwrap_or_default()
}

pub(super) fn missing(text: &str, w: usize) -> Vec<Line> {
    if text.is_empty() {
        return Vec::new();
    }
    let lines = wrap(text, w.saturating_sub(2));
    lines.iter().map(|line| Line::new().bar(Tone::Amber).plain(" ").plain(line)).collect()
}

fn files(run: &Run, w: usize, most: usize) -> Vec<Line> {
    let line = |file: &super::world::Changed| {
        let name = Line::new().plain(&cut(&file.path, w.saturating_sub(12)));
        name.beside(lines_of(file.added, file.removed), w)
    };
    let mut lines: Vec<Line> = run.files.iter().take(most).map(line).collect();
    if run.files.len() > most {
        lines.push(Line::new().grey(&format!("{} more", run.files.len() - most)));
    }
    lines
}

fn top(term: &Term, line: Line, step: &Step, w: usize) -> Line {
    line.beside(Line::new().grey(&term.world.when(step.at)), w)
}

fn bold(text: &str, w: usize) -> Vec<Line> {
    /// A command can be as long as a page.
    const MOST: usize = 6;
    let mut lines = wrap(text, w);
    if lines.len() > MOST {
        lines.truncate(MOST);
        if let Some(last) = lines.last_mut() {
            *last = cut(&format!("{last} …"), w);
        }
    }
    lines.iter().map(|line| Line::new().bold(line)).collect()
}

fn verdict(step: &Step) -> Line {
    let line = Line::new();
    if step.is_stop() {
        return line.pill(Some(Tone::Red), "STOPPED");
    }
    if step.is_undone() {
        return line.bold("Put back");
    }
    match step.did {
        Did::Home => line.pill(Some(Tone::Green), "CAME HOME"),
        Did::Used => line.bold("Key used"),
        _ if step.back.is_some() => line.pill(Some(Tone::Green), "RAN"),
        did => line.bold(title(did)),
    }
}

const fn title(did: Did) -> &'static str {
    match did {
        Did::Ran | Did::Home => "Ran",
        Did::Read => "Read",
        Did::Wrote => "Wrote",
        Did::Removed => "Removed",
        Did::Called | Did::Used => "Used",
    }
}

fn place(term: &Term, run: &Run) -> Line {
    let place = place_word(term, run);
    let place = if run.in_box { "in a box".to_owned() } else { place.to_lowercase_first() };
    Line::new().grey(&format!("{} · {} · {place}", run.who, run.place))
}

fn place_word(term: &Term, run: &Run) -> String {
    if run.in_box { "In a box".to_owned() } else { format!("On your {}", term.computer) }
}

trait LowercaseFirst {
    fn to_lowercase_first(&self) -> String;
}

impl LowercaseFirst for String {
    fn to_lowercase_first(&self) -> String {
        crate::look::lower(self)
    }
}

impl Step {
    /// `8 files`, also when there is no copy of what stood there before.
    fn much_or_what(&self) -> String {
        match self.much() {
            "" => self.what.trim_end_matches(" came home").to_owned(),
            much => much.to_owned(),
        }
    }
}
