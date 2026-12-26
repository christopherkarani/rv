//! A list with one picked line, and what is known of that line beside it in a
//! wide window.

use super::state::Term;
use super::{SUMMARY, WIDE, side};
use crate::look::Line;

/// What a line is about.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum What {
    Job(String),
    /// A step of a job, by their keys. The last is the part of the story that
    /// is open around it.
    Step(String, String, Option<String>),
    /// A part of a job's story.
    Moment(String, String),
    /// What the agent said at the end.
    End(String),
}

impl What {
    pub(super) fn job(&self) -> &str {
        match self {
            Self::Job(job) | Self::Step(job, ..) | Self::Moment(job, _) | Self::End(job) => job,
        }
    }

    pub(super) fn step(&self) -> Option<&str> {
        if let Self::Step(_, step, _) = self { Some(step) } else { None }
    }

    /// The line that this one is in.
    pub(super) fn opened_by(&self) -> Option<&str> {
        if let Self::Step(.., outer) = self { outer.as_deref() } else { None }
    }
}

/// Lines that belong together: what can be picked, or a heading.
pub(super) struct Block {
    pub(super) is: Option<(String, What)>,
    pub(super) lines: Vec<Line>,
    /// It is picked before the person moves.
    pub(super) is_first: bool,
}

impl Block {
    pub(super) const fn new(key: String, what: What, lines: Vec<Line>) -> Self {
        Self { is: Some((key, what)), lines, is_first: false }
    }

    pub(super) fn plain(line: Line) -> Self {
        Self { is: None, lines: vec![line], is_first: false }
    }
}

impl Term {
    pub(super) const fn is_wide(&self) -> bool {
        self.columns >= WIDE
    }

    /// How wide the lines of a list are.
    pub(super) const fn list_width(&self) -> usize {
        let w = self.columns.saturating_sub(2);
        if self.is_wide() { w.saturating_sub(SUMMARY + 3) } else { w }
    }

    /// Draws the list to the end of the window, and remembers what is picked.
    /// Gives how many of its lines are below the window.
    pub(super) fn list(&mut self, blocks: &[Block], out: &mut Vec<Line>) -> usize {
        let view = self.view();
        let key = |block: &Block| block.is.as_ref().map(|(key, _)| key.clone());
        let chosen = self.picked.get(&view);
        let place = |fits: &dyn Fn(&Block) -> bool| {
            blocks.iter().position(|block| block.is.is_some() && fits(block))
        };
        let me = place(&|block| key(block).as_ref() == chosen)
            .or_else(|| place(&|block| block.is_first))
            .or_else(|| place(&|_| true));

        let all: Vec<(usize, &Line)> = blocks
            .iter()
            .enumerate()
            .flat_map(|(at, block)| block.lines.iter().map(move |line| (at, line)))
            .collect();
        let room = self.rows.saturating_sub(out.len() + 2);
        let mut from = self.from.get(&view).copied().unwrap_or(0);
        let is_me = |(at, _): &(usize, &Line)| Some(*at) == me;
        if let (Some(first), Some(last)) = (all.iter().position(is_me), all.iter().rposition(is_me))
        {
            // The heading above the first one is in sight too.
            if first < from + 1 {
                from = first.saturating_sub(if first > 1 { 2 } else { 1 });
            }
            if last + 2 > from + room {
                from = (last + 2).saturating_sub(room);
            }
        }
        from = from.min(all.len().saturating_sub(room));

        let w = self.list_width();
        let beside = me.and_then(|me| blocks.get(me)?.is.as_ref()).filter(|_| self.is_wide());
        let beside = beside.map(|(_, what)| side::of(self, what, SUMMARY)).unwrap_or_default();
        let mut shown = all.iter().skip(from).take(room);
        let lines = if self.is_wide() { room } else { shown.clone().count() };
        let mut shown_lines = shown.clone();
        for number in 0..lines {
            let next = shown_lines.next();
            let line = Line::new()
                .plain(" ")
                .then(next.map(|(_, line)| (*line).clone()).unwrap_or_default());
            let line = if self.is_wide() {
                let line = line.fit(w + 1).plain(" ").frame("│");
                match beside.get(number) {
                    Some(right) if right.width() > 0 => line.plain(" ").then(right.clone()),
                    _ => line,
                }
            } else {
                line
            };
            let is_picked = next.is_some_and(is_me);
            let ground = if self.is_wide() { w + 2 } else { self.columns };
            out.push(if is_picked { line.picked(ground) } else { line });
        }

        let last_shown = shown.next_back().map(|(at, _)| *at);
        let is_below = |(at, block): &(usize, &Block)| {
            block.is.is_some() && last_shown.is_some_and(|last| *at > last)
        };
        let below = blocks.iter().enumerate().filter(is_below).count();
        self.from.insert(view, from);
        self.keys_of_lines = blocks.iter().filter_map(key).collect();
        self.me = me.and_then(|me| blocks.get(me)?.is.clone());
        below
    }
}
