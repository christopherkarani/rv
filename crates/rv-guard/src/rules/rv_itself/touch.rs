//! What a command does to the files it names.
//!
//! `cat x` reads x, `mv a b` takes a away and writes b, `ls x` only looks at
//! the name. The rules that protect a place ask here instead of each keeping
//! a list of programs. A program that is not in the tables may do anything
//! ([`How::Unknown`]); each rule decides what that means for its place.

use rv_core::{CallKind, ToolCall};
use rv_shell::{RedirectKind, Run, Word};

use super::spots::Name;
use super::{inner, programs, tools};
use crate::Around;
use crate::rules::{Goes, key_names, own_programs};

/// What happens to a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum How {
    /// Only its name, size or existence is used: `ls`, `test -f`.
    Looks,
    /// Its name is printed when something is in it: `grep -l`.
    Lists,
    /// Of each line only the start is shown, up to the `=`.
    Names,
    /// A program of the project gets what is in it, and nobody sees it.
    Loads,
    /// Its contents are read, copied or sent.
    Reads,
    /// Its mode, owner or time changes: `chmod`, `touch`.
    Marks,
    /// Something is added at its end: `>>`.
    Adds,
    /// Its contents are replaced.
    Writes,
    /// Its keys are fetched again from where they are kept: `vercel env pull`.
    Fetches,
    /// It is deleted or moved away.
    Removes,
    /// A program rv does not know gets its name.
    Unknown,
}

impl How {
    /// Whether the file may be different afterwards.
    #[must_use]
    pub(crate) const fn changes(self) -> bool {
        !matches!(self, Self::Looks | Self::Lists | Self::Names | Self::Loads | Self::Reads)
    }

    /// Whether what is in it may come out.
    #[must_use]
    pub(crate) const fn opens(self) -> bool {
        matches!(self, Self::Names | Self::Loads | Self::Reads | Self::Unknown)
    }
}

/// One file or folder a command names.
#[derive(Debug, Clone)]
pub(crate) struct Touch {
    /// Where that is.
    pub(crate) name: Name,
    /// The name as the program sees it. May hold `*` or `$NAME`.
    pub(crate) text: String,
    /// What happens to it.
    pub(crate) how: How,
    /// Whether everything inside it is meant too: `rm -r`, `grep -r`.
    pub(crate) deep: bool,
}

/// Collects files, as text, with what happens to them.
#[derive(Default)]
pub(super) struct Touches(Vec<(String, How, bool)>);

impl Touches {
    pub(super) fn add(&mut self, text: &str, how: How, deep: bool) {
        // `file:///x` and `path/to:tag` aside, a word is a path as it stands.
        let text = text.strip_prefix("file://").unwrap_or(text);
        if !text.is_empty() && text != "-" {
            self.0.push((text.to_owned(), how, deep));
        }
    }

    pub(super) fn all<'w>(&mut self, words: impl IntoIterator<Item = &'w str>, how: How) {
        words.into_iter().for_each(|word| self.add(word, how, false));
    }

    pub(super) fn deep<'w>(&mut self, words: impl IntoIterator<Item = &'w str>, how: How) {
        words.into_iter().for_each(|word| self.add(word, how, true));
    }
}

/// A command, or one that it starts, and every file it names.
#[derive(Debug, Clone)]
pub(crate) struct Look {
    pub(crate) run: Run,
    pub(crate) touches: Vec<Touch>,
}

/// The command itself first, then everything it starts.
#[must_use]
pub(crate) fn look(run: &Run, goes: Goes, call: &ToolCall, around: &Around) -> Vec<Look> {
    let all = inner::with_inner(run).into_iter();
    all.map(|run| Look { touches: touches(&run, goes, call, around), run }).collect()
}

fn touches(run: &Run, goes: Goes, call: &ToolCall, around: &Around) -> Vec<Touch> {
    let mut found = Touches::default();
    for redirect in &run.redirects {
        let how = match redirect.kind {
            RedirectKind::Read => How::Reads,
            RedirectKind::Append => How::Adds,
            RedirectKind::Overwrite | RedirectKind::ReadWrite => How::Writes,
        };
        found.add(&redirect.target.text, how, false);
    }
    let from = found.0.len();
    programs::touches(run, call, around, &mut found);
    let told = own_programs::told(run);
    let loaded = own_programs::loaded(run).unwrap_or_default();
    let shows_names = key_names::only(run) || goes.only_key_names;
    let loads = matches!(run.program(), "source" | ".") && goes.only_own_program;
    for (text, how, _) in found.0.iter_mut().skip(from) {
        let is_loaded = [&told, &loaded].iter().any(|files| files.contains(&&**text));
        *how = match how {
            How::Lists if goes.names_go_on => How::Reads,
            How::Lists => How::Looks,
            How::Reads if loads => How::Loads,
            How::Reads | How::Unknown if is_loaded => How::Loads,
            How::Reads if shows_names => How::Names,
            _ => *how,
        };
    }
    if let CallKind::Shell(text) = &call.kind
        && run.under.iter().any(|wrapper| matches!(&**wrapper, "docker" | "podman"))
    {
        mounts(text, &mut found);
    }
    for patch in patches(run) {
        patched(patch, &mut found);
    }
    if takes_over(run) {
        // `PAGER='python3 x.py' git diff f`: the program named here is not
        // the one that ends up with the file.
        for (_, how, _) in found.0.iter_mut().skip(from).filter(|(_, how, _)| *how != How::Looks) {
            *how = How::Unknown;
        }
    }
    let named = |(text, how, deep): (String, How, bool)| Touch {
        name: Name::of_word(&text, how == How::Removes, run, call, around),
        text,
        how,
        deep,
    };
    // No rule minds a look at a name.
    found.0.into_iter().filter(|(_, how, _)| *how != How::Looks).map(named).collect()
}

/// The folders of this computer that a container gets. The reader follows
/// `docker run … cmd` into the container and leaves its options behind, so
/// they are looked up in the text.
fn mounts(text: &str, found: &mut Touches) {
    let mut words = text.split_whitespace().map(|word| word.replace(['"', '\''], ""));
    while let Some(word) = words.next() {
        let (option, value) = match word.split_once('=') {
            Some((option, value)) => (option.to_owned(), Some(value.to_owned())),
            None => (word, None),
        };
        if !matches!(&*option, "-v" | "--volume" | "--mount") {
            continue;
        }
        let Some(value) = value.or_else(|| words.next()) else { break };
        let source = if option == "--mount" {
            let named = |part: &str| {
                part.strip_prefix("source=").or(part.strip_prefix("src=")).map(str::to_owned)
            };
            value.split(',').find_map(named)
        } else {
            value.split(':').next().map(str::to_owned)
        };
        found.add(&source.unwrap_or_default(), How::Unknown, true);
    }
}

/// The patches a command applies, when they are written out in it.
fn patches(run: &Run) -> impl Iterator<Item = &str> {
    let args = run.args();
    let first = args.first().map(|word| word.text.as_str());
    let (applies, own) = match run.program() {
        // Codex puts this one into every shell it starts.
        "apply_patch" | "applypatch" => (true, first),
        "patch" => (true, None),
        "git" => (args.iter().any(|word| matches!(word.text.as_str(), "apply" | "am")), None),
        _ => (false, None),
    };
    run.fed.as_deref().into_iter().chain(own).filter(move |_| applies)
}

/// `*** Update File: x` and `+++ b/x`.
fn patched(patch: &str, found: &mut Touches) {
    for line in patch.lines() {
        let file = if let Some(rest) = line.trim().strip_prefix("*** ") {
            let named = ["Add File:", "Update File:", "Delete File:", "Move to:"];
            named.iter().find_map(|name| rest.strip_prefix(name))
        } else {
            let rest = line.strip_prefix("+++ ").or_else(|| line.strip_prefix("--- "));
            let file = rest.map(|rest| rest.split('\t').next().unwrap_or(rest));
            file.map(|file| {
                file.strip_prefix("a/").or_else(|| file.strip_prefix("b/")).unwrap_or(file)
            })
        };
        if let Some(file) = file.map(str::trim).filter(|file| *file != "/dev/null") {
            found.add(file, How::Writes, false);
        }
    }
}

/// Whether variables set for this one command make it run something else.
fn takes_over(run: &Run) -> bool {
    run.assigns.iter().any(|(name, value)| match name.as_str() {
        "PATH" => true,
        name if RUNS_A_PROGRAM.contains(&name) => !tools::prints_only(&value.text),
        _ => false,
    })
}

/// Variables that name a program some other program starts.
pub(super) const RUNS_A_PROGRAM: [&str; 12] = [
    "PAGER",
    "GIT_PAGER",
    "MANPAGER",
    "BAT_PAGER",
    "LESSOPEN",
    "LESSCLOSE",
    "EDITOR",
    "VISUAL",
    "GIT_EDITOR",
    "GIT_EXTERNAL_DIFF",
    "GIT_SSH_COMMAND",
    "GIT_SEQUENCE_EDITOR",
];

/// A command line taken apart: options with their values, and the rest.
pub(super) struct Args<'w> {
    /// Words that are neither options nor their values.
    pub(super) plain: Vec<&'w str>,
    /// Options with a value, `-o x`, `-ox`, `--out x` and `--out=x` alike.
    pub(super) valued: Vec<(&'w str, &'w str)>,
    /// Options without one, as written.
    pub(super) bare: Vec<&'w str>,
}

impl<'w> Args<'w> {
    /// `takes` names the options that use the next word: `-o`, `--output`.
    pub(super) fn read(words: &'w [Word], takes: &[&'static str]) -> Self {
        let mut args = Self { plain: Vec::new(), valued: Vec::new(), bare: Vec::new() };
        let mut words = words.iter().map(|w| w.text.as_str());
        while let Some(word) = words.next() {
            if word == "--" {
                args.plain.extend(words);
                break;
            }
            if !word.starts_with('-') || word == "-" {
                args.plain.push(word);
            } else if takes.contains(&word) {
                args.valued.extend(words.next().map(|value| (word, value)));
            } else if let Some((name, value)) =
                word.split_once('=').filter(|_| word.starts_with("--"))
            {
                args.valued.push((name, value));
            } else {
                // `-ofile`, and `-czfout.tgz`: the letter that takes a value
                // may stand behind others.
                match attached(word, takes) {
                    Some((name, "")) => {
                        args.bare.push(word);
                        args.valued.extend(words.next().map(|value| (name, value)));
                    }
                    Some((name, value)) => {
                        args.bare.push(word);
                        args.valued.push((name, value));
                    }
                    None => args.bare.push(word),
                }
            }
        }
        args
    }

    /// The values of the options with these names.
    pub(super) fn values<'a>(&'a self, names: &'a [&str]) -> impl Iterator<Item = &'w str> + 'a {
        self.valued.iter().filter(|(name, _)| names.contains(name)).map(|(_, value)| *value)
    }

    /// Whether one of these is given, alone or in a bundle such as `-rf`.
    pub(super) fn has(&self, names: &[&str]) -> bool {
        self.bare.iter().any(|word| {
            names.iter().any(|name| {
                word == name
                    || name.len() == 2
                        && !word.starts_with("--")
                        && name.chars().last().is_some_and(|letter| word.contains(letter))
            })
        }) || self.valued.iter().any(|(name, _)| names.contains(name))
    }
}

fn attached<'w>(word: &'w str, takes: &[&'static str]) -> Option<(&'static str, &'w str)> {
    if word.starts_with("--") {
        return None;
    }
    let (at, letter) = word.char_indices().skip(1).find(|(_, letter)| {
        takes.iter().any(|t| t.len() == 2 && t.ends_with(*letter) && !t.starts_with("--"))
    })?;
    let name = takes.iter().find(|t| t.len() == 2 && t.ends_with(letter))?;
    Some((name, word.get(at + letter.len_utf8()..).unwrap_or("")))
}
