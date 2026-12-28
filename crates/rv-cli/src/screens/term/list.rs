//! A list with one picked line, and what is known of that line in a box beside
//! it in a wide window.

use super::boxes::{Edge, FRAME, boxed};
use super::state::Term;
use super::{BESIDE, WIDE, side};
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

    /// How wide the lines of a list are, when it has a box or not.
    pub(super) const fn list_width(&self, is_boxed: bool) -> usize {
        let w = self.columns.saturating_sub(2);
        let w = if self.is_wide() { w.saturating_sub(BESIDE + 1) } else { w };
        if is_boxed { w.saturating_sub(FRAME) } else { w }
    }

    /// Draws the list to the end of the window, and remembers what is picked.
    /// With a title it stands in a box of its own. Gives how many of its lines
    /// are below the window.
    pub(super) fn list(
        &mut self,
        blocks: &[Block],
        title: Option<(Line, Line)>,
        out: &mut Vec<Line>,
    ) -> usize {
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
        let high = self.rows.saturating_sub(out.len() + 2);
        let is_boxed = title.is_some();
        let room = if is_boxed { high.saturating_sub(2) } else { high };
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

        let shown: Vec<&(usize, &Line)> = all.iter().skip(from).take(room).collect();
        let w = self.list_width(is_boxed);
        let lines: Vec<Line> = match title {
            Some(title) => {
                let body = shown.iter().map(|(_, line)| (*line).clone()).collect();
                boxed(title, body, Default::default(), (w + FRAME, high), Edge::Calm)
            }
            None if self.is_wide() => {
                let lines = shown.iter().map(|(_, line)| (*line).clone().fit(w));
                lines.chain(std::iter::repeat(Line::new().fit(w))).take(high).collect()
            }
            None => shown.iter().map(|(_, line)| (*line).clone()).collect(),
        };
        let is = me.and_then(|me| blocks.get(me)?.is.clone());
        let mut beside = match is.as_ref().filter(|_| self.is_wide()) {
            Some((_, what)) => side::beside(self, what, (BESIDE, high)),
            None => Vec::new(),
        }
        .into_iter();
        // The picked line, also where the box begins a line higher.
        let picked = |number: usize| {
            let number = if is_boxed { number.checked_sub(1)? } else { number };
            shown.get(number).filter(|one| is_me(one))
        };
        for (number, line) in lines.into_iter().enumerate() {
            let line = Line::new().plain(" ").then(line);
            let line = match beside.next() {
                Some(right) => line.plain(" ").then(right),
                None => line,
            };
            out.push(match picked(number) {
                Some(_) if is_boxed => line.picked(2, w + 2),
                Some(_) if self.is_wide() => line.picked(0, w + 1),
                Some(_) => line.picked(0, self.columns),
                None => line,
            });
        }

        let last_shown = shown.last().map(|(at, _)| *at);
        let is_below = |(at, block): &(usize, &Block)| {
            block.is.is_some() && last_shown.is_some_and(|last| *at > last)
        };
        let below = blocks.iter().enumerate().filter(is_below).count();
        self.from.insert(view, from);
        self.keys_of_lines = blocks.iter().filter_map(key).collect();
        self.me = is;
        below
    }
}
