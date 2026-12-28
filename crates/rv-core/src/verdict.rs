//! What the guard answered.

use std::borrow::Cow;

use serde::{Deserialize, Serialize};

/// A rule's full name, `pack/rule`: `git/discard-changes`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct RuleId(Cow<'static, str>);

impl RuleId {
    /// A rule whose name is known when rv is built.
    #[must_use]
    pub const fn fixed(name: &'static str) -> Self {
        Self(Cow::Borrowed(name))
    }

    /// The whole name.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The part before the slash.
    #[must_use]
    pub fn pack(&self) -> &str {
        self.0.split_once('/').map_or(&*self.0, |(pack, _)| pack)
    }
}

impl std::fmt::Display for RuleId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

/// Something in the command rv could not read. It never stops anything. It is
/// logged so that a person can see what was not looked at.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Unread {
    /// The shell text does not parse. Rules still ran on its pieces.
    BadSyntax,
    /// The program's name comes from a variable or a substitution.
    ProgramName,
    /// A script in another language, or a file, that rv does not open.
    Program,
}

/// The stop card's content. Hosts only lay it out.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stop {
    /// The rule, or `None` when the guard itself failed to finish.
    pub rule: Option<RuleId>,
    /// What would have happened, in a few plain words, lower case:
    /// "throws away changes you haven't committed".
    pub reason: String,
    /// What to do instead, as a command or a short sentence.
    pub instead: Option<String>,
    /// Why that is safer: "sets them aside; git stash pop brings them back".
    pub instead_note: Option<String>,
    /// Whether a person could sensibly run the original themselves. `false`
    /// for things nothing brings back, such as deleting the home folder.
    pub yours_to_run: bool,
    /// The part of the command that matched, already redacted, one line.
    pub excerpt: String,
    /// How a person would do it themselves.
    #[serde(default, skip_serializing_if = "Deed::is_run")]
    pub deed: Deed,
    /// What a file with keys calls them: `STRIPE_SECRET_KEY`. Never a value.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub names: Vec<String>,
}

/// What an agent wanted to do, as a person would do it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Deed {
    /// Run a command.
    #[default]
    Run,
    /// Open a file.
    Open,
    /// Change a file, or take it away.
    Change,
}

impl Deed {
    /// Whether it is a command, as most stops are.
    #[must_use]
    pub const fn is_run(&self) -> bool {
        matches!(self, Self::Run)
    }
}

impl Stop {
    /// `It sets STRIPE_SECRET_KEY and PORT.`, with `most` names at the most.
    #[must_use]
    pub fn sets(&self, most: usize) -> Option<String> {
        let shown = self.names.get(..most).unwrap_or(&self.names);
        let more = self.names.len() - shown.len();
        let words = match (shown, more) {
            ([], _) => return None,
            (_, 1..) => format!("{} and {more} more", shown.join(", ")),
            ([one], 0) => one.clone(),
            ([first @ .., last], 0) => format!("{} and {last}", first.join(", ")),
        };
        Some(format!("It sets {words}."))
    }
}

/// The answer the hook acts on. Two cases, on purpose: there is no "ask" and
/// no "could not tell".
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub enum Verdict {
    /// Nothing on the stop list matched.
    Run,
    /// A stop-list rule matched, or the command was too long or too tangled
    /// to finish reading.
    Stop(Box<Stop>),
}

/// Everything the guard found out about one call.
#[derive(Debug, Clone, PartialEq, Eq)]
#[must_use]
pub struct Judgement {
    /// The answer.
    pub verdict: Verdict,
    /// Every rule that matched. The one on the stop card is one of them.
    pub rules: Vec<RuleId>,
    /// What rv could not read.
    pub unread: Vec<Unread>,
}

impl Judgement {
    /// Runs, with nothing to report.
    pub const fn run() -> Self {
        Self { verdict: Verdict::Run, rules: Vec::new(), unread: Vec::new() }
    }

    /// Whether the command is stopped.
    #[must_use]
    pub const fn stops(&self) -> bool {
        matches!(self.verdict, Verdict::Stop(_))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_make_a_sentence() {
        let sets = |names: &[&str], most| {
            let names = names.iter().map(|&name| name.to_owned()).collect();
            let stop = Stop {
                rule: None,
                reason: String::new(),
                instead: None,
                instead_note: None,
                yours_to_run: true,
                excerpt: String::new(),
                deed: Deed::Run,
                names,
            };
            stop.sets(most)
        };
        assert_eq!(sets(&[], 6), None);
        assert_eq!(sets(&["A"], 6).as_deref(), Some("It sets A."));
        assert_eq!(sets(&["A", "B"], 6).as_deref(), Some("It sets A and B."));
        assert_eq!(sets(&["A", "B", "C"], 3).as_deref(), Some("It sets A, B and C."));
        assert_eq!(sets(&["A", "B", "C", "D"], 2).as_deref(), Some("It sets A, B and 2 more."));
    }

    #[test]
    fn a_rule_names_its_pack() {
        assert_eq!(RuleId::fixed("git/discard-changes").pack(), "git");
        assert_eq!(RuleId::fixed("odd").pack(), "odd");
    }
}
