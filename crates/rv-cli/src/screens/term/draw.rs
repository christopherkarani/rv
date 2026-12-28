//! What the screens have in common: the header, a heading, the word at the
//! bottom.

use super::state::{STAYS, Tab, Term, View};
use super::{SMALL, log, now, page, sheet};
use crate::look::{Line, Mark, Tone, count, width};

impl Term {
    /// The whole window, a line for each row.
    pub(super) fn draw(&mut self, columns: usize, rows: usize) -> Vec<Line> {
        (self.columns, self.rows) = (columns, rows);
        let mut out = self.header();
        let (keys, below) = match self.view() {
            View::Page | View::Answer => page::draw(self, &mut out),
            View::Log => log::draw(self, &mut out),
            View::Now => now::draw(self, &mut out),
        };
        self.keys = keys;
        let below = (below > 0 && self.sheet.is_none()).then_some(below);
        out.resize(rows.saturating_sub(2), Line::new());
        self.toast = self.toast.take().filter(|toast| toast.at.elapsed() < STAYS);
        out.push(match (&self.toast, below) {
            (Some(toast), _) if toast.is_good => {
                let line = Line::new().plain(" ").mark(Mark::Done).plain(" ");
                line.shimmer(toast.at.elapsed(), &toast.says).plain("  ").grey(&toast.note)
            }
            (Some(toast), _) if toast.is_plain => Line::new().plain(" ").grey(&toast.says),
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
        let needs = self.world.needs.is_some()
            || self.world.jobs.iter().any(|job| self.needs_person(job) && self.is_near(job));
        let tone = if needs { Tone::Amber } else { Tone::Green };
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
        let job = self.page.as_ref().and_then(|key| self.world.job(key));
        if let Some(job) = job.filter(|_| self.columns >= SMALL) {
            line = line.grey(&format!("{} {}", job.who, job.place));
        }
        let is_narrow = self.columns < SMALL || job.is_some() && self.columns < 100;
        let mut says = Line::new();
        if !is_narrow {
            let tally = self.world.tally();
            let number = |number| count(number, "", "");
            says = says
                .grey(&format!("{} ran ·", number(tally.ran)))
                .plain(" ")
                .red(&format!("{} stopped", number(tally.stopped)))
                .grey(" · ")
                .blue(&format!("{} can come back", tally.much()));
        }
        let open = self.world.open_boxes().len();
        if open > 0 && !is_narrow {
            let boxes = Line::new().grey(&format!("{} open · ", count(open, "box", "boxes")));
            // First in the row, when there is room.
            if line.width() + boxes.width() + says.width() + 2 <= w {
                says = boxes.then(says);
            }
        }
        let rest = self.columns.saturating_sub(under.width());
        vec![line.beside(says, w + 1), under.frame(&"─".repeat(rest))]
    }
}

/// `Yesterday ─────── 2 jobs`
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

/// The text in lines that are not wider.
pub(super) fn wrap(text: &str, w: usize) -> Vec<String> {
    text.split('\n').flat_map(|line| wrap_line(line, w)).collect()
}

fn wrap_line(text: &str, w: usize) -> Vec<String> {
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
