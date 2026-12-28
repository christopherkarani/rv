//! How a tool reads its command line, written the way its manual lists it.

/// How a tool spells options, and which it has.
///
/// Options stand in one string, separated by spaces: `-f|--force` has two
/// names, `-C|--directory=` takes a value, and `--color[=]` takes one only
/// behind an `=`. Options with a value must be listed, or their value would be
/// taken for a word; so must those that rules ask for, and in [`Style::Gnu`]
/// all long ones, because there `--for` may or may not be clear.
#[derive(Debug, Clone, Copy)]
pub struct Grammar {
    /// How options are written.
    pub style: Style,
    /// Options in front of the sub-command, or all of them.
    pub options: &'static str,
    /// Options of the sub-commands. When several fit, the longest one's count
    /// first, and the tool's last.
    pub commands: &'static [(&'static str, &'static str)],
    /// How sub-commands are written.
    pub(crate) names: Names,
    /// Words that may stand in front of any sub-command: gcloud's `beta`.
    pub(crate) skipped: &'static str,
}

/// How a tool writes its options.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Style {
    /// `-xdf`, `-ofile`, `--long=value`, `--long value`, `--no-long`, and any
    /// beginning of a long option that only one has. Git and most of GNU.
    Gnu,
    /// The same, but long options in full and `--force=false`. Docker,
    /// kubectl and other programs in Go.
    Go,
    /// Long options behind one dash or two: `-auto-approve`. Terraform.
    OneDash,
    /// None: every word counts as it stands. diskutil and dd.
    Words,
}

/// How a tool reads the names of its sub-commands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Names {
    Exact,
    AnyCase,
    Beginnings,
}

/// An option as the grammar lists it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Entry {
    /// Its names, with `|` between them.
    pub(crate) names: &'static str,
    pub(crate) value: Value,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Value {
    None,
    Attached,
    Needed,
}

impl Grammar {
    /// A grammar with these options and no sub-commands.
    #[must_use]
    pub const fn new(style: Style, options: &'static str) -> Self {
        Self { style, options, commands: &[], names: Names::Exact, skipped: "" }
    }

    /// Lists the options of sub-commands.
    #[must_use]
    pub const fn commands(mut self, commands: &'static [(&'static str, &'static str)]) -> Self {
        self.commands = commands;
        self
    }

    /// Sub-commands may be written in capitals.
    #[must_use]
    pub const fn any_case(mut self) -> Self {
        self.names = Names::AnyCase;
        self
    }

    /// Sub-commands may be cut short.
    #[must_use]
    pub const fn beginnings(mut self) -> Self {
        self.names = Names::Beginnings;
        self
    }

    /// Words that may stand in front of any sub-command, with `|` between.
    #[must_use]
    pub const fn skip(mut self, words: &'static str) -> Self {
        self.skipped = words;
        self
    }

    /// The option that a long name stands for, in the first table that has it.
    /// A tool refuses a name cut so short that it may mean two, so it does not
    /// matter which of them this gives.
    pub(crate) fn long(&self, tables: &[&'static str], name: &str) -> Option<Entry> {
        tables.iter().find_map(|options| {
            let exact = entries(options).find(|entry| entry.is(name));
            if exact.is_some() || self.style != Style::Gnu {
                return exact;
            }
            entries(options)
                .find(|entry| entry.names().any(|n| n.starts_with("--") && n.starts_with(name)))
        })
    }

    /// Whether `word` is one of the names in `wanted`.
    pub(crate) fn is_named(&self, word: &str, wanted: &str) -> bool {
        wanted.split('|').any(|name| match self.names {
            Names::Exact => name == word,
            Names::AnyCase => name.eq_ignore_ascii_case(word),
            Names::Beginnings => !word.is_empty() && name.starts_with(word),
        })
    }
}

impl Entry {
    fn read(text: &'static str) -> Self {
        if let Some(names) = text.strip_suffix("[=]") {
            return Self { names, value: Value::Attached };
        }
        match text.strip_suffix('=') {
            Some(names) => Self { names, value: Value::Needed },
            None => Self { names: text, value: Value::None },
        }
    }

    pub(crate) fn names(self) -> impl Iterator<Item = &'static str> {
        self.names.split('|')
    }

    pub(crate) fn is(self, name: &str) -> bool {
        self.names().any(|n| n == name)
    }
}

/// The option that a letter stands for.
pub(crate) fn short(tables: &[&'static str], letter: char) -> Option<Entry> {
    let is = |name: &str| name.strip_prefix('-').is_some_and(|n| n.chars().eq([letter]));
    tables.iter().flat_map(|options| entries(options)).find(|entry| entry.names().any(is))
}

/// The option behind one dash or two.
pub(crate) fn one_dash(tables: &[&'static str], name: &str) -> Option<Entry> {
    let is = |n: &str| n.trim_start_matches('-') == name;
    tables.iter().flat_map(|options| entries(options)).find(|entry| entry.names().any(is))
}

pub(crate) fn entries(options: &'static str) -> impl Iterator<Item = Entry> {
    options.split_whitespace().map(Entry::read)
}
