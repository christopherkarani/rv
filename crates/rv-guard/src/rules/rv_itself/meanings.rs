//! Names to which a program gives a meaning of its own.
//!
//! `print(".env")` shows a name, but not after `print = open`, and neither
//! does `log(".env")` in a program that says itself what `log` does.

use std::collections::HashSet;

use rv_shell::Piece;

use super::mentions::{MAKES, RUNS, SHOWS};
use super::parts::Parts;

/// With these a program gets at its names by a text, or gives them another
/// meaning by one.
const BY_TEXT: [&str; 10] = [
    "exec",
    "eval",
    "globals",
    "locals",
    "vars",
    "setattr",
    "__builtins__",
    "builtins",
    "__main__",
    "globalThis",
];
/// The same in Ruby. In other languages these are ordinary names.
const BY_TEXT_IN_RUBY: [&str; 7] =
    ["send", "public_send", "method", "binding", "define_method", "alias_method", "alias"];
/// Words behind which a name gets its meaning.
const GIVES: [&str; 6] = ["def", "function", "class", "sub", "as", "lambda"];
/// Names that say so little that a function of this name from another file
/// can do anything: `from tool import show`.
const SAYS_LITTLE: [&str; 21] = [
    "print", "log", "warn", "warning", "error", "info", "debug", "puts", "p", "pp", "echo", "say",
    "index", "has", "count", "match", "search", "sub", "split", "strip", "test",
];

/// Which of the names that rv goes by are the program's own.
pub(super) struct Meanings {
    /// `log(…)` is not what it seems.
    called: HashSet<String>,
    /// `x.log(…)` is not.
    asked: HashSet<String>,
}

impl Meanings {
    /// `None` when the program can reach any name by a text.
    pub(super) fn read(program: &str, parts: &Parts) -> Option<Self> {
        let mut own = Self { called: HashSet::new(), asked: HashSet::new() };
        own.add(program, parts)?;
        for piece in parts.iter() {
            if let Piece::Filled(text) = piece {
                Parts::inside(program, text).try_for_each(|part| own.add(program, &part))?;
            }
        }
        Some(own)
    }

    /// Whether the program says itself what the call does.
    pub(super) fn is_own(&self, function: &str, of_something: bool) -> bool {
        let names = if of_something { &self.asked } else { &self.called };
        names.contains(function)
    }

    fn add(&mut self, program: &str, parts: &Parts) -> Option<()> {
        let says =
            |word: &str| parts.iter().any(|p| matches!(p, Piece::Name(name) if name == word));
        let (has_class, has_lambda) = (says("class"), says("lambda"));
        for (at, piece) in parts.iter().enumerate() {
            let Piece::Name(word) = piece else { continue };
            let word = word.as_str();
            let code = Around { parts, at, has_lambda };
            let is_part = code.mark(-1) == Some('.');
            let by_text = BY_TEXT.contains(&word)
                || program.starts_with("ruby") && BY_TEXT_IN_RUBY.contains(&word);
            // `from tool import *`
            if by_text && !is_part || word == "import" && code.mark(1) == Some('*') {
                return None;
            }
            let counts = matches!(word, "re" | "subprocess" | "json" | "JSON")
                || [&SHOWS[..], &MAKES, &RUNS].iter().any(|names| names.contains(&word));
            if !counts {
                continue;
            }
            let given = code.is_given();
            if given || is_part && code.is_set() || code.is_key() {
                self.asked.insert(word.to_owned());
            }
            if given || !is_part && code.is_taken(word) {
                self.called.insert(word.to_owned());
                if has_class {
                    self.asked.insert(word.to_owned());
                }
            }
        }
        Some(())
    }
}

/// What stands around a name.
struct Around<'c> {
    parts: &'c Parts,
    at: usize,
    has_lambda: bool,
}

impl Around<'_> {
    fn mark(&self, by: isize) -> Option<char> {
        self.parts.mark(self.at.checked_add_signed(by)?)
    }

    fn name(&self, by: isize) -> Option<&str> {
        self.parts.name(self.at.checked_add_signed(by)?)
    }

    /// `log = open`, and no `log == x`.
    fn is_set(&self) -> bool {
        self.mark(1) == Some('=') && self.mark(2) != Some('=')
    }

    /// `def log(…)`, `def self.log(…)`, `log(…) { … }`, `open as log`
    fn is_given(&self) -> bool {
        self.name(-1).is_some_and(|word| GIVES.contains(&word))
            || self.mark(-1) == Some('.') && self.name(-3) == Some("def")
            || self.mark(1) == Some('(')
                && self.parts.mark(self.parts.closed(self.at + 1) + 1) == Some('{')
    }

    /// `{log: open}`
    fn is_key(&self) -> bool {
        self.mark(1) == Some(':') && matches!(self.mark(-1), Some('{' | ','))
    }

    /// Whether the name stands where it may get a meaning: in every place but
    /// a call of it, a question to it, and the arguments of another call.
    fn is_taken(&self, word: &str) -> bool {
        if matches!(self.mark(1), Some('(' | '.')) {
            return false;
        }
        let bracket = self.parts.opened(self.at);
        !(self.is_argument(bracket) || !SAYS_LITTLE.contains(&word) && self.is_brought(bracket))
    }

    /// `map(print, names)`, and no `def f(print)` or `(print) => …`.
    fn is_argument(&self, bracket: Option<usize>) -> bool {
        let Some(open) = bracket.filter(|open| self.parts.mark(*open) == Some('(')) else {
            return false;
        };
        let close = self.parts.closed(open);
        let word_before = |back| open.checked_sub(back).and_then(|at| self.parts.name(at));
        let takes = [word_before(1), word_before(2)].into_iter().flatten();
        matches!(self.mark(-1), Some('(' | ','))
            && matches!(self.mark(1), Some(',' | ')'))
            && word_before(1).is_some()
            && !takes.into_iter().any(|word| GIVES.contains(&word) || word == "import")
            && !matches!(self.parts.mark(close + 1), Some('{' | '=' | ':'))
            // `lambda x, print, y: …`
            && !(self.has_lambda
                && self.parts.top(open + 1, self.at).any(|at| self.parts.name(at) == Some("lambda")))
    }

    /// `from os.path import exists`, `const {existsSync} = require("fs")`: it
    /// comes from another file under the name that it has there.
    fn is_brought(&self, bracket: Option<usize>) -> bool {
        let line = self.parts.start_of_line(bracket.unwrap_or(self.at));
        let brings = matches!(self.parts.name(line), Some("from" | "import"));
        let taken_apart = bracket.is_some_and(|open| {
            let close = self.parts.closed(open);
            self.parts.mark(open) == Some('{')
                && self.parts.mark(close + 1) == Some('=')
                && matches!(self.parts.name(close + 2), Some("require" | "await" | "path" | "fs"))
        });
        (brings || taken_apart) && matches!(self.mark(1), None | Some(',' | '}' | ')' | '\n' | ';'))
            || brings && self.name(1) == Some("from")
    }
}
