//! What a pack is made of.

use rv_shell::Word;

use crate::Call;
use crate::grammar::Grammar;

/// Rules a person turns on or off together.
#[derive(Debug, Clone, Copy)]
pub struct Pack {
    /// The name in settings and in front of its rules' ids: `git`.
    pub id: &'static str,
    /// The name people read.
    pub title: &'static str,
    /// Other words a person may ask for it with. The names of its programs
    /// count too, and need not be here.
    pub also: &'static [&'static str],
    /// Whether it can not be turned off.
    pub always_on: bool,
    /// The programs it knows.
    pub tools: &'static [Tool],
}

/// A program and what it can do wrong.
#[derive(Debug, Clone, Copy)]
pub struct Tool {
    /// The names it runs under. `mkfs` is also `mkfs.ext4`.
    pub names: &'static [&'static str],
    /// Programs that are one of its sub-commands: `docker-compose` is
    /// `docker compose`.
    pub short_for: &'static [(&'static str, &'static str)],
    /// Whether its name counts only where a command starts, for elsewhere it
    /// is mostly something else: `shutdown` in `simctl shutdown all`, or
    /// `shutdown.sh`.
    pub is_common_word: bool,
    /// How it reads its words.
    pub grammar: Grammar,
    /// What it must not do.
    pub rules: &'static [Rule],
}

impl Tool {
    /// A tool with these names, options and rules.
    #[must_use]
    pub const fn new(
        names: &'static [&'static str],
        grammar: Grammar,
        rules: &'static [Rule],
    ) -> Self {
        Self { names, short_for: &[], is_common_word: false, grammar, rules }
    }

    /// Adds programs that stand for one of its sub-commands.
    #[must_use]
    pub const fn short_for(mut self, names: &'static [(&'static str, &'static str)]) -> Self {
        self.short_for = names;
        self
    }

    /// Says that its name counts only where a command starts, and as it
    /// stands.
    #[must_use]
    pub const fn common_word(mut self) -> Self {
        self.is_common_word = true;
        self
    }
}

/// One kind of harm, and the commands that do it.
#[derive(Debug, Clone, Copy)]
pub struct Rule {
    /// `pack/what-it-does`.
    pub id: &'static str,
    /// What it takes away, for the stop card. Starts with a verb.
    pub harm: &'static str,
    /// What to run instead.
    pub instead: Option<Instead>,
    /// Whether a person could sensibly run it themselves.
    pub yours_to_run: bool,
    /// Where the tool's manual says so.
    pub source: &'static str,
    /// The commands. One is enough.
    pub shapes: &'static [Shape],
    /// Commands it must stop.
    pub stops: &'static [&'static str],
    /// Commands that look like them and must run.
    pub runs: &'static [&'static str],
}

/// A safer command.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Instead {
    /// The command.
    pub command: &'static str,
    /// Why it is safer.
    pub note: &'static str,
}

/// A rule with an id and the harm it names.
#[must_use]
pub const fn rule(id: &'static str, harm: &'static str) -> Rule {
    Rule {
        id,
        harm,
        instead: None,
        yours_to_run: true,
        source: "",
        shapes: &[],
        stops: &[],
        runs: &[],
    }
}

impl Rule {
    /// The commands that do the harm.
    #[must_use]
    pub const fn on(mut self, shapes: &'static [Shape]) -> Self {
        self.shapes = shapes;
        self
    }

    /// A safer command, and why it is.
    #[must_use]
    pub const fn instead(mut self, command: &'static str, note: &'static str) -> Self {
        self.instead = Some(Instead { command, note });
        self
    }

    /// Nobody should run this, a person neither.
    #[must_use]
    pub const fn for_nobody(mut self) -> Self {
        self.yours_to_run = false;
        self
    }

    /// The manual's page and section, or its address.
    #[must_use]
    pub const fn source(mut self, source: &'static str) -> Self {
        self.source = source;
        self
    }

    /// Commands it must stop.
    #[must_use]
    pub const fn stops(mut self, examples: &'static [&'static str]) -> Self {
        self.stops = examples;
        self
    }

    /// Look-alikes that must run.
    #[must_use]
    pub const fn runs(mut self, examples: &'static [&'static str]) -> Self {
        self.runs = examples;
        self
    }

    pub(crate) fn matches(&self, call: &mut Call<'_>) -> bool {
        self.shapes.iter().any(|shape| shape.matches(call))
    }
}

/// The shape of a command: its sub-command, options and words.
#[derive(Debug, Clone, Copy)]
pub struct Shape {
    /// The sub-command, with other names after a `|`: `volume rm|remove`.
    /// Empty for a tool without any.
    pub command: &'static str,
    /// Options it must have. `|` stands between those of which one will do.
    /// `--mode=Complete` asks for that value.
    pub with: &'static str,
    /// Options that make it harmless, with `|` between them.
    pub unless: &'static str,
    /// What one of its words must be.
    word: Option<fn(&Word) -> bool>,
    /// What options and words cannot say.
    when: Option<fn(&Call<'_>) -> bool>,
}

/// The shape of a sub-command.
#[must_use]
pub const fn on(command: &'static str) -> Shape {
    Shape { command, with: "", unless: "", word: None, when: None }
}

impl Shape {
    /// Options it must have, all of them: `--staged --worktree`. `|` stands
    /// between those of which one will do.
    #[must_use]
    pub const fn with(mut self, options: &'static str) -> Self {
        self.with = options;
        self
    }

    /// Options that make it harmless, with `|` between them.
    #[must_use]
    pub const fn unless(mut self, options: &'static str) -> Self {
        self.unless = options;
        self
    }

    /// What one of the words after the sub-command must be.
    #[must_use]
    pub const fn word(mut self, is: fn(&Word) -> bool) -> Self {
        self.word = Some(is);
        self
    }

    /// A condition that options and words cannot say.
    #[must_use]
    pub const fn when(mut self, is: fn(&Call<'_>) -> bool) -> Self {
        self.when = Some(is);
        self
    }

    fn matches(&self, call: &mut Call<'_>) -> bool {
        call.enter(self.command)
            && self.with.split_whitespace().all(|group| call.has(group))
            && !call.has(self.unless)
            && self.word.is_none_or(|is| call.words().iter().any(|word| is(word)))
            && self.when.is_none_or(|is| is(call))
    }
}
