//! The parts of a program in another language, and which brackets belong
//! together.

use std::ops::Deref;

use rv_shell::{Piece, pieces};

/// A part of the program, from its first piece to its last.
pub(super) type Span = (usize, usize);

pub(super) struct Parts {
    pieces: Vec<Piece>,
    /// For each piece, the bracket around it, and for one that closes, the one
    /// that it closes.
    opened: Vec<Option<usize>>,
    /// For each bracket that opens, the one that closes it.
    closed: Vec<Option<usize>>,
}

impl Deref for Parts {
    type Target = [Piece];

    fn deref(&self) -> &[Piece] {
        &self.pieces
    }
}

impl Parts {
    /// `None` for a language that rv does not know.
    pub(super) fn read(program: &str, code: &str) -> Option<Self> {
        let pieces = pieces(program, code)?;
        let mut open: Vec<usize> = Vec::new();
        let mut opened = Vec::with_capacity(pieces.len());
        let mut closed = vec![None; pieces.len()];
        for (at, piece) in pieces.iter().enumerate() {
            opened.push(open.last().copied());
            match piece {
                Piece::Mark('(' | '[' | '{') => open.push(at),
                Piece::Mark(')' | ']' | '}') => {
                    let entry = open.pop().and_then(|open| closed.get_mut(open));
                    entry.into_iter().for_each(|entry| *entry = Some(at));
                }
                _ => {}
            }
        }
        Some(Self { pieces, opened, closed })
    }

    /// The programs in a string that is filled in: `{name}`,
    /// `{open(name).read()}`.
    pub(super) fn inside(program: &str, text: &str) -> impl Iterator<Item = Self> {
        let parts = text.split('{').skip(1).filter_map(|part| part.split_once('}'));
        parts.filter_map(move |(part, _)| Self::read(program, part))
    }

    pub(super) fn mark(&self, at: usize) -> Option<char> {
        if let Some(Piece::Mark(mark)) = self.get(at) { Some(*mark) } else { None }
    }

    pub(super) fn name(&self, at: usize) -> Option<&str> {
        if let Some(Piece::Name(name)) = self.get(at) { Some(name) } else { None }
    }

    /// The bracket around a piece, or the one that it closes.
    pub(super) fn opened(&self, at: usize) -> Option<usize> {
        self.opened.get(at).copied().flatten()
    }

    /// The end of a bracket, or of the program.
    pub(super) fn closed(&self, open: usize) -> usize {
        self.closed.get(open).copied().flatten().unwrap_or(self.len())
    }

    /// The pieces between two places that stand in no bracket of their own.
    pub(super) fn top(&self, from: usize, to: usize) -> impl Iterator<Item = usize> {
        let mut depth = 0_usize;
        (from..to).filter(move |at| {
            match self.mark(*at) {
                Some('(' | '[' | '{') => depth += 1,
                Some(')' | ']' | '}') => depth = depth.saturating_sub(1),
                _ => {}
            }
            depth == 0
        })
    }

    /// Where the statement starts that a piece is in.
    pub(super) fn start_of_line(&self, at: usize) -> usize {
        let around = self.opened(at);
        let end = (0..at).rev().find(|before| {
            Some(*before) == around
                || self.opened(*before) == around && matches!(self.mark(*before), Some('\n' | ';'))
        });
        end.map_or(0, |end| end + 1)
    }
}
