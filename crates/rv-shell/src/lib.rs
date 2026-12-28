//! Turns shell text into the commands it would run.
//!
//! The guard judges commands, not text. This crate reads the text with
//! `brush-parser`, follows `sudo`, `env`, `sh -c`, `eval`, `$(…)`, pipes into
//! a shell and the like down to the real program, and hands back one [`Run`]
//! per command. It is the only crate that knows a shell parser exists.
//!
//! It never touches the disk and never runs anything. What it cannot read it
//! says so in [`Reading::unread`]; it never guesses "safe".

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod find;
mod inline;
mod peel;
mod pieces;
mod programs;
mod scope;
mod walk;
mod words;

use std::path::PathBuf;

pub use find::found;
pub use inline::{Piece, pieces};
pub use programs::is_rv;
pub use rv_core::Unread;
pub use words::{START, TEMP, TOP};

/// Everything a piece of shell text would run.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Reading {
    /// Each command, in the order it appears, with wrappers peeled off.
    /// Commands inside `$(…)`, `sh -c '…'` and here-documents fed to a shell
    /// are included.
    pub runs: Vec<Run>,
    /// What could not be read.
    pub unread: Vec<Unread>,
    /// A function starts itself twice at once, over and over, until the
    /// computer stands still: `:(){ :|:& };:`.
    pub fork_bomb: bool,
    /// The text went past [`Limits`]. The guard stops such a command, because
    /// running it would let padding hide what it does.
    pub gave_up: bool,
    /// The variables that commands set for those after them.
    sets: Vec<Set>,
}

/// `export NAME=value` or `NAME=value`, and the commands that find it so.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Set {
    name: String,
    value: Word,
    from: usize,
    /// `None` for all that follow, if nothing sets it anew.
    until: Option<usize>,
}

impl Reading {
    /// What the commands before `runs[at]` left in a variable, or a wrapper
    /// around it set: `export X=1; make`, `X=1 sh -c make`. `None` when the
    /// text says nothing about it, and an empty word after `unset X`.
    ///
    /// Exported or not makes no difference here: a variable that the shell
    /// itself was given goes on to every program.
    #[must_use]
    pub fn given(&self, at: usize, name: &str) -> Option<&Word> {
        let holds = |set: &&Set| {
            set.name == name && set.from <= at && set.until.is_none_or(|until| at < until)
        };
        self.sets.iter().rfind(holds).map(|set| &set.value)
    }
}

/// One command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    /// The program and its arguments, after quotes, wrappers and known
    /// variables are resolved. Never empty.
    pub words: Vec<Word>,
    /// `>`, `>>`, `<` and friends, with resolved targets.
    pub redirects: Vec<Redirect>,
    /// `NAME=value` in front of the program, on it or on a wrapper.
    pub assigns: Vec<(String, Word)>,
    /// Text the command reads on standard input, when it is written out in
    /// the command: a here-document, a here-string, or `echo … |`.
    pub fed: Option<String>,
    /// The folder it runs in, relative to where the text starts. `None` after
    /// a `cd` to somewhere rv cannot tell.
    pub dir: Option<PathBuf>,
    /// The wrappers that were peeled off, outermost first: `sudo`, `xargs`.
    pub under: Vec<String>,
    /// How this command hangs on the one before it.
    pub joint: Joint,
    /// Which word is a program in another language, if one is.
    pub code: Option<usize>,
    /// Whether its name is that of a function which the text itself wrote:
    /// `shutdown() { …; }; shutdown`.
    pub is_function: bool,
    /// 0 for the text itself, 1 for text inside a `$(…)`, `sh -c` and so on.
    pub depth: u8,
}

/// One argument.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Word {
    /// The value, with quotes removed. A part rv cannot know stays as it was
    /// written, such as `$DIR/build`.
    pub text: String,
    /// The word as it was written.
    pub source: String,
    /// Whether `text` is what the program will see, up to four folders it may
    /// start with and only the caller can look up: `$HOME`, [`START`],
    /// [`TOP`] and [`TEMP`].
    pub exact: bool,
}

impl Word {
    /// A word that means exactly what it says.
    #[must_use]
    pub fn plain(text: &str) -> Self {
        Self { text: text.to_owned(), source: text.to_owned(), exact: true }
    }

    /// Whether it is one variable or `$(…)` and nothing else, so that rv
    /// knows nothing about it: `$X`, but not `$X/y`.
    #[must_use]
    pub fn is_unknown(&self) -> bool {
        let is_name = |c: char| c.is_alphanumeric() || "_$@(…)".contains(c);
        !self.exact && self.text.starts_with('$') && self.text.chars().all(is_name)
    }
}

/// A redirection to or from a file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Redirect {
    /// What it does to the target.
    pub kind: RedirectKind,
    /// The file.
    pub target: Word,
}

/// What a redirection does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RedirectKind {
    /// `<`
    Read,
    /// `>`, `>|` and `&>`: the old contents are gone.
    Overwrite,
    /// `>>`
    Append,
    /// `<>`
    ReadWrite,
}

/// The operator between a command and the one before it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
#[allow(missing_docs)]
pub enum Joint {
    #[default]
    First,
    Pipe,
    And,
    Or,
    Then,
    Background,
}

impl Joint {
    /// How the operator is written.
    #[must_use]
    pub const fn symbol(self) -> &'static str {
        match self {
            Self::First => "",
            Self::Pipe => " | ",
            Self::And => " && ",
            Self::Or => " || ",
            Self::Then => " ; ",
            Self::Background => " & ",
        }
    }
}

impl Run {
    /// The program's name without its folder: `rm` for `/bin/rm`.
    #[must_use]
    pub fn program(&self) -> &str {
        let text = self.words.first().map_or("", |w| w.text.as_str());
        text.rsplit('/').next().filter(|name| !name.is_empty()).unwrap_or(text)
    }

    /// The arguments after the program.
    #[must_use]
    pub fn args(&self) -> &[Word] {
        self.words.get(1..).unwrap_or(&[])
    }

    /// The first argument that is not an option: `push` in `git -C x push`
    /// needs the caller to skip option values, so this is only for programs
    /// without any.
    #[must_use]
    pub fn first_plain_arg(&self) -> Option<&str> {
        self.args().iter().map(|w| w.text.as_str()).find(|t| !t.starts_with('-'))
    }

    /// The file of a program of the project that is given a text with spaces
    /// in it: `judge.py` in `python3 judge.py 'rm -rf x'`.
    #[must_use]
    pub fn own_file(&self) -> Option<&str> {
        let has_text = self.args().iter().any(|word| word.text.contains(char::is_whitespace));
        programs::own_file(&self.words).filter(|_| has_text)
    }

    /// Whether it runs on another computer or in a container, so that its
    /// paths are not this computer's.
    #[must_use]
    pub fn is_elsewhere(&self) -> bool {
        self.under.iter().any(|wrapper| peel::ELSEWHERE.contains(&wrapper.as_str()))
    }

    /// The command as one line, the way rule patterns expect to see it: the
    /// program without its folder, one space between words, quotes only
    /// around words that need them.
    #[must_use]
    pub fn line(&self) -> String {
        let mut line = String::from(self.program());
        for word in self.args() {
            line.push(' ');
            line.push_str(&words::spell(word));
        }
        for redirect in &self.redirects {
            line.push_str(match redirect.kind {
                RedirectKind::Read => " < ",
                RedirectKind::Overwrite => " > ",
                RedirectKind::Append => " >> ",
                RedirectKind::ReadWrite => " <> ",
            });
            line.push_str(&words::spell(&redirect.target));
        }
        line
    }
}

/// How far the reader goes before it gives up, and what it looks for.
#[derive(Debug, Clone, Copy)]
pub struct Limits {
    /// Commands found in one text.
    pub runs: usize,
    /// Text inside text: `sh -c "sh -c '…'"`.
    pub depth: u8,
    /// Open `(`, `{`, `if`, `for`, `case` at once. The parser recurses on
    /// these and overflows an 8 MB stack near 3,000.
    pub nesting: usize,
    /// Programs that rules know. When one of them stands among the arguments
    /// of a program that nobody knows, it is read as a command of its own.
    pub known: fn(&str) -> bool,
    /// Whether a program of the project may run the text it is given:
    /// `python3 judge.py 'rm -rf x'`. Mostly it only looks at it, and the
    /// caller can ask [`Run::own_file`] and look.
    pub own_run_texts: bool,
}

impl Default for Limits {
    fn default() -> Self {
        Self { runs: 2_000, depth: 12, nesting: 100, known: |_| false, own_run_texts: false }
    }
}

/// Reads shell text.
///
/// Text that does not parse is cut at newlines and operators, and each piece
/// is read as a simple command, so a rule still sees `rm -rf ~` next to a
/// syntax error.
#[must_use]
pub fn read(text: &str, limits: &Limits) -> Reading {
    walk::Reader::new(limits).read(text)
}
