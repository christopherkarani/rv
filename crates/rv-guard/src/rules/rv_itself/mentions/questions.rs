//! What a program does with the file that a question is about.
//!
//! `if f == ".env": print(open(f).read())` finds a file by its name and opens
//! it. `if f == ".env": continue` leaves the same file out.

use super::super::parts::Span;
use super::{Code, MAKES, PASSES};

/// How many statements a branch may have before it leaves.
const FEW: usize = 4;
/// How far a branch is read to see whether it leaves.
const NEAR: usize = 80;

/// Calls that say yes, no or where for what they are given.
pub(super) const QUESTIONS: [&str; 20] = [
    "startswith",
    "endswith",
    "startsWith",
    "endsWith",
    "start_with?",
    "end_with?",
    "include?",
    "includes",
    "indexOf",
    "index",
    "has",
    "count",
    "match",
    "search",
    "fullmatch",
    "findall",
    "test",
    "equal",
    "fnmatch",
    "fnmatchcase",
];
/// Calls that give back what a question picks.
const PICKS: [&str; 8] =
    ["filter", "find", "findLast", "grep", "select", "detect", "find_all", "partition"];
/// With these a branch leaves without the file. After `break` the program
/// goes on with it.
const LEAVES: [&str; 7] = ["continue", "next", "return", "pass", "exit", "raise", "throw"];
/// Where a question starts or ends.
const BORDERS: [&str; 20] = [
    "if", "elif", "else", "while", "unless", "and", "or", "not", "return", "for", "then", "do",
    "assert", "const", "let", "var", "yield", "lambda", "when", "case",
];
/// Names that stand for no file.
const NO_FILE: [&str; 26] = [
    "in",
    "is",
    "of",
    "not",
    "await",
    "new",
    "typeof",
    "True",
    "False",
    "None",
    "true",
    "false",
    "null",
    "undefined",
    "nil",
    "self",
    "this",
    "os",
    "re",
    "fs",
    "path",
    "Path",
    "File",
    "process",
    "sys",
    "fnmatch",
];

/// What the answer to a question decides.
enum Then {
    /// Whether the statements from here on run.
    Runs(usize),
    /// Whether the program goes on to the next file.
    Leaves,
    /// Which files a call gives back. From its first piece to its last.
    Picks(Span),
    /// Something else, or which file is kept: `[f for f in files if …]`.
    Else,
}

impl Code<'_> {
    /// Whether a question about the names in `text` leads the program to no
    /// file. `question` is the part that rv has understood so far.
    pub(super) fn picks_nothing(&self, text: Span, question: Span) -> bool {
        // The names of the question are asked about themselves now.
        if self.asks.replace(true) {
            return true;
        }
        let question = self.whole_question(question);
        let names = self.asked_about(question, text);
        let opens = |name: &&str| !self.is_name_named(name, 1);
        let (then, negated) = self.decides(question);
        let nothing = match then {
            Then::Leaves => !negated || !names.iter().any(opens),
            Then::Runs(branch) => {
                self.leaves(branch, &names) != negated || !names.iter().any(opens)
            }
            Then::Picks(call) => negated || self.is_named(call, 1) && !names.iter().any(opens),
            Then::Else => negated || !names.iter().any(opens),
        };
        self.asks.set(false);
        nothing
    }

    /// `p.name in skip` for the `skip`: to the next word or mark that ends a
    /// question.
    fn whole_question(&self, (mut from, mut to): Span) -> Span {
        let around = self.parts.opened(from).filter(|open| !self.is_block(*open));
        let compares = |at: usize| {
            let near = |by| self.parts.mark(by) == Some('=');
            near(at + 1)
                || at.checked_sub(1).is_some_and(|at| {
                    near(at) || matches!(self.parts.mark(at), Some('!' | '<' | '>'))
                })
        };
        let ends = |at: usize| match self.parts.mark(at) {
            Some(',' | ';' | ':' | '?' | '&' | '|') => true,
            Some('\n') => around.is_none(),
            // `f => f == x`, `x = f == y`
            Some('>') => at.checked_sub(1).is_some_and(|at| self.parts.mark(at) == Some('=')),
            Some('=') => self.parts.mark(at + 1) == Some('>') || !compares(at),
            Some('!') => self.parts.mark(at + 1) != Some('='),
            _ => self.parts.name(at).is_some_and(|word| {
                BORDERS.contains(&word) && !(word == "not" && self.parts.name(at + 1) == Some("in"))
            }),
        };
        while let Some(before) = from.checked_sub(1) {
            match self.parts.mark(before) {
                Some('(' | '[' | '{') => break,
                Some(')' | ']' | '}') => match self.parts.opened(before) {
                    Some(open) => from = open,
                    None => break,
                },
                _ if ends(before) => break,
                _ => from = before,
            }
        }
        while to + 1 < self.parts.len() {
            match self.parts.mark(to + 1) {
                Some(')' | ']' | '}') => break,
                Some('(' | '[' | '{') => to = self.parts.closed(to + 1),
                _ if ends(to + 1) => break,
                _ => to += 1,
            }
        }
        (from, to)
    }

    /// The names that a question is about, but for those in `text`. What a
    /// file says is no name: `".env" in open(p).read()`.
    fn asked_about(&self, (from, to): Span, text: Span) -> Vec<&str> {
        let mut names = Vec::new();
        let mut at = from;
        while at <= to {
            if at == text.0 {
                at = text.1 + 1;
                continue;
            }
            let is_part = at.checked_sub(1).and_then(|at| self.parts.mark(at)) == Some('.');
            if self.parts.mark(at) == Some('(') && at > from {
                let called = self.called(at);
                let function = called.rsplit('.').next().unwrap_or("");
                let keeps = function.is_empty()
                    || [&MAKES[..], &PASSES, &QUESTIONS].iter().any(|all| all.contains(&function));
                if !keeps {
                    at = self.parts.closed(at) + 1;
                    continue;
                }
            }
            names.extend(self.parts.name(at).filter(|word| {
                !is_part
                    && self.parts.mark(at + 1) != Some('(')
                    && !NO_FILE.contains(word)
                    && !word.starts_with(|c: char| c.is_ascii_digit())
            }));
            at += 1;
        }
        names
    }

    /// What the answer decides, and whether it is turned around: `not x`.
    fn decides(&self, (from, to): Span) -> (Then, bool) {
        let turned = |at: usize| {
            let before = at.checked_sub(1);
            before.is_some_and(|at| {
                self.parts.name(at) == Some("not") || self.parts.mark(at) == Some('!')
            })
        };
        let differs = self.parts.top(from, to).any(|at| {
            self.parts.mark(at) == Some('!') && self.parts.mark(at + 1) == Some('=')
                || self.parts.name(at) == Some("not") && self.parts.name(at + 1) == Some("in")
        });
        let mut negated = turned(from) != differs;
        let mut at = from;
        while let Some(open) = self.parts.opened(at) {
            let word = open.checked_sub(1).and_then(|at| self.parts.name(at));
            let after_arrow = open.checked_sub(1).and_then(|at| self.parts.mark(at)) == Some('>');
            match self.parts.mark(open) {
                Some('(') if matches!(word, Some("if" | "while")) => {
                    return (Then::Runs(self.parts.closed(open) + 1), negated);
                }
                Some('(') if !self.is_result(open) => negated ^= turned(open),
                // `files.filter(f => { return f == x })`
                Some('{') if after_arrow => {}
                Some('{') if self.is_block(open) => break,
                // `files.each { |f| … }`
                Some('{')
                    if self.parts.mark(open + 1) == Some('|')
                        && !word.is_some_and(|word| PICKS.contains(&word)) =>
                {
                    break;
                }
                _ => {
                    let called = self.called(open);
                    let function = called.rsplit('.').next().unwrap_or("");
                    let call = (self.start_of_call(open), self.parts.closed(open));
                    let picks = PICKS.contains(&function);
                    return (if picks { Then::Picks(call) } else { Then::Else }, negated);
                }
            }
            at = open;
        }
        let mut line = self.parts.start_of_line(at);
        if self.parts.mark(line) == Some('|') {
            // `{ |f| next if f == x }`
            let end = (line + 1..at).find(|at| self.parts.mark(*at) == Some('|'));
            line = end.map_or(line, |end| end + 1);
        }
        match self.parts.name(line) {
            Some(word @ ("if" | "elif" | "while" | "unless")) => {
                let mut rest = self.parts.top(at, self.parts.len());
                let end = rest.find(|at| matches!(self.parts.mark(*at), Some(':' | '\n')));
                let branch = end.map_or(self.parts.len(), |end| end + 1);
                (Then::Runs(branch), negated != (word == "unless"))
            }
            // `next if f == x`, `next unless f == x`
            Some("next" | "return") => {
                let word = self.parts.top(line, at).filter_map(|at| self.parts.name(at));
                match word.filter(|word| matches!(*word, "if" | "unless")).last() {
                    Some(word) => (Then::Leaves, negated != (word == "unless")),
                    None => (Then::Else, negated),
                }
            }
            _ => (Then::Else, negated),
        }
    }

    /// Whether the statements from `branch` on go to the next file, and do
    /// nothing with this one before.
    fn leaves(&self, branch: usize, names: &[&str]) -> bool {
        let starts = (branch..self.parts.len()).find(|at| self.parts.mark(*at) != Some('\n'));
        let Some(start) = starts else { return false };
        let is_block = self.parts.mark(start) == Some('{');
        let last = if is_block { self.parts.closed(start) } else { self.parts.len() };
        let is_end = |at: &usize| matches!(self.parts.mark(*at), Some('\n' | ';'));
        let near = start..last.min(start + NEAR);
        let leaves =
            near.clone().find(|at| self.parts.name(*at).is_some_and(|word| LEAVES.contains(&word)));
        let Some(leaves) = leaves else { return false };
        let end = (leaves..last).find(is_end).unwrap_or(last);
        (start..leaves).filter(is_end).count() < FEW
            && (start..end).all(|at| {
                let is_part = at.checked_sub(1).and_then(|at| self.parts.mark(at)) == Some('.');
                is_part
                    || !self.parts.name(at).is_some_and(|word| names.contains(&word))
                    || self.is_named((at, at), 1)
            })
    }
}
