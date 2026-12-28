//! Strings in a program that name a file and never lead to it.
//!
//! `if name in {".git", ".env"}: continue` opens no `.env`, and neither does
//! `print("put your key in .env")`. A string counts as only named when every
//! place it can get to is known to do no more than compare it, measure it or
//! show it. Anything else stays a file that the program may open.
//!
//! What a call does is known by its name, so a name that the program gives a
//! meaning of its own is not known: `p = open; p(".env")`.

mod questions;

use std::cell::{Cell, RefCell};
use std::collections::HashMap;

use rv_shell::Piece;

use super::meanings::Meanings;
use super::parts::{Parts, Span};
use questions::QUESTIONS;

/// How far a name is followed: `for a in [".env"]: b = a; print(b)`.
const DEEPEST: usize = 12;
/// A program that takes more than this to follow is not followed further.
const MOST_STEPS: usize = 20_000;

/// The strings that the program may open as files. `None` when rv does not
/// know the language, or the program can reach its names by a text.
///
/// `starts` says that the program may start others. What it writes can then
/// be a command for them.
pub(super) fn used(program: &str, code: &str, starts: bool) -> Option<Vec<String>> {
    texts(program, code, starts, false)
}

/// The strings that may reach a program which this one starts. Like [`used`],
/// but any text counts, and one that goes into a file counts too: the file
/// may be what is started.
pub(super) fn handed_on(program: &str, code: &str) -> Option<Vec<String>> {
    texts(program, code, true, true)
}

fn texts(program: &str, code: &str, starts: bool, is_any: bool) -> Option<Vec<String>> {
    let parts = Parts::read(program, code)?;
    let meanings = Meanings::read(program, &parts)?;
    Some(
        Code {
            program,
            parts,
            starts,
            is_any,
            meanings: &meanings,
            steps: Cell::new(MOST_STEPS),
            asks: Cell::new(false),
            follows: RefCell::default(),
            known: RefCell::default(),
        }
        .used(),
    )
}

/// Whether one of these words stands in the program itself, and not only in a
/// text of it: `s.replace("a", "os.system('x')")` starts nothing. A text that
/// is a name and no more counts: `require("child_process")`.
pub(super) fn says(program: &str, code: &str, words: &[&str]) -> Option<bool> {
    let parts = Parts::read(program, code)?;
    Meanings::read(program, &parts)?;
    let has = |text: &str| words.iter().any(|word| text.contains(word));
    Some(parts.iter().any(|piece| match piece {
        Piece::Name(name) => has(name),
        Piece::Text(text) => {
            let is_name = |c: char| c.is_alphanumeric() || matches!(c, '_' | ':' | '.' | '/');
            has(text) && text.chars().all(is_name)
        }
        Piece::Filled(text) => has(text),
        Piece::Shell(_) => true,
        Piece::Mark(_) => false,
    }))
}

struct Code<'c> {
    program: &'c str,
    parts: Parts,
    starts: bool,
    /// Whether a text counts that looks like no path: `rv uninstall`.
    is_any: bool,
    meanings: &'c Meanings,
    /// How many more steps may be taken through the pieces.
    steps: Cell<usize>,
    /// Whether the names of a question are being followed. A question about
    /// them is not asked again.
    asks: Cell<bool>,
    /// The names that are being followed: `s = s.strip()`.
    follows: RefCell<Vec<String>>,
    /// What was found out about names, and whether that was for a question.
    known: RefCell<HashMap<(String, bool), bool>>,
}

/// What takes the values of a list one by one.
enum Over<'c> {
    /// It is no loop but a question: `x in LIST`.
    Nothing,
    Name(&'c str),
    /// More than one name at once, which is not followed.
    Several,
}

impl Code<'_> {
    fn used(&self) -> Vec<String> {
        let mut found = Vec::new();
        for (at, piece) in self.parts.iter().enumerate() {
            let (text, inner) = match piece {
                // Without one of these it is no path that a rule is about.
                Piece::Text(text) if !self.is_any && !text.contains(['.', '/', '~']) => continue,
                Piece::Text(text) => (text, Vec::new()),
                Piece::Filled(text) | Piece::Shell(text) => (text, self.used_in(text)),
                Piece::Name(_) | Piece::Mark(_) => continue,
            };
            let runs = matches!(piece, Piece::Shell(_));
            if runs || !inner.is_empty() || !self.is_named((at, at), 0) {
                found.push(text.clone());
                if self.is_cut(at) {
                    let ends = |c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '|');
                    found.extend(text.split(ends).map(str::to_owned));
                }
            }
            found.extend(inner);
        }
        found
    }

    /// `f"{open('.env').read()}"` is a program in a string.
    fn used_in(&self, text: &str) -> Vec<String> {
        let used = Parts::inside(self.program, text).flat_map(|parts| {
            let Self { program, starts, is_any, meanings, .. } = *self;
            Code {
                program,
                parts,
                starts,
                is_any,
                meanings,
                steps: self.steps.clone(),
                asks: Cell::new(false),
                follows: RefCell::default(),
                known: RefCell::default(),
            }
            .used()
        });
        used.collect()
    }

    /// `"a .env".split()`, `s = "a .env"; s.split()`
    fn is_cut(&self, at: usize) -> bool {
        let splits = |at: usize| {
            self.parts.mark(at + 1) == Some('.')
                && self.parts.name(at + 2).is_some_and(|word| word.starts_with("split"))
        };
        let kept = at.checked_sub(2).filter(|name| self.parts.mark(name + 1) == Some('='));
        let kept = kept.and_then(|at| self.parts.name(at));
        splits(at)
            || kept.is_some_and(|kept| {
                (0..self.parts.len()).any(|at| self.parts.name(at) == Some(kept) && splits(at))
            })
    }

    /// Whether what stands here is compared, measured or shown, and nothing
    /// more happens to it.
    fn is_named(&self, (from, to): Span, depth: usize) -> bool {
        let steps = self.steps.get();
        if depth > DEEPEST || steps == 0 {
            return false;
        }
        self.steps.set(steps - 1);
        let before = |back: usize| from.checked_sub(back);
        let mark_before = |back: usize| before(back).and_then(|at| self.parts.mark(at));
        // `".env" == x`, `x != ".env"`, `x === ".env"`
        let compared = matches!(self.parts.mark(to + 1), Some('=' | '!'))
            && self.parts.mark(to + 2) == Some('=')
            || mark_before(1) == Some('=') && matches!(mark_before(2), Some('=' | '!'));
        // `".env" in text`, `".env" not in text`
        let looked_for = self.parts.name(to + 1) == Some("in")
            || self.parts.name(to + 1) == Some("not") && self.parts.name(to + 2) == Some("in");
        if compared || looked_for {
            return self.picks_nothing((from, to), (from, to));
        }
        match self.parts.mark(to + 1) {
            Some('.') => {
                let question = if self.parts.mark(to + 3) == Some('?') { "?" } else { "" };
                let Some(name) = self.parts.name(to + 2) else { return false };
                let asked = format!("{name}{question}");
                let next = to + 3 + question.len();
                let is_call = self.parts.mark(next) == Some('(');
                let end = if is_call { self.parts.closed(next) } else { next - 1 };
                return match asked.as_str() {
                    asked if QUESTIONS.contains(&asked) => {
                        is_call && self.picks_nothing((from, to), (from, end))
                    }
                    // With one argument it moves a file: `Path(".env").replace("x")`.
                    "replace" if !self.has_comma(next + 1, end) => false,
                    asked if PASSES.contains(&asked) => self.is_named((from, end), depth + 1),
                    // `found.append(x)` keeps `x`, and not the other way round.
                    asked if KEEPS.contains(&asked) => is_call,
                    asked => ASKS.contains(&asked),
                };
            }
            // `NAMES[0]` is one of them.
            Some('[') => return self.is_named((from, self.parts.closed(to + 1)), depth + 1),
            Some('(') => return false,
            _ => {}
        }
        if matches!(before(1).and_then(|at| self.parts.name(at)), Some("in" | "of")) {
            return match self.runs_over(from - 1) {
                Over::Nothing => self.picks_nothing((from, to), (from, to)),
                Over::Name(name) => self.is_name_named(name, depth + 1),
                Over::Several => false,
            };
        }
        let Some(open) = self.parts.opened(from) else { return self.is_kept((from, to), depth) };
        let close = self.parts.closed(open);
        if mark_before(1) == Some('=') && self.parts.mark(open) == Some('(') {
            // `if (p := ".env")` gives it a name on the way.
            return false;
        }
        match self.parts.mark(open) {
            Some('(') => self.in_call(open, (from, to), close, depth),
            Some('[') if self.is_value(open) => {
                // `settings[".env"]`; but `Dir[".env"]` looks for files.
                before(1).is_some_and(|at| at == open) && !self.called(open).ends_with("Dir")
            }
            Some('{') if self.is_block(open) => self.is_kept((from, to), depth),
            Some('[') if self.is_git((open, close)) => true,
            _ => self.is_named((open, close), depth + 1),
        }
    }

    /// `subprocess.run(["git", "check-ignore", ".env"])`: the reader hands
    /// this on as a command of its own, and the rules look at it there.
    fn is_git(&self, (open, close): Span) -> bool {
        let mut inside = open + 1..close;
        let is_plain = inside
            .all(|at| matches!(self.parts.get(at), Some(Piece::Text(_) | Piece::Mark(',' | '\n'))));
        let is_git =
            matches!(self.parts.get(open + 1), Some(Piece::Text(program)) if program == "git");
        let around = open.checked_sub(1).filter(|at| self.parts.mark(*at) == Some('('));
        let called = around.map(|at| self.called(at)).unwrap_or_default();
        let starts = called.strip_prefix("subprocess.").is_some_and(|function| {
            RUNS.contains(&function) && !self.meanings.is_own(function, true)
        });
        // `executable="cat"` starts something else under that name.
        let is_told = (0..self.parts.len()).any(|at| self.parts.name(at) == Some("executable"));
        is_plain && is_git && starts && !is_told && !self.meanings.is_own("subprocess", false)
    }

    /// An argument in the bracket that opens at `open`.
    fn in_call(&self, open: usize, (from, to): Span, close: usize, depth: usize) -> bool {
        let called = self.called(open);
        let (owner, function) = called.rsplit_once('.').unwrap_or(("", &called));
        let owner = owner.rsplit('.').next().unwrap_or("");
        if matches!(function, "if" | "elif" | "and" | "or" | "not" | "in")
            || function.is_empty() && !self.is_result(open)
        {
            // Brackets that only hold things together.
            return self.is_named((open, close), depth + 1);
        }
        if self.meanings.is_own(function, called.contains('.')) {
            return false;
        }
        let first = !self.has_comma(open + 1, from);
        let more = self.has_comma(open + 1, close);
        // `os.popen("sh", "w").write("cat .env")`, `print("cat .env", file=sh)`
        let to_file = || {
            let is_open = || ["open(", "Path("].iter().any(|o| owner.starts_with(o));
            !self.starts || !self.is_any && is_open()
        };
        let whole = (self.start_of_call(open), close);
        match function {
            "print" if self.starts => {
                let mut names = (open..close).filter_map(|at| self.parts.name(at));
                names.clone().all(|name| name != "file")
                    || names.any(|name| matches!(name, "stderr" | "stdout"))
            }
            _ if QUESTIONS.contains(&function) => self.picks_nothing((from, to), whole),
            // `s.replace(".env", "x")`, and not `os.replace`, `Path.replace` or
            // `path.replace(x)`. What comes in for it is in the text then.
            "replace" | "replaceAll"
                if !more || owner == "os" || owner.starts_with(char::is_uppercase) =>
            {
                false
            }
            // `shlex.split("rv log")` makes a list of the text.
            "split" if owner == "shlex" => self.is_named(whole, depth + 1),
            "replace" | "replaceAll" | "sub" | "gsub" | "split" => {
                first || self.is_named(whole, depth + 1)
            }
            _ if SHOWS.contains(&function) => true,
            _ if KEEPS.contains(&function) => {
                called == format!("{owner}.{function}")
                    && self.is_list(owner)
                    && self.is_name_named(owner, depth + 1)
            }
            "compile" => owner == "re" && !self.meanings.is_own("re", false),
            // What goes into a file, and not which file that is.
            "write" if owner == "stdin" => false,
            "write" if !matches!(owner, "File" | "IO" | "Bun" | "Pathname") => to_file(),
            "write" | "writeFileSync" | "writeFile" | "appendFileSync" | "appendFile"
            | "file_put_contents" => !first && !self.is_any,
            "dump" if owner == "json" && !self.meanings.is_own("json", false) => {
                first && !self.starts
            }
            "dumps" | "stringify" if matches!(owner, "json" | "JSON") => {
                !self.meanings.is_own(owner, false) && self.is_named(whole, depth + 1)
            }
            // These make a path or a text of it, so it goes on from there.
            _ if MAKES.contains(&function) => self.is_named(whole, depth + 1),
            _ => false,
        }
    }

    fn has_comma(&self, from: usize, to: usize) -> bool {
        self.parts.top(from, to).any(|at| self.parts.mark(at) == Some(','))
    }

    /// Whether the program makes a list, or something like it, of this name
    /// and nothing else.
    fn is_list(&self, name: &str) -> bool {
        const LISTS: [&str; 8] =
            ["set", "list", "Set", "Array", "sorted", "split", "splitlines", "readlines"];
        let made = (0..self.parts.len()).filter(|at| {
            self.parts.name(*at) == Some(name)
                && self.parts.mark(at + 1) == Some('=')
                && self.parts.mark(at + 2) != Some('=')
        });
        let mut made = made.peekable();
        made.peek().is_some()
            && made.all(|at| {
                let ends = |at: &usize| matches!(self.parts.mark(*at), Some('\n' | ';'));
                let mut line = at + 2..self.parts.len();
                let last = line.find(ends).unwrap_or(self.parts.len()) - 1;
                let open = self.parts.opened(last).filter(|open| *open > at);
                let is_call = open.is_some_and(|open| self.parts.mark(open) == Some('('));
                let called = open.filter(|_| is_call).map(|open| self.called(open));
                called.map_or(open == Some(at + 2), |called| {
                    let function = called.rsplit('.').next().unwrap_or("");
                    LISTS.contains(&function.trim_start_matches("new"))
                })
            })
    }

    /// A value outside of every bracket: `NAME = ".env"` is followed to every
    /// place that has the name.
    fn is_kept(&self, (from, _): Span, depth: usize) -> bool {
        let mut start = self.parts.start_of_line(from);
        if matches!(self.parts.name(start), Some("if" | "elif" | "else" | "for" | "while")) {
            // `if ".env" not in s: s += ".env"`
            let colon = self.parts.top(start, from).find(|at| self.parts.mark(*at) == Some(':'));
            start = colon.map_or(start, |colon| colon + 1);
        }
        let at =
            start + usize::from(matches!(self.parts.name(start), Some("const" | "let" | "var")));
        let Some(name) = self.parts.name(at) else { return false };
        // `s = x` and `s += x`
        let sets = self.parts.mark(at + 1) == Some('=') || self.parts.mark(at + 1) == Some('+');
        let sets =
            sets && (self.parts.mark(at + 1) == Some('=') || self.parts.mark(at + 2) == Some('='));
        // `a = b = ".env"` has two names, and only one would be followed.
        let once =
            self.parts.top(at, from).filter(|at| self.parts.mark(*at) == Some('=')).count() == 1;
        // Perl reads the files in this list by itself.
        let is_told = name.trim_start_matches('@') == "ARGV";
        sets && once && !is_told && self.is_name_named(name, depth + 1)
    }

    fn is_name_named(&self, name: &str, depth: usize) -> bool {
        if self.follows.borrow().iter().any(|other| other == name) {
            return true;
        }
        let key = (name.to_owned(), self.asks.get());
        if let Some(known) = self.known.borrow().get(&key) {
            return *known;
        }
        self.follows.borrow_mut().push(name.to_owned());
        let is_named = self.are_uses_named(name, depth);
        self.follows.borrow_mut().pop();
        // A yes can lean on the names that are still being followed.
        if !is_named || self.follows.borrow().is_empty() {
            self.known.borrow_mut().insert(key, is_named);
        }
        is_named
    }

    fn are_uses_named(&self, name: &str, depth: usize) -> bool {
        // `f"{name}"` puts it in there, and `f"{open(name).read()}"` uses it.
        let parts = |text: &str| -> Vec<String> {
            let parts = text.split('{').skip(1).filter_map(|part| part.split_once('}'));
            let parts = parts.map(|(part, _)| part.trim().to_owned());
            parts.filter(|part| has_word(part, name)).collect()
        };
        self.parts.iter().enumerate().all(|(at, piece)| match piece {
            Piece::Name(other) if other == name => {
                let is_part = at.checked_sub(1).and_then(|at| self.parts.mark(at)) == Some('.');
                let sets = self.parts.mark(at + 1) == Some('=')
                    && self.parts.mark(at + 2) != Some('=')
                    || self.parts.mark(at + 1) == Some('+') && self.parts.mark(at + 2) == Some('=');
                let runs_over = matches!(self.parts.name(at + 1), Some("in" | "of"))
                    && at
                        .checked_sub(1)
                        .and_then(|at| self.parts.name(at))
                        .is_some_and(|word| matches!(word, "for" | "const" | "let" | "var"));
                // `class A: c = "rv log"`, `os.system(A.c)`
                is_part && !self.is_any
                    || sets
                    || runs_over
                    || self.is_taken(at)
                    || self.is_named((at, at), depth + 1)
            }
            // `"cat $name"`, `cat #{name}` in backticks
            Piece::Filled(text) | Piece::Shell(text)
                if name.starts_with(['$', '@']) || matches!(piece, Piece::Shell(_)) =>
            {
                !has_word(text, name.trim_start_matches(['$', '@']))
            }
            Piece::Filled(text) => {
                let parts = parts(text);
                let plain = parts.iter().all(|part| part.split([':', '!']).next() == Some(name));
                parts.is_empty() || plain && self.is_named((at, at), depth)
            }
            _ => true,
        })
    }

    /// `f => …`, `(f, i) => …`, `lambda f: …`, `{ |f| … }`: the name of what
    /// a function is given.
    fn is_taken(&self, at: usize) -> bool {
        let is_arrow =
            |at: usize| self.parts.mark(at) == Some('=') && self.parts.mark(at + 1) == Some('>');
        let before = at.checked_sub(1);
        is_arrow(at + 1)
            || self.parts.opened(at).is_some_and(|open| {
                self.parts.mark(open) == Some('(') && is_arrow(self.parts.closed(open) + 1)
            })
            || before.is_some_and(|before| {
                self.parts.name(before) == Some("lambda")
                    || self.parts.mark(before) == Some('|') && self.parts.mark(at + 1) == Some('|')
            })
    }

    /// What the loop is called that the `in` or `of` at `at` belongs to.
    fn runs_over(&self, at: usize) -> Over<'_> {
        let mut name = at;
        while let Some(before) = name.checked_sub(1) {
            match self.parts.get(before) {
                Some(Piece::Name(word)) if matches!(&**word, "for" | "const" | "let" | "var") => {
                    let one = (name + 1 == at).then(|| self.parts.name(name)).flatten();
                    return one.map_or(Over::Several, Over::Name);
                }
                Some(Piece::Name(word)) if !STARTS.contains(&&**word) => name = before,
                Some(Piece::Mark(',' | '*' | '.')) => name = before,
                Some(Piece::Mark(')' | ']' | '}')) => match self.parts.opened(before) {
                    Some(opened) => name = opened,
                    None => return Over::Several,
                },
                _ => return Over::Nothing,
            }
        }
        Over::Several
    }

    /// Whether the bracket takes something out of what stands before it.
    fn is_value(&self, open: usize) -> bool {
        let Some(before) = open.checked_sub(1) else { return false };
        const WORDS: [&str; 8] = ["in", "of", "return", "and", "or", "not", "yield", "else"];
        self.parts.name(before).is_some_and(|name| !WORDS.contains(&name))
            || matches!(self.parts.mark(before), Some(')' | ']'))
    }

    /// Whether the bracket calls what the code before it gives: `F[0](…)`,
    /// `(function() { … })(…)`.
    fn is_result(&self, open: usize) -> bool {
        self.is_value(open) || open.checked_sub(1).and_then(|at| self.parts.mark(at)) == Some('}')
    }

    /// `{` after `)`, `=>`, `else` and the like starts a piece of program.
    fn is_block(&self, open: usize) -> bool {
        let Some(before) = open.checked_sub(1) else { return true };
        matches!(self.parts.mark(before), Some(')' | '>' | ';' | '\n' | '{' | '}'))
            || matches!(
                self.parts.name(before),
                Some("else" | "try" | "do" | "finally" | "BEGIN" | "END")
            )
    }

    /// `os.path.join` for the bracket after it.
    fn called(&self, open: usize) -> String {
        let parts = self.parts.get(self.start_of_call(open)..open).unwrap_or(&[]);
        let part = |piece: &Piece| match piece {
            Piece::Name(name) => name.clone(),
            Piece::Mark(mark) => mark.to_string(),
            Piece::Text(_) | Piece::Filled(_) | Piece::Shell(_) => "…".to_owned(),
        };
        parts.iter().map(part).collect()
    }

    fn start_of_call(&self, open: usize) -> usize {
        let mut start = open;
        // `x.y.z(`; also `open(p).write(` and `"a".join(`, by their last name.
        while let Some(before) = start.checked_sub(1) {
            let wants_name = start == open || matches!(self.parts.mark(start), Some('.' | '?'));
            let fits = match self.parts.get(before) {
                Some(Piece::Name(_)) => wants_name,
                Some(Piece::Text(_) | Piece::Filled(_)) => wants_name && start != open,
                Some(Piece::Mark('.')) => !wants_name,
                // `File.exist?(`
                Some(Piece::Mark('?')) => start == open && self.program.starts_with("ruby"),
                Some(Piece::Mark(')')) if wants_name && start != open => {
                    let Some(opened) = self.parts.opened(before) else { break };
                    start = opened;
                    continue;
                }
                _ => false,
            };
            if !fits {
                break;
            }
            start = before;
        }
        start
    }
}

fn has_word(text: &str, name: &str) -> bool {
    text.split(|c: char| !c.is_alphanumeric() && c != '_').any(|word| word == name)
}

/// Words that a question can start behind: `if x in LIST`.
const STARTS: [&str; 9] = ["if", "elif", "while", "return", "and", "or", "in", "print", "assert"];

/// What can be asked of a name or a path without opening it.
const ASKS: [&str; 10] = [
    "exists",
    "is_file",
    "is_dir",
    "stat",
    "lstat",
    "suffix",
    "length",
    "exist?",
    "file?",
    "directory?",
];

/// What gives another text or path, made of the one that is asked.
const PASSES: [&str; 28] = [
    "get",
    "keys",
    "values",
    "items",
    "join",
    "name",
    "stem",
    "parts",
    "parent",
    "replace",
    "replaceAll",
    "strip",
    "lstrip",
    "rstrip",
    "trim",
    "lower",
    "upper",
    "toLowerCase",
    "toUpperCase",
    "split",
    "splitlines",
    "format",
    "encode",
    "removeprefix",
    "removesuffix",
    "slice",
    "toString",
    "as_posix",
];

/// What puts something into a list.
const KEEPS: [&str; 5] = ["append", "add", "push", "extend", "insert"];

/// Calls that make a path or a text of what they are given.
pub(super) const MAKES: [&str; 21] = [
    "Path",
    "PurePath",
    "Pathname",
    "join",
    "resolve",
    "basename",
    "dirname",
    "relative",
    "str",
    "repr",
    "String",
    "abspath",
    "realpath",
    "normpath",
    "expanduser",
    "set",
    "Set",
    "frozenset",
    "list",
    "tuple",
    "sorted",
];

/// What starts another program: `subprocess.run([…])`.
pub(super) const RUNS: [&str; 5] = ["run", "call", "check_call", "check_output", "Popen"];

/// Calls that show what they are given, or compare it with something.
pub(super) const SHOWS: [&str; 63] = [
    "print",
    "log",
    "warn",
    "warning",
    "error",
    "info",
    "debug",
    "puts",
    "p",
    "pp",
    "echo",
    "say",
    "exit",
    "Error",
    "Exception",
    "ValueError",
    "RuntimeError",
    "SystemExit",
    "startswith",
    "endswith",
    "startsWith",
    "endsWith",
    "start_with?",
    "end_with?",
    "include?",
    "exist?",
    "file?",
    "directory?",
    "includes",
    "indexOf",
    "index",
    "has",
    "count",
    "len",
    "exists",
    "existsSync",
    "lexists",
    "isfile",
    "isdir",
    "islink",
    "getsize",
    "stat",
    "statSync",
    "lstat",
    "lstatSync",
    "file_exists",
    "is_file",
    "match",
    "search",
    "fullmatch",
    "findall",
    "sub",
    "gsub",
    "split",
    "strip",
    "equal",
    "assertEqual",
    "toBe",
    "toEqual",
    "RegExp",
    "test",
    "fnmatch",
    "fnmatchcase",
];
