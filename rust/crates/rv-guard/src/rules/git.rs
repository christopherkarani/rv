//! Git commands, read as Git reads them: options in any order and cut short,
//! `-C`, `-c`, `+ref`, `:ref`, and paths apart from branches.
//!
//! These raise the `core.git` rules by name, so that the card's text stays in
//! the pack, and two rules of their own for pushes that take something away.

use rv_core::{Hit, RuleId, Severity, ToolCall};
use rv_shell::{Run, Word};

use crate::args::{Args, split};
use crate::{Around, judge::Found, packs, places};

/// Git's own options that take the next word.
const VALUED: [&str; 8] = [
    "-C",
    "-c",
    "--git-dir",
    "--work-tree",
    "--namespace",
    "--super-prefix",
    "--attr-source",
    "--config-env",
];

/// The Git rules that a pattern cannot express.
#[must_use]
pub fn on_run(run: &Run, call: &ToolCall, around: &Around) -> Vec<Found> {
    let Some(git) = Git::of(run) else { return Vec::new() };
    let mut rules = Vec::new();
    match git.command {
        "reset" => {
            let args = split(git.args, &[]);
            rules.extend(args.has_long("hard", 2).then_some("reset-hard"));
            rules.extend(args.has_long("merge", 2).then_some("reset-merge"));
        }
        "clean" => {
            let args = split(git.args, &["e", "exclude"]);
            let unasked = |(key, value): &(&str, &str)| {
                key.eq_ignore_ascii_case("clean.requireForce")
                    && matches!(value.to_ascii_lowercase().as_str(), "false" | "no" | "off" | "0")
            };
            let forced = args.has_long("force", 1) || git.config.iter().any(unasked);
            let shows_only = args.has(&["n"]) || args.has_long("dry-run", 2);
            rules.extend((forced && !shows_only).then_some("clean-force"));
        }
        "push" => return git.push(run),
        _ => {}
    }
    rules.extend(git.overwrites().map(|(rule, _)| rule));
    let _ = (call, around);
    rules.into_iter().filter_map(|rule| found(rule, run)).collect()
}

/// Whether a checkout or restore only writes files that it names. rv copies
/// those first; `.`, a pattern or a branch switched to by force it stops.
pub(crate) fn names_its_files(run: &Run, call: &ToolCall, around: &Around) -> bool {
    let Some(git) = Git::of(run) else { return false };
    let Some((_, Some(paths))) = git.overwrites() else { return false };
    let args = split(git.args, &[]);
    if args.has_long("recurse-submodules", 2) || args.has_long("ignore-skip-worktree-bits", 8) {
        return false;
    }
    let named = |word: &&Word| {
        let text = word.text.as_str();
        let plain =
            word.exact && !text.contains(['*', '?', '[', '$', '`']) && !text.starts_with(':');
        let folder = git.folder.map_or(String::new(), |folder| format!("{folder}/"));
        let place = places::of_word(&format!("{folder}{text}"), run, call, around);
        let everything = match (&place, &around.project) {
            (Some(place), Some(project)) => places::is_in(project, place),
            _ => false,
        };
        let here = text.split('/').all(|part| matches!(part, "" | "." | ".."));
        plain && !everything && !here
    };
    !paths.is_empty() && paths.iter().all(named)
}

fn found(rule: &str, run: &Run) -> Option<Found> {
    packs::rule("core.git", rule).map(|(pack, rule)| Found::pack(pack, rule, &run.line()))
}

/// A Git command with its own options read off: `git -C folder rm -r x`.
pub(crate) struct Git<'r> {
    pub(crate) command: &'r str,
    pub(crate) args: &'r [Word],
    /// `-C folder`.
    pub(crate) folder: Option<&'r str>,
    /// `-c name=value`, `--config-env=name=VAR` and `GIT_CONFIG_KEY_0=name`.
    config: Vec<(&'r str, &'r str)>,
}

impl<'r> Git<'r> {
    pub(crate) fn of(run: &'r Run) -> Option<Self> {
        if !run.program().eq_ignore_ascii_case("git") {
            return None;
        }
        let mut git = Self { command: "", args: &[], folder: None, config: Vec::new() };
        let mut keys = run.assigns.iter().filter(|(name, _)| name.starts_with("GIT_CONFIG_"));
        git.config.extend(keys.by_ref().map(|(_, value)| (value.text.as_str(), "")));
        let mut args = run.args();
        while let Some((first, rest)) = args.split_first() {
            let text = first.text.as_str();
            args = rest;
            if !text.starts_with('-') {
                git.command = text;
                git.args = rest;
                return Some(git);
            }
            let value = if VALUED.contains(&text) {
                let value = args.first().map(|word| word.text.as_str());
                args = args.get(1..).unwrap_or(&[]);
                value
            } else {
                text.split_once('=').map(|(_, value)| value)
            };
            match (text.split('=').next().unwrap_or(text), value) {
                ("-C", Some(folder)) => git.folder = Some(folder),
                ("-c" | "--config-env", Some(pair)) => {
                    git.config.push(pair.split_once('=').unwrap_or((pair, "")));
                }
                _ => {}
            }
        }
        None
    }

    /// The rule for a command that overwrites files with what Git holds, and
    /// the paths it names. No paths means every file.
    fn overwrites(&self) -> Option<(&'static str, Option<Vec<&'r Word>>)> {
        match self.command {
            "checkout" => {
                let valued = ["b", "B", "orphan", "conflict", "pathspec-from-file"];
                let args = split(self.args, &valued);
                if args.has(&["f", "pathspec-from-file"]) || args.has_long("force", 2) {
                    return Some(("checkout-discard", None));
                }
                self.checked_out(&args)
            }
            "switch" => {
                let args = split(self.args, &["c", "C", "create", "orphan"]);
                let forced = args.has(&["f"])
                    || args.has_long("force", 2)
                    || args.has_long("discard-changes", 2);
                forced.then_some(("checkout-discard", None))
            }
            "restore" => {
                let args = split(self.args, &["s", "source", "conflict", "pathspec-from-file"]);
                let worktree = args.has(&["W"]) || args.has_long("worktree", 2);
                if !worktree && (args.has(&["S"]) || args.has_long("staged", 2)) {
                    return None;
                }
                let rule = if worktree { "restore-worktree-explicit" } else { "restore-worktree" };
                Some((rule, (!args.has(&["pathspec-from-file"])).then_some(args.plain)))
            }
            _ => None,
        }
    }

    /// `git checkout` names a branch, files, or both.
    fn checked_out(&self, args: &Args<'r>) -> Option<(&'static str, Option<Vec<&'r Word>>)> {
        let plain = &args.plain;
        let from = |at: usize| Some(plain.get(at..).unwrap_or(&[]).to_vec());
        if let Some(at) = args.before_dashes {
            let rule = if at == 0 { "checkout-discard" } else { "checkout-ref-discard" };
            return (at < plain.len()).then(|| (rule, from(at)));
        }
        if args.has(&["b", "B", "orphan", "detach", "d", "t", "track"]) {
            return None;
        }
        if args.has(&["ours", "theirs", "conflict"]) {
            return Some(("checkout-discard", from(0)));
        }
        match plain.as_slice() {
            // A branch or one file. Only a path for everything says which.
            [one] => {
                let path = one.text.starts_with([':', '*'])
                    || one.text.contains(['*', '?'])
                    || one.text.split('/').all(|part| matches!(part, "" | "." | ".."));
                path.then(|| ("checkout-discard", from(0)))
            }
            [_, _, ..] => Some(("checkout-ref-discard", from(1))),
            [] => None,
        }
    }

    fn push(&self, run: &Run) -> Vec<Found> {
        let args = split(self.args, &["o", "push-option", "repo", "receive-pack", "exec"]);
        let refs = args.plain.get(1..).unwrap_or(&[]);
        let has_ref =
            |sign: char| refs.iter().any(|w| w.text.len() > 1 && w.text.starts_with(sign));
        let rewrites = |(key, value): &(&str, &str)| {
            let key = key.to_ascii_lowercase();
            key.starts_with("remote.")
                || key == "push.default" && !matches!(*value, "current" | "simple" | "upstream")
        };
        if args.has(&["n"]) || args.has_long("dry-run", 2) {
            return Vec::new();
        }
        let mut hits = Vec::new();
        if args.has(&["f"]) || args.has_long("force", 2) || has_ref('+') {
            hits.extend(found("push-force-long", run));
        }
        let own = |rule, harm: &str, instead: &str| Found {
            hit: Hit {
                rule: RuleId::fixed(rule),
                severity: Severity::High,
                part: run.line(),
                let_go: None,
            },
            harm: harm.to_owned(),
            instead: Some(instead.to_owned()),
            instead_note: None,
            yours_to_run: true,
        };
        if args.has(&["d"]) || args.has_long("delete", 2) || has_ref(':') {
            hits.push(own(
                "rv.git:push-delete",
                "deletes a branch or tag on the server, for everybody",
                "ask the person to delete it",
            ));
        }
        if args.has_long("mirror", 1)
            || args.has_long("prune", 2)
            || args.has_long("all", 2)
            || self.config.iter().any(rewrites)
        {
            hits.push(own(
                "rv.git:push-everything",
                "pushes more than one branch, and can overwrite or delete the others",
                "push the one branch by name, like git push origin my-branch",
            ));
        }
        hits
    }
}

#[cfg(test)]
mod tests {
    use rv_core::{CallKind, Config, Host};

    use super::*;

    /// The rules that hit, and whether it is let go as a named file.
    fn read(command: &str) -> (Vec<String>, bool) {
        let around = Around {
            config: Config::default(),
            home: "/Users/ann".into(),
            rv_root: "/Users/ann/.rv2".into(),
            project: Some("/Users/ann/app".into()),
        };
        let call = ToolCall {
            host: Host::Claude,
            session: None,
            cwd: around.project.clone(),
            kind: CallKind::Shell(command.to_owned()),
        };
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        let run = reading.runs.last().unwrap();
        let rules = on_run(run, &call, &around);
        let rules = rules.iter().map(|f| f.hit.rule.rule().to_owned()).collect();
        (rules, names_its_files(run, &call, &around))
    }

    #[test]
    fn harm_is_seen_through_git_spelling() {
        for (command, rule) in [
            ("git reset --har", "reset-hard"),
            ("git -C x reset HEAD~1 --hard", "reset-hard"),
            ("git clean -d --forc", "clean-force"),
            ("git -c clean.requireForce=false clean -d", "clean-force"),
            ("git push origin +main", "push-force-long"),
            ("git push --forc origin", "push-force-long"),
            ("git push --force-with-lease origin +main", "push-force-long"),
            ("git push origin :old", "push-delete"),
            ("git push -d origin old", "push-delete"),
            ("git push --mirr origin", "push-everything"),
            ("git push --all origin", "push-everything"),
            ("git -c remote.origin.push=+a:a push", "push-everything"),
            ("git --config-env=remote.origin.push=X push", "push-everything"),
            ("git checkout -f", "checkout-discard"),
            ("git checkout .", "checkout-discard"),
            ("git checkout -- '*.c'", "checkout-discard"),
            ("git checkout --pathspec-from-file=x", "checkout-discard"),
            ("git checkout HEAD ../app", "checkout-ref-discard"),
            ("git checkout main -- src .", "checkout-ref-discard"),
            ("git switch --discard-changes main", "checkout-discard"),
            ("git restore .", "restore-worktree"),
            ("git restore -S -W :/", "restore-worktree-explicit"),
        ] {
            assert_eq!(read(command), (vec![rule.to_owned()], false), "{command}");
        }
    }

    #[test]
    fn named_files_are_copied_first() {
        for command in [
            "git checkout -- a.txt",
            "git checkout HEAD~3 src/x",
            "git checkout --theirs a.txt",
            "git restore a.txt src",
            "git restore -S -W a.txt",
        ] {
            let (rules, copied) = read(command);
            assert!(rules.len() == 1 && copied, "{command}");
        }
    }

    #[test]
    fn everyday_git_hits_nothing() {
        for command in [
            "git push",
            "git push -u origin feature",
            "git push --force-with-lease --force-if-includes origin feature",
            "git push origin HEAD:refs/heads/x --follow-tags",
            "git checkout main",
            "git checkout -b x origin/main",
            "git checkout -B main origin/main",
            "git checkout --track origin/x",
            "git checkout main --",
            "git switch -c x",
            "git restore --staged .",
            "git reset HEAD~1",
            "git reset --soft HEAD~1",
            "git clean -nfd",
            "git clean -fd --dry-run",
            "git status",
        ] {
            assert_eq!(read(command).0, Vec::<String>::new(), "{command}");
        }
    }
}
