//! What the screens have in common: the header, a step, a heading, the word
//! at the bottom.

use super::state::{Act, Bound, Deed, STAYS, Tab, Term};
use super::world::{Did, Run, Step, files};
use super::{SMALL, WIDE, log, now, page, sheet};
use crate::look::{Line, Mark, Tone, clock, count, cut, pad, width};

impl Term {
    /// The whole window, a line for each row.
    pub(super) fn draw(&mut self, columns: usize, rows: usize) -> Vec<Line> {
        (self.columns, self.rows) = (columns, rows);
        let mut out = self.header();
        let mut below = None;
        self.keys = match (&self.page, self.tab) {
            (Some(key), _) if self.world.run(key).is_some() => {
                let key = key.clone();
                page::draw(self, &key, &mut out)
            }
            (_, Tab::Log) => {
                let (keys, more) = log::draw(self, &mut out);
                below = (more > 0).then_some(more);
                keys
            }
            _ => now::draw(self, &mut out),
        };
        out.resize(rows.saturating_sub(2), Line::new());
        self.toast = self.toast.take().filter(|toast| toast.at.elapsed() < STAYS);
        out.push(match (&self.toast, below) {
            (Some(toast), _) if toast.is_good => {
                let line = Line::new().plain(" ").mark(Mark::Done).plain(" ");
                line.shimmer(toast.at.elapsed(), &toast.says).plain("  ").grey(&toast.note)
            }
            (Some(toast), _) => {
                let line = Line::new().plain(" ").mark(Mark::Partly).plain(" ").plain(&toast.says);
                line.plain("  ").grey(&toast.note)
            }
            (None, Some(more)) => {
                Line::new().plain(" ").grey(&format!("{} ↓", count(more, "more", "more")))
            }
            _ => Line::new(),
        });
        if self.sheet.is_some() {
            sheet::draw(self, &mut out);
        }
        out.push(self.key_bar());
        out.into_iter().map(|line| line.cut(columns)).collect()
    }

    fn header(&self) -> Vec<Line> {
        let w = self.columns.saturating_sub(2);
        let tone = if self.world.needs.is_some() { Tone::Amber } else { Tone::Green };
        let mut line = Line::new().plain(" ").head(tone).plain(" ").bold("rv term").plain("   ");
        let mut under = Line::new().frame(&"─".repeat(line.width()));
        for (tab, name) in [(Tab::Now, "Now"), (Tab::Log, "Log")] {
            if self.tab == tab {
                line = line.bold(name);
                under = under.plain(&"━".repeat(name.len()));
            } else {
                line = line.grey(name);
                under = under.frame(&"─".repeat(name.len()));
            }
            line = line.plain("   ");
            under = under.frame("───");
        }
        let run = self.page.as_ref().and_then(|key| self.world.run(key));
        if let Some(run) = run {
            line = line.plain(" ").bold(&run.who).plain(" ").plain(&run.place);
            if self.columns >= SMALL {
                line = line.plain(" ").grey(&match run.ended {
                    None if run.in_box => format!("in a box · {}", self.world.took(run)),
                    None => self.world.took(run),
                    Some(end) => format!("until {}", clock(end)),
                });
            }
        }
        let is_narrow = self.columns < SMALL || run.is_some() && self.columns < 100;
        let mut says = Line::new();
        if !is_narrow {
            let tally = self.world.tally();
            let number = |number| count(number, "", "");
            says = says
                .grey(&format!("{} ran ·", number(tally.ran)))
                .plain(" ")
                .red(&format!("{} stopped", number(tally.stopped)))
                .grey(" · ")
                .blue(&format!("{} can come back", number(tally.back)));
        }
        let rest = self.columns.saturating_sub(under.width());
        vec![line.beside(says, w + 1), under.frame(&"─".repeat(rest))]
    }

    /// A step in a card or on a page, so many times. `is_old` when newer ones
    /// follow.
    pub(super) fn step_line(
        &self,
        step: &Step,
        times: usize,
        w: usize,
        has_hour: bool,
        is_old: bool,
    ) -> Line {
        let is_small = w < SMALL;
        let is_slim = step.is_stop() && is_small;
        let back = step.can_come_back();
        let right = if step.is_stop() {
            if is_small { Line::new() } else { Line::new().red("stopped") }
        } else if step.is_undone() {
            Line::new().grey("put back")
        } else if back {
            let says = if w > SMALL { "can come back" } else { "" };
            let much = if step.did == Did::Home { "" } else { step.much() };
            let is_both = !says.is_empty() && !much.is_empty();
            Line::new().blue(&format!("{much}{}{says}", if is_both { " " } else { "" }))
        } else if step.no_copy.is_some() {
            Line::new().tone(Tone::Amber, "no copy")
        } else if has_hour {
            Line::new()
        } else {
            Line::new().grey(&self.world.age(step.at))
        };
        let mut line = Line::new();
        if has_hour {
            line = line.grey(&clock(step.at)).plain("  ");
        }
        line = line.mark(mark(step)).plain(" ");
        if !is_slim {
            let verb = if step.is_stop() { "" } else { step.did.verb() };
            line = line.grey(&pad(verb, 6));
        }
        let again = if times > 1 { format!(" ×{times}") } else { String::new() };
        let taken =
            line.width() + width(&again) + right.width() + 1 + usize::from(right.width() > 0);
        let what = cut(step.brief(), w.saturating_sub(taken));
        let since = self.since(step).filter(|since| since.as_millis() < 1500);
        let stands_out = step.is_stop() || back || step.no_copy.is_some();
        let is_quiet = is_old && !stands_out && since.is_none();
        line = if is_quiet { line.grey(&what) } else { line.new_since(since, &what) };
        line.grey(&again).beside(right, w)
    }

    /// `c copy safer`, on a stop with a safer command.
    pub(super) fn copy_key(step: Option<&Step>) -> Option<Bound> {
        let safer = &step?.stop.as_ref()?.safer;
        let copies = Act::Do(Deed::Copy(safer.clone()));
        (!safer.is_empty()).then(|| ("c", "copy safer".to_owned(), copies))
    }

    pub(super) const fn is_wide(&self) -> bool {
        self.columns >= WIDE
    }
}

pub(super) fn mark(step: &Step) -> Mark {
    if step.is_stop() {
        Mark::Stopped
    } else if step.can_come_back() {
        Mark::Kept
    } else if step.no_copy.is_some() {
        Mark::Partly
    } else {
        Mark::Nothing
    }
}

/// `Earlier today ─────── 2 stopped`
pub(super) fn heading(title: &str, right: Line, w: usize) -> Line {
    let taken = width(title) + 1 + if right.width() > 0 { right.width() + 1 } else { 0 };
    let line = Line::new().bold(title).plain(" ");
    let line = line.frame(&"─".repeat(w.saturating_sub(taken).max(1)));
    if right.width() > 0 { line.plain(" ").then(right) } else { line }
}

/// `+41 −6`
pub(super) fn lines_of(added: usize, removed: usize) -> Line {
    let mut line = Line::new();
    if added + removed > 0 {
        line = line.green(&format!("+{added}"));
    }
    if removed > 0 {
        line = line.plain(" ").red(&format!("−{removed}"));
    }
    line
}

/// `2 files changed`
pub(super) fn files_of(run: &Run) -> String {
    match run.files.len() {
        0 => "no changes yet".to_owned(),
        many => format!("{} changed", files(many)),
    }
}

/// The text in lines that are not wider.
pub(super) fn wrap(text: &str, w: usize) -> Vec<String> {
    let mut lines = vec![String::new()];
    for word in text.split(' ').filter(|word| !word.is_empty()) {
        let mut word = word;
        loop {
            let Some(line) = lines.last_mut() else { return lines };
            let taken = width(line) + usize::from(!line.is_empty());
            if taken + width(word) <= w {
                if !line.is_empty() {
                    line.push(' ');
                }
                line.push_str(word);
                break;
            }
            if !line.is_empty() {
                lines.push(String::new());
                continue;
            }
            // A word that is wider than the line is cut into pieces.
            let mut end = word.len();
            while end > 0 && width(word.get(..end).unwrap_or("")) > w {
                end = word.floor_char_boundary(end - 1);
            }
            let (piece, rest) = word.split_at(end.max(word.ceil_char_boundary(1)));
            line.push_str(piece);
            word = rest;
            if word.is_empty() {
                break;
            }
            lines.push(String::new());
        }
    }
    lines
}

/// A list at the left and what is known of the picked line at the right.
pub(super) fn side_by_side(left: Line, right: Option<Line>, w: usize) -> Line {
    let is_picked = left.is_picked();
    let line = left.fit(w).plain(" ").frame("│");
    let line = match right {
        Some(right) if right.width() > 0 => line.plain(" ").then(right),
        _ => line,
    };
    if is_picked { line.picked(w + 1) } else { line }
}
