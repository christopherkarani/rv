//! Where Git may throw changes away: nothing in there is lost.
//!
//! - in a temporary folder;
//! - in a copy that the same command just made with `git clone` or
//!   `git worktree add`;
//! - right after `git stash`, which has put the changes aside;
//! - right after a check that nothing is unsaved.
//!
//! And which branches may go: one whose last commit is kept elsewhere, and one
//! on the remote that the same command just merged.

use std::path::{Path, PathBuf};

use rv_core::{CallKind, ToolCall};
use rv_shell::{Joint, Run};

use super::refs;
use crate::{Around, args, places};

/// Rules that are about changes nobody has saved.
const ABOUT_CHANGES: [&str; 2] = ["git/discard-changes", "git/clean-everything"];

/// Whether this rule minds nothing here, for the Git command at `at`.
pub(super) fn is_spared(
    rule: &str,
    at: usize,
    runs: &[Run],
    call: &ToolCall,
    around: &Around,
) -> bool {
    let is_about_branches = matches!(rule, "git/delete-branch" | "git/delete-on-remote");
    if !ABOUT_CHANGES.contains(&rule) && !is_about_branches {
        return false;
    }
    let Some((run, before)) = runs.get(..=at).and_then(<[Run]>::split_last) else { return false };
    // `export GIT_DIR=…`: Git works somewhere else than its folder says.
    let is_told = |run: &Run| {
        let mut names =
            run.assigns.iter().map(|(name, _)| name).chain(run.words.iter().map(|w| &w.text));
        names.any(|name| name.starts_with("GIT_"))
    };
    if before.iter().any(is_told) {
        return false;
    }
    let Some(folder) = folder_of(run, call, around) else { return false };
    if is_about_branches {
        return if rule == "git/delete-branch" {
            goes_without_loss(at, runs, &folder)
        } else {
            was_just_merged(run, before) && !has_place(run) && !names_a_place(call)
        };
    }
    let after = runs.get(at + 1..).unwrap_or(&[]);
    // `git stash && git reset --hard && git stash drop` leaves nothing.
    let stays = !after.iter().any(|run| {
        git(run).is_some_and(|(command, words)| {
            command == "stash"
                && words.first().is_some_and(|w| matches!(&*w.text, "drop" | "clear"))
        })
    });
    let place = Place { run, before, folder, call, around };
    place.is_temporary()
        || place.is_new()
        || stays && place.is_stashed(rule == "git/clean-everything")
        || rule == "git/discard-changes" && place.is_checked()
}

/// `git branch -D pr-12`, when the last commit of `pr-12` is kept elsewhere.
fn goes_without_loss(at: usize, runs: &[Run], folder: &Path) -> bool {
    // What these did is not on the disk yet when rv looks.
    const CHANGES_NONE: [&str; 9] =
        ["branch", "checkout", "diff", "fetch", "log", "pull", "rev-parse", "status", "switch"];
    let is_quiet = |run: &Run| match git(run) {
        Some(("worktree", _)) => true,
        Some((command, words)) => {
            CHANGES_NONE.contains(&command)
                && !words.iter().any(|word| {
                    let text = word.text.as_str();
                    ["--prune", "-p", "-f", "-M", "-m", "-B", "-C"].contains(&text)
                        || ["--force", "--rebase", "--move", "--copy"].contains(&text)
                        || command != "checkout" && text.contains(':')
                })
        }
        None => matches!(run.program(), "echo" | "cd" | "printf" | "true" | ":" | "head" | "tail"),
    };
    // `git branch -D a; git branch -D b`: neither keeps what the other has.
    let mut gone = Vec::new();
    for (other, run) in runs.iter().enumerate() {
        let Some(("branch", words)) = git(run) else {
            // What comes later may still take the other one away.
            let takes = |words: &[rv_shell::Word]| {
                words.iter().any(|w| w.text.starts_with([':', '-']) && w.text != "-u")
            };
            let is_harmful = match git(run) {
                Some(("push", words)) => takes(words),
                Some(("tag" | "update-ref" | "remote" | "gc", words)) => !words.is_empty(),
                _ => false,
            };
            if other < at && !is_quiet(run) || is_harmful {
                return false;
            }
            continue;
        };
        let args = args::split(words, &[]);
        let deletes = args.has(&["D", "d", "delete"]);
        let is_plain = args
            .options
            .iter()
            .all(|(name, _)| ["D", "d", "delete", "f", "force", "q", "quiet"].contains(name));
        if deletes && (!is_plain || args.plain.iter().any(|word| !word.exact)) {
            return false;
        }
        if deletes {
            gone.extend(args.plain.iter().map(|word| word.text.as_str()));
        } else if other < at && !is_quiet(run) {
            return false;
        }
    }
    refs::are_kept(folder, &gone)
}

/// `export GH_REPO=ann/shop`: `gh` works on another repository.
fn names_a_place(call: &ToolCall) -> bool {
    let CallKind::Shell(text) = &call.kind else { return true };
    text.contains("GH_REPO") || text.contains("GH_HOST")
}

/// `gh pr merge 12 --merge && git push origin --delete feat/a`
fn was_just_merged(run: &Run, before: &[Run]) -> bool {
    let Some((_, words)) = git(run) else { return false };
    let args = args::split(words, &[]);
    let [remote, branch] = args.plain.as_slice() else { return false };
    // Only a remote with a name is the one that `gh` works on.
    let is_remote = remote.exact && !remote.text.contains(['/', ':', '.']);
    let is_plain =
        args.options.iter().all(|(name, _)| ["d", "delete", "q", "quiet"].contains(name));
    let is_feature = branch.exact && is_feature_branch(&branch.text);
    let merged = before.iter().rposition(|run| {
        let words: Vec<&str> = run.args().iter().map(|word| word.text.as_str()).collect();
        // With `--auto` it is merged some day, or never, and `-R` or an address
        // can name another repository.
        run.program() == "gh"
            && run.assigns.is_empty()
            && merges(run, &branch.text)
            && words.starts_with(&["pr", "merge"])
            && !words.iter().any(|word| {
                word.contains("auto")
                    || word.contains("://")
                    || word.starts_with("-R")
                    || word.starts_with("--repo")
                    || matches!(*word, "--help" | "-h")
            })
    });
    let is_next = merged.is_some_and(|at| {
        let depth = before.get(at).map(|run| run.depth);
        let is_here = before.get(at).is_some_and(|merge| merge.dir == run.dir && run.dir.is_some());
        let after = before.get(at + 1..).unwrap_or(&[]);
        let is_quiet = |run: &Run| {
            git(run).map_or_else(
                || matches!(run.program(), "echo" | "sleep"),
                |(command, _)| {
                    matches!(command, "checkout" | "switch" | "pull" | "fetch" | "branch")
                },
            )
        };
        is_here
            && after.iter().all(is_quiet)
            && after
                .iter()
                .chain([run])
                .all(|run| run.joint == Joint::And && Some(run.depth) == depth)
    });
    is_plain && is_remote && is_feature && is_next
}

/// Whether `gh pr merge` can be about this branch: `gh pr merge feat/b` is
/// not about `feat/a`. A number may be about any.
fn merges(run: &Run, branch: &str) -> bool {
    const VALUED: [&str; 9] =
        ["b", "body", "F", "body-file", "t", "subject", "A", "author-email", "match-head-commit"];
    let args = args::split(run.args(), &VALUED);
    let is_number = |text: &str| {
        let text = text.trim_start_matches('#');
        !text.is_empty() && text.chars().all(|c| c.is_ascii_digit())
    };
    match args.plain.as_slice() {
        [_, _] => true,
        [_, _, which] => !which.exact || is_number(&which.text) || which.text == plain_name(branch),
        _ => false,
    }
}

fn plain_name(branch: &str) -> &str {
    ["refs/heads/", "heads/"].iter().find_map(|start| branch.strip_prefix(start)).unwrap_or(branch)
}

/// Whether a branch is made for one change. `production`, `team/main` and
/// `release/2.0` stay after a merge.
fn is_feature_branch(name: &str) -> bool {
    const STAY: [&str; 24] = [
        "head",
        "main",
        "master",
        "develop",
        "development",
        "dev",
        "trunk",
        "next",
        "stable",
        "production",
        "prod",
        "staging",
        "stage",
        "preview",
        "canary",
        "beta",
        "alpha",
        "release",
        "releases",
        "live",
        "gh-pages",
        "pages",
        "lts",
        "maintenance",
    ];
    let name = plain_name(name).to_lowercase();
    let first = name.split(['/', '-', '_']).next().unwrap_or("");
    // `v2`, `1.x`
    let is_version = name.trim_start_matches('v').starts_with(|c: char| c.is_ascii_digit())
        && name.chars().all(|c| c.is_ascii_digit() || "vx.".contains(c));
    let last = name.rsplit('/').next().unwrap_or("");
    !STAY.contains(&&*name)
        && !["main", "master", "develop", "trunk", "production", "prod", "staging"].contains(&last)
        && !["release", "releases"].contains(&first)
        && !is_version
        && !name.contains([':', '*', '$', '@'])
        && !name.starts_with("refs/")
}

struct Place<'a> {
    run: &'a Run,
    before: &'a [Run],
    /// The folder that Git works in.
    folder: PathBuf,
    call: &'a ToolCall,
    around: &'a Around,
}

impl Place<'_> {
    fn is_temporary(&self) -> bool {
        let is_one = |place: &PathBuf| {
            places::depth_in_temp(place).is_some_and(|depth| depth > 0)
                && !places::is_in(place, &self.around.home)
        };
        // Git looks for a repository further up when this is none, and there
        // may be one above a temporary folder that somebody moved.
        is_one(&self.folder) && is_one(&places::real(&self.folder)) && self.gets_there()
    }

    /// `cd /tmp/x; git reset --hard` works on the project when there is no
    /// `/tmp/x`, and `ln -s ~/app /tmp/x` puts the project there.
    fn gets_there(&self) -> bool {
        const LINKS: [&str; 6] = ["ln", "gln", "link", "mv", "gmv", "mount"];
        const MOVES: [&str; 3] = ["cd", "pushd", "popd"];
        if self.before.iter().any(|run| LINKS.contains(&run.program())) {
            return false;
        }
        for (at, run) in self.before.iter().enumerate().rev() {
            if !MOVES.contains(&run.program()) {
                continue;
            }
            if !self.surely_moves(at, run) {
                return false;
            }
            let to = run.args().iter().find(|word| !word.text.starts_with('-'));
            if to.is_some_and(|to| to.text.starts_with(['/', '~'])) {
                // Where it was before makes no difference.
                break;
            }
        }
        true
    }

    /// Whether Git does not get its turn when the `cd` at `at` fails.
    fn surely_moves(&self, at: usize, run: &Run) -> bool {
        let after = self.before.get(at + 1..).unwrap_or(&[]);
        let next = after.first().unwrap_or(self.run).joint;
        // `cd /tmp/x & git …`: only the one in the background moves.
        if matches!(next, Joint::Background | Joint::Pipe) {
            return false;
        }
        let to = run.args().iter().find(|word| !word.text.starts_with('-'));
        let to = to.filter(|to| to.exact);
        let folder = to.and_then(|to| places::of_word(&to.text, run, self.call, self.around));
        let is_there = folder.is_some_and(|folder| folder.is_dir());
        let earlier = self.before.get(..at).unwrap_or(&[]);
        let takes = |run: &Run| matches!(run.program(), "rm" | "rmdir" | "git" | "trash");
        // `cd /tmp/x || { echo gone; exit 1; }`
        let gives_up = next == Joint::Or
            && after.iter().find(|run| !matches!(run.program(), "echo" | "printf")).is_some_and(
                |run| run.program() == "exit" && matches!(run.joint, Joint::Or | Joint::Then),
            );
        is_there && !earlier.iter().any(takes)
            || gives_up
            || after.iter().chain([self.run]).all(|run| run.joint == Joint::And)
            || matches!(run.joint, Joint::First | Joint::Then)
                && next == Joint::Then
                && self.stops_at_errors(earlier)
    }

    /// `set -e` ends the text at a `cd` that fails, unless the `cd` is a
    /// question: `if cd /tmp/x; then …`.
    fn stops_at_errors(&self, earlier: &[Run]) -> bool {
        const ASKS: [&str; 6] = ["if", "elif", "while", "until", "!", "eval"];
        let sets = |sign: char| {
            earlier.iter().filter(|run| run.program() == "set").any(|run| {
                run.args().iter().any(|w| w.text.starts_with(sign) && w.text.contains('e'))
            })
        };
        sets('-') && !sets('+') && !self.has_word(&ASKS)
    }

    /// Whether the text has one of these words. Without a text it may.
    fn has_word(&self, words: &[&str]) -> bool {
        let CallKind::Shell(text) = &self.call.kind else { return true };
        let is_end = |c: char| c.is_whitespace() || matches!(c, ';' | '(' | '{' | '`' | '"' | '\'');
        text.split(is_end).any(|word| words.contains(&word))
    }

    /// `git worktree add ../w && cd ../w && git reset --hard`: Git makes a copy
    /// in no folder that has something in it.
    fn is_new(&self) -> bool {
        let made = self.before.iter().position(|run| {
            made_by(run)
                .and_then(|into| places::of_word(&into, run, self.call, self.around))
                .is_some_and(|into| into == self.folder)
        });
        made.is_some_and(|at| self.all_and_since(at))
    }

    /// `git stash && git reset --hard && git stash pop`
    fn is_stashed(&self, needs_new_files: bool) -> bool {
        let stashed =
            self.before.iter().rposition(|run| git(run).is_some_and(|(c, _)| c == "stash"));
        stashed.is_some_and(|at| {
            let saves = self.before.get(at).is_some_and(|run| {
                saves_all(run, needs_new_files)
                    && folder_of(run, self.call, self.around).as_ref() == Some(&self.folder)
            });
            let between = self.before.get(at + 1..).unwrap_or(&[]);
            let is_plain = between.iter().all(brings_no_changes);
            saves && is_plain && self.all_and_since(at)
        })
    }

    /// `test -z "$(git status --porcelain)" && git reset --hard`: there is
    /// nothing to lose.
    fn is_checked(&self) -> bool {
        let Some(asked) = self.before.iter().rposition(is_clean_check) else {
            return false;
        };
        // `! git diff --quiet HEAD && …` runs when something is unsaved.
        if self.has_word(&["!", "until"]) {
            return false;
        }
        let is_quiet = |run: &Run| {
            matches!(git(run), Some(("fetch" | "log" | "rev-parse" | "status", _)))
                || run.program() == "echo" && run.redirects.is_empty()
        };
        let is_here =
            |run: &Run| folder_of(run, self.call, self.around).as_ref() == Some(&self.folder);
        // What `$(…)` runs stands before the command that has it.
        let status = asked.checked_sub(1).and_then(|at| self.before.get(at));
        let asks_here = self.before.get(asked).is_some_and(|run| {
            if git(run).is_some() { is_here(run) } else { status.is_some_and(is_here) }
        });
        let after = self.before.get(asked + 1..).unwrap_or(&[]);
        asks_here && after.iter().all(is_quiet) && self.all_and_since(asked)
    }

    fn all_and_since(&self, at: usize) -> bool {
        let depth = self.before.get(at).map(|run| run.depth);
        let after = self.before.get(at + 1..).unwrap_or(&[]).iter().chain([self.run]);
        after.clone().all(|run| run.joint == Joint::And && Some(run.depth) == depth)
    }
}

/// Whether a command fails when a file that Git knows has unsaved changes.
fn is_clean_check(run: &Run) -> bool {
    if let Some((command, words)) = git(run) {
        let words: Vec<&str> = words.iter().map(|word| word.text.as_str()).collect();
        return matches!(command, "diff" | "diff-index") && words == ["--quiet", "HEAD"];
    }
    let args = run.args();
    let args = match run.program() {
        "test" => args,
        "[" => args.split_last().map_or(args, |(_, args)| args),
        _ => return false,
    };
    let [option, status] = args else { return false };
    let source = status.source.trim_matches('"');
    let asked = source.strip_prefix("$(").and_then(|source| source.strip_suffix(')'));
    let is_whole = asked.is_some_and(|asked| {
        let mut words = asked.split_whitespace();
        let starts = words.next() == Some("git");
        let mut rest: Vec<&str> = words.collect();
        if rest.first() == Some(&"-C") {
            rest.drain(..rest.len().min(2));
        }
        starts
            && matches!(
                rest.as_slice(),
                ["status", "--porcelain" | "--short" | "-s"]
                    | ["status", "--porcelain" | "--short" | "-s", "-uno" | "--untracked-files=no"]
            )
    });
    option.text == "-z" && is_whole
}

/// Whether nothing is unsaved after a command that was not before it. Another
/// program may write files, and `git stash pop` brings the changes back.
fn brings_no_changes(run: &Run) -> bool {
    const PLAIN: [&str; 9] =
        ["clean", "diff", "fetch", "log", "pull", "reset", "rev-parse", "status", "switch"];
    let is_plain = match git(run) {
        Some(("checkout", words)) => !words.iter().any(|word| word.text.contains("stash")),
        Some((command, _)) => PLAIN.contains(&command),
        None => matches!(run.program(), "echo" | "cd"),
    };
    is_plain && run.redirects.iter().all(|to| to.target.text == "/dev/null")
}

/// `git stash`, `git stash push -m x`, `git stash -u`: all of the changes, and
/// with `needs_new_files` also the files Git does not have.
fn saves_all(run: &Run, needs_new_files: bool) -> bool {
    let Some((_, words)) = git(run) else { return false };
    let args = args::split(words, &["m", "message"]);
    let new_files = args.has(&["u", "include-untracked", "a", "all"]);
    let is_known = |(name, _): &(&str, _)| {
        ["m", "message", "u", "include-untracked", "a", "all", "q", "quiet"].contains(name)
    };
    args.options.iter().all(is_known)
        && (args.plain.is_empty()
            || args.plain.len() == 1 && args.plain.iter().all(|w| w.text == "push"))
        && (new_files || !needs_new_files)
}

/// The folder that `git clone` or `git worktree add` makes, as it is written.
pub(super) fn made_by(run: &Run) -> Option<String> {
    let (command, words) = git(run)?;
    if has_place(run) {
        return None;
    }
    let exact = |word: &rv_shell::Word| word.exact.then(|| word.text.clone());
    if command == "worktree" {
        let args = args::split(words, &["b", "B", "reason"]);
        let forced = args.has(&["f", "force"]);
        let [add, into, ..] = args.plain.as_slice() else { return None };
        return (add.text == "add" && !forced).then(|| exact(into)).flatten();
    }
    let options = ["b", "branch", "depth", "o", "origin", "c", "config", "filter", "u", "j"];
    let args = args::split(words, &options);
    match args.plain.as_slice() {
        _ if command != "clone" => None,
        [_, into] => exact(into),
        [from] if from.exact => {
            let name = from.text.trim_end_matches('/').rsplit(['/', ':']).next()?;
            Some(name.trim_end_matches(".git").to_owned())
        }
        _ => None,
    }
}

/// Git's command and what follows it.
fn git(run: &Run) -> Option<(&str, &[rv_shell::Word])> {
    let mut at = 0;
    let args = run.args();
    while let Some(word) = args.get(at).filter(|_| run.program() == "git") {
        match word.text.as_str() {
            "-C" | "-c" => at += 2,
            text if text.starts_with('-') => at += 1,
            text => return Some((text, args.get(at + 1..).unwrap_or(&[]))),
        }
    }
    None
}

/// Whether Git is told to work in another folder.
fn has_place(run: &Run) -> bool {
    let (command, _) = git(run).unwrap_or_default();
    let mut options = run.args().iter().take_while(|word| word.text != command);
    options.any(|word| word.text == "-C" || is_place(&word.text))
        || run.assigns.iter().any(|(name, _)| name.starts_with("GIT_"))
}

fn is_place(option: &str) -> bool {
    ["--git-dir", "--work-tree", "--bare", "--namespace"].iter().any(|o| option.starts_with(o))
}

/// Where a Git command works. `None` when more than a folder says so.
fn folder_of(run: &Run, call: &ToolCall, around: &Around) -> Option<PathBuf> {
    let (command, _) = git(run)?;
    let options: Vec<_> = run.args().iter().take_while(|word| word.text != command).collect();
    let told = options.iter().any(|word| is_place(&word.text))
        || run.assigns.iter().any(|(name, _)| name.starts_with("GIT_"))
        || run.is_elsewhere();
    let mut named = options.windows(2).filter_map(|pair| match pair {
        [option, folder] if option.text == "-C" => Some(folder),
        _ => None,
    });
    let folder = named.next();
    if told || named.next().is_some() || folder.is_some_and(|folder| !folder.exact) {
        return None;
    }
    places::of_word(folder.map_or("", |folder| folder.text.as_str()), run, call, around)
}
