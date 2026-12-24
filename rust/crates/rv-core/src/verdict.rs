//! What the guard answered.

use std::borrow::Cow;

use serde::{Deserialize, Serialize};

/// A rule's full name, `pack:rule`, as the pack files and the log spell it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(transparent)]
pub struct RuleId(Cow<'static, str>);

impl RuleId {
    /// A rule whose name is known when rv is built.
    #[must_use]
    pub const fn fixed(name: &'static str) -> Self {
        Self(Cow::Borrowed(name))
    }

    /// `pack` and `rule` joined with a colon.
    #[must_use]
    pub fn new(pack: &str, rule: &str) -> Self {
        Self(Cow::Owned(format!("{pack}:{rule}")))
    }

    /// The whole name.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// The part before the colon.
    #[must_use]
    pub fn pack(&self) -> &str {
        self.0.split_once(':').map_or(&*self.0, |(pack, _)| pack)
    }

    /// The part after the colon.
    #[must_use]
    pub fn rule(&self) -> &str {
        self.0.split_once(':').map_or("", |(_, rule)| rule)
    }
}

impl std::fmt::Display for RuleId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

/// How bad a pack says a match is. Only `High` and `Critical` can stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[allow(missing_docs)]
pub enum Severity {
    Low,
    Medium,
    High,
    Critical,
}

impl Severity {
    /// Whether a match this bad can stop a command.
    #[must_use]
    pub const fn stops(self) -> bool {
        matches!(self, Self::High | Self::Critical)
    }
}

/// One stop-list rule that matched some part of a call.
///
/// The guard keeps every hit, also the ones a cut then lets run, so that
/// `rv test` can say "this rule matched, and it runs because it is a plain
/// push", and so the corpora can check the matcher apart from the cuts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hit {
    /// The rule that matched.
    pub rule: RuleId,
    /// How bad the pack says it is.
    pub severity: Severity,
    /// The part of the command that matched, cut to one line.
    pub part: String,
    /// Why this hit does not stop, when it does not.
    pub let_go: Option<Cut>,
}

/// Why a matched rule still lets the command run. Every variant is one line
/// of the stop-list decision; there is no other way for a hit to run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Cut {
    /// Medium and low severity rules are remembered, not enforced.
    Minor,
    /// A plain `git push`, without force, delete or mirror.
    PlainPush,
    /// Deletes or overwrites inside the project, which `rv undo` covers.
    InsideProject,
    /// Deletes under a temporary folder.
    Temporary,
    /// Disk commands that change nothing a person would miss.
    HarmlessDisk,
    /// Moves and overwrites inside the home folder that touch neither the
    /// home folder itself nor a settings or key file in it:
    /// `make > ~/work/build.log`.
    ElsewhereInHome,
    /// `> "$FILE"`: an overwrite of a file rv cannot name. A copy is taken
    /// when the shell's own redirect allows it.
    UnknownTarget,
    /// `git checkout -- <named file>`: copied first, then runs.
    CopiedFirst,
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
    /// How bad.
    pub severity: Severity,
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
    /// Every rule that matched, whether or not it stopped.
    pub hits: Vec<Hit>,
    /// What rv could not read.
    pub unread: Vec<Unread>,
}

impl Judgement {
    /// Runs, with nothing to report.
    pub const fn run() -> Self {
        Self { verdict: Verdict::Run, hits: Vec::new(), unread: Vec::new() }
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
    fn rule_id_splits_once() {
        let id = RuleId::new("core.git", "reset-hard");
        assert_eq!((id.pack(), id.rule()), ("core.git", "reset-hard"));
        assert_eq!(RuleId::fixed("odd").rule(), "");
    }

    #[test]
    fn only_high_and_critical_stop() {
        assert!(Severity::High.stops() && Severity::Critical.stops());
        assert!(!Severity::Medium.stops() && !Severity::Low.stops());
    }
}
