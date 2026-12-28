//! Strings in a program that name a file and never lead to it.
//!
//! `if name in {".git", ".env"}: continue` opens no `.env`, and neither does
//! `print("put your key in .env")`. A string counts as only named when every
//! place it can get to is known to do no more than compare it, measure it or
//! show it. Anything else stays a file that the program may open.

use std::cell::Cell;

use rv_shell::{Piece, pieces};

/// How far a name is followed: `for a in [".env"]: b = a; print(b)`.
const DEEPEST: usize = 4;
/// A program that takes more than this to follow is not followed further.
const MOST_STEPS: usize = 4000;

/// The strings that the program may open as files. `None` when rv does not
/// know the language.
pub(super) fn used(program: &str, code: &str) -> Option<Vec<String>> {
    let code = Code(pieces(program, code)?, Cell::new(MOST_STEPS));
    let mut found = Vec::new();
    for (at, piece) in code.0.iter().enumerate() {
        let (Piece::Text(text) | Piece::Filled(text)) = piece else { continue };
        let mut inner = Vec::new();
        if matches!(piece, Piece::Filled(_)) {
            // `f"{open('.env').read()}"` is a program in a string.
            let parts = text.split('{').skip(1).filter_map(|part| part.split_once('}'));
            inner.extend(parts.filter_map(|(part, _)| used(program, part)).flatten());
        }
        if !inner.is_empty() || !code.is_named((at, at), 0) {
            found.push(text.clone());
        }
        found.extend(inner);
    }
    Some(found)
}

/// A part of the program, from its first piece to its last.
type Span = (usize, usize);

/// The parts, and how many more steps may be taken through them.
struct Code(Vec<Piece>, Cell<usize>);

/// What takes the values of a list one by one.
enum Over<'c> {
    /// It is no loop but a question: `x in LIST`.
    Nothing,
    Name(&'c str),
    /// More than one name at once, which is not followed.
    Several,
}

impl Code {
    fn mark(&self, at: usize) -> Option<char> {
        if let Some(Piece::Mark(mark)) = self.0.get(at) { Some(*mark) } else { None }
    }

    fn name(&self, at: usize) -> Option<&str> {
        if let Some(Piece::Name(name)) = self.0.get(at) { Some(name) } else { None }
    }

    /// Whether what stands here is compared, measured or shown, and nothing
    /// more happens to it.
    fn is_named(&self, (from, to): Span, depth: usize) -> bool {
        let steps = self.1.get();
        if depth > DEEPEST || steps == 0 {
            return false;
        }
        self.1.set(steps - 1);
        let before = |back: usize| from.checked_sub(back);
        let mark_before = |back: usize| before(back).and_then(|at| self.mark(at));
        // `".env" == x`, `x != ".env"`, `x === ".env"`
        let compared = matches!(self.mark(to + 1), Some('=' | '!'))
            && self.mark(to + 2) == Some('=')
            || mark_before(1) == Some('=') && matches!(mark_before(2), Some('=' | '!'));
        // `".env" in text`, `".env" not in text`
        let looked_for = self.name(to + 1) == Some("in")
            || self.name(to + 1) == Some("not") && self.name(to + 2) == Some("in");
        if compared || looked_for {
            return true;
        }
        match self.mark(to + 1) {
            Some('.') => return self.name(to + 2).is_some_and(|asked| ASKS.contains(&asked)),
            // `NAMES[0]` is one of them.
            Some('[') => return self.is_named((from, self.closed(to + 1)), depth + 1),
            Some('(') => return false,
            _ => {}
        }
        let Some(open) = self.opened(from) else { return self.is_kept((from, to), depth) };
        let close = self.closed(open);
        if mark_before(1) == Some('=') && self.mark(open) == Some('(') {
            // `if (p := ".env")` gives it a name on the way.
            return false;
        }
        match self.mark(open) {
            Some('(') => self.in_call(open, from, close, depth),
            Some('[') if self.is_value(open) => {
                // `settings[".env"]`; but `Dir[".env"]` looks for files.
                before(1).is_some_and(|at| at == open) && !self.called(open).ends_with("Dir")
            }
            Some('{') if self.is_block(open) => self.is_kept((from, to), depth),
            _ => self.is_use_named((open, close), depth),
        }
    }

    /// An argument in the bracket that opens at `open`.
    fn in_call(&self, open: usize, from: usize, close: usize, depth: usize) -> bool {
        let called = self.called(open);
        let (owner, function) = called.rsplit_once('.').unwrap_or(("", &called));
        let owner = owner.rsplit('.').next().unwrap_or("");
        if function.is_empty() || matches!(function, "if" | "elif" | "and" | "or" | "not" | "in") {
            // Brackets that only hold things together.
            return self.is_named((open, close), depth + 1);
        }
        let first = !self.top(open + 1, from).any(|at| self.mark(at) == Some(','));
        let more = self.top(open + 1, close).any(|at| self.mark(at) == Some(','));
        match function {
            _ if SHOWS.contains(&function) => true,
            // `s.replace(".env", "x")`, and not `os.replace`, `Path.replace` or
            // `path.replace(x)`.
            "replace" | "replaceAll" => {
                more && owner != "os" && owner.starts_with(|c: char| !c.is_uppercase())
            }
            "compile" => owner == "re",
            // What goes into a file, and not which file that is.
            "write" if !matches!(owner, "File" | "IO" | "Bun" | "Pathname" | "stdin") => true,
            "write" if owner == "stdin" => false,
            "write" | "writeFileSync" | "writeFile" | "appendFileSync" | "appendFile"
            | "file_put_contents" => !first,
            // These make a path or a text of it, so it goes on from there.
            "Path" | "PurePath" | "Pathname" | "join" | "resolve" | "basename" | "dirname"
            | "relative" | "str" | "repr" | "String" | "abspath" | "normpath" | "expanduser"
            | "set" | "Set" | "frozenset" | "list" | "tuple" | "sorted" => {
                let start = self.start_of_call(open);
                self.is_named((start, close), depth + 1)
            }
            _ => false,
        }
    }

    /// A value outside of every bracket: `NAME = ".env"` is followed to every
    /// place that has the name.
    fn is_kept(&self, (from, _): Span, depth: usize) -> bool {
        let mut start = self.start_of_line(from);
        if matches!(self.name(start), Some("if" | "elif" | "else" | "for" | "while")) {
            // `if ".env" not in s: s += ".env"`
            let colon = self.top(start, from).find(|at| self.mark(*at) == Some(':'));
            start = colon.map_or(start, |colon| colon + 1);
        }
        let at = start + usize::from(matches!(self.name(start), Some("const" | "let" | "var")));
        let Some(name) = self.name(at) else { return false };
        // `s = x` and `s += x`
        let sets = self.mark(at + 1) == Some('=') || self.mark(at + 1) == Some('+');
        let sets = sets && (self.mark(at + 1) == Some('=') || self.mark(at + 2) == Some('='));
        // `a = b = ".env"` has two names, and only one would be followed.
        let once = self.top(at, from).filter(|at| self.mark(*at) == Some('=')).count() == 1;
        sets && once && self.is_name_named(name, depth + 1)
    }

    fn is_name_named(&self, name: &str, depth: usize) -> bool {
        // `f"{name}"` puts it in there, and `f"{open(name).read()}"` uses it.
        let parts = |text: &str| -> Vec<String> {
            let parts = text.split('{').skip(1).filter_map(|part| part.split_once('}'));
            let parts = parts.map(|(part, _)| part.trim().to_owned());
            parts.filter(|part| has_word(part, name)).collect()
        };
        self.0.iter().enumerate().all(|(at, piece)| match piece {
            Piece::Name(other) if other == name => {
                let is_part = at.checked_sub(1).and_then(|at| self.mark(at)) == Some('.');
                let sets = self.mark(at + 1) == Some('=') && self.mark(at + 2) != Some('=')
                    || self.mark(at + 1) == Some('+') && self.mark(at + 2) == Some('=');
                let runs_over = matches!(self.name(at + 1), Some("in" | "of"))
                    && at
                        .checked_sub(1)
                        .and_then(|at| self.name(at))
                        .is_some_and(|word| matches!(word, "for" | "const" | "let" | "var"));
                is_part || sets || runs_over || self.is_use_named((at, at), depth)
            }
            Piece::Filled(text) => {
                let parts = parts(text);
                let plain = parts.iter().all(|part| part.split([':', '!']).next() == Some(name));
                parts.is_empty() || plain && self.is_named((at, at), depth)
            }
            _ => true,
        })
    }

    /// The same for a list or a name, which can also stand behind `in`.
    fn is_use_named(&self, (from, to): Span, depth: usize) -> bool {
        match from.checked_sub(1).and_then(|before| self.name(before)) {
            Some("in" | "of") => match self.runs_over(from - 1) {
                Over::Nothing => true,
                Over::Name(name) => depth <= DEEPEST && self.is_name_named(name, depth + 1),
                Over::Several => false,
            },
            _ => self.is_named((from, to), depth + 1),
        }
    }

    /// What the loop is called that the `in` or `of` at `at` belongs to.
    fn runs_over(&self, at: usize) -> Over<'_> {
        let mut name = at;
        while let Some(before) = name.checked_sub(1) {
            match self.0.get(before) {
                Some(Piece::Name(word)) if matches!(&**word, "for" | "const" | "let" | "var") => {
                    let one = (name + 1 == at).then(|| self.name(name)).flatten();
                    return one.map_or(Over::Several, Over::Name);
                }
                Some(Piece::Name(word)) if !STARTS.contains(&&**word) => name = before,
                Some(Piece::Mark(',' | '*' | '.')) => name = before,
                Some(Piece::Mark(')' | ']' | '}')) => match self.opened(before) {
                    Some(opened) => name = opened,
                    None => return Over::Several,
                },
                _ => return Over::Nothing,
            }
        }
        Over::Several
    }

    /// The bracket around a piece.
    fn opened(&self, at: usize) -> Option<usize> {
        let mut depth = 0_usize;
        (0..at).rev().find(|at| match self.mark(*at) {
            Some(')' | ']' | '}') => {
                depth += 1;
                false
            }
            Some('(' | '[' | '{') if depth == 0 => true,
            Some('(' | '[' | '{') => {
                depth -= 1;
                false
            }
            _ => false,
        })
    }

    fn closed(&self, open: usize) -> usize {
        let mut depth = 0_usize;
        let end = (open..self.0.len()).find(|at| {
            match self.mark(*at) {
                Some('(' | '[' | '{') => depth += 1,
                Some(')' | ']' | '}') => depth = depth.saturating_sub(1),
                _ => return false,
            }
            depth == 0
        });
        end.unwrap_or(self.0.len())
    }

    /// The pieces between two places that stand in no bracket of their own.
    fn top(&self, from: usize, to: usize) -> impl Iterator<Item = usize> {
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

    /// Whether the bracket takes something out of what stands before it.
    fn is_value(&self, open: usize) -> bool {
        let Some(before) = open.checked_sub(1) else { return false };
        const WORDS: [&str; 8] = ["in", "of", "return", "and", "or", "not", "yield", "else"];
        self.name(before).is_some_and(|name| !WORDS.contains(&name))
            || matches!(self.mark(before), Some(')' | ']'))
    }

    /// `{` after `)`, `=>`, `else` and the like starts a piece of program.
    fn is_block(&self, open: usize) -> bool {
        let Some(before) = open.checked_sub(1) else { return true };
        matches!(self.mark(before), Some(')' | '>' | ';' | '\n' | '{' | '}'))
            || matches!(
                self.name(before),
                Some("else" | "try" | "do" | "finally" | "BEGIN" | "END")
            )
    }

    /// `os.path.join` for the bracket after it.
    fn called(&self, open: usize) -> String {
        let parts = self.0.get(self.start_of_call(open)..open).unwrap_or(&[]);
        let part = |piece: &Piece| match piece {
            Piece::Name(name) => name.clone(),
            Piece::Mark(mark) => mark.to_string(),
            Piece::Text(_) | Piece::Filled(_) => "…".to_owned(),
        };
        parts.iter().map(part).collect()
    }

    fn start_of_call(&self, open: usize) -> usize {
        let mut start = open;
        // `x.y.z(`; also `open(p).write(` and `"a".join(`, by their last name.
        while let Some(before) = start.checked_sub(1) {
            let wants_name = start == open || self.mark(start) == Some('.');
            let fits = match self.0.get(before) {
                Some(Piece::Name(_)) => wants_name,
                Some(Piece::Text(_) | Piece::Filled(_)) => wants_name && start != open,
                Some(Piece::Mark('.')) => !wants_name,
                Some(Piece::Mark(')')) if wants_name && start != open => {
                    let Some(opened) = self.opened(before) else { break };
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

    /// Where the statement starts that a piece outside of brackets is in.
    fn start_of_line(&self, at: usize) -> usize {
        let mut depth = 0_usize;
        let end = (0..at).rev().find(|at| match self.mark(*at) {
            Some(')' | ']' | '}') => {
                depth += 1;
                false
            }
            Some('(' | '[' | '{') if depth > 0 => {
                depth -= 1;
                false
            }
            Some('(' | '[' | '{') => true,
            Some('\n' | ';') => depth == 0,
            _ => false,
        });
        end.map_or(0, |end| end + 1)
    }
}

fn has_word(text: &str, name: &str) -> bool {
    text.split(|c: char| !c.is_alphanumeric() && c != '_').any(|word| word == name)
}

/// Words that a question can start behind: `if x in LIST`.
const STARTS: [&str; 9] = ["if", "elif", "while", "return", "and", "or", "in", "print", "assert"];

/// What can be asked of a name or a path without opening it.
const ASKS: [&str; 18] = [
    "exists",
    "is_file",
    "is_dir",
    "stat",
    "lstat",
    "name",
    "suffix",
    "stem",
    "startswith",
    "endswith",
    "startsWith",
    "endsWith",
    "includes",
    "indexOf",
    "has",
    "length",
    "start_with",
    "end_with",
];

/// Calls that show what they are given, or compare it with something.
const SHOWS: [&str; 56] = [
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
    "start_with",
    "end_with",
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
];
