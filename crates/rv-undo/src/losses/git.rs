//! What a `git` command throws away.
//!
//! Commits that a branch still names, or that a command itself puts in the
//! stash, are not lost. Unsaved changes, unknown files, and names are. Two
//! commands can lose together what neither does alone: `git stash && git stash
//! drop`, `git add -A && git reset --hard`.

use std::path::PathBuf;

use rv_shell::{Run, Word};

use super::args::{Args, parse};
use super::{Here, find_in_patch};
use crate::{List, Loss, Target, Unknown};

pub(super) fn losses(
    words: &[Word],
    here: &Here<'_>,
    run: &Run,
    earlier: &[Run],
    found: &mut Vec<Loss>,
) {
    let Some((within, verb, rest)) = open(words, here) else { return };
    let here = Here { dir: Some(within.clone()), known: here.known };
    let mut git = Git { here, within, earlier, found };
    match verb {
        "reset" => git.reset(rest),
        "checkout" => git.checkout(rest),
        "restore" => git.restore(rest),
        "switch" => git.switch(rest),
        "clean" => git.clean(rest),
        "stash" => git.stash(rest),
        "branch" => git.branch(rest),
        "tag" => git.tag(rest),
        "update-ref" => git.references(parse(rest, "m", &[]).plain.first().map(|w| w.text.clone())),
        "rm" => git.remove(rest),
        "mv" => git.rename(rest),
        "worktree" => git.worktree(rest),
        "submodule" => git.submodule(rest),
        "apply" | "am" => git.apply(verb, rest, run),
        "merge" | "rebase" | "cherry-pick" | "revert" => git.leave(rest),
        // The commands under a forced checkout.
        "checkout-index" if parse(rest, "", &[]).has('f', "--force") => {
            git.everything(Target::Staged);
        }
        "read-tree" => {
            let args = parse(rest, "", &[]);
            if args.is("--reset") || args.has('u', "") {
                git.everything(args.plain.last().map_or(Target::Head, |w| revision(w)));
            }
        }
        _ => {}
    }
}

/// The folder Git works in, its verb and what follows. `None` when the
/// command names another repository than its folder's, or a folder rv cannot
/// tell.
fn open<'w>(words: &'w [Word], here: &Here<'_>) -> Option<(PathBuf, &'w str, &'w [Word])> {
    let mut within = here.dir.clone();
    let mut at = 0;
    loop {
        let text = words.get(at)?.text.as_str();
        match text {
            "-C" => {
                let folder = words.get(at + 1)?;
                within = Here { dir: within, known: here.known }.place(folder);
                at += 2;
            }
            "-c" | "--config-env" | "--exec-path" | "--attr-source" => at += 2,
            "--git-dir" | "--work-tree" | "--namespace" => return None,
            _ if text.starts_with("--git-dir=") || text.starts_with("--work-tree=") => return None,
            _ if text.starts_with('-') => at += 1,
            verb => return Some((within?, verb, words.get(at + 1..).unwrap_or(&[]))),
        }
    }
}

struct Git<'a, 'f> {
    here: Here<'a>,
    within: PathBuf,
    /// The commands in front of this one.
    earlier: &'a [Run],
    found: &'f mut Vec<Loss>,
}

fn revision(word: &Word) -> Target {
    match word.text.as_str() {
        "HEAD" | "@" => Target::Head,
        text if word.exact && !text.starts_with('-') => Target::Revision(text.to_owned()),
        _ => Target::Unclear,
    }
}

impl Git<'_, '_> {
    /// Names as git reads them, `$HOME/x` in full.
    fn texts(&self, words: &[&Word]) -> Vec<String> {
        let text = |word: &&Word| match self.here.known.named(&word.text) {
            Some(path) => Some(path?.to_str()?.to_owned()),
            None => word.exact.then(|| word.text.clone()),
        };
        words.iter().filter_map(text).collect()
    }

    fn everything(&mut self, to: Target) {
        self.found.push(Loss::Uncommitted { within: self.within.clone(), only: None, to });
        if self.did(|verb, _| matches!(verb, "add" | "stage")) {
            self.new_files();
        }
    }

    /// Files Git does not know now, and will by the time they are lost.
    fn new_files(&mut self) {
        self.found.push(Loss::Unknown {
            within: self.within.clone(),
            only: Vec::new(),
            which: Unknown::NotIgnored,
            folders: true,
            projects: false,
        });
    }

    /// Whether a `git` in front of this one was like this.
    fn did(&self, like: impl Fn(&str, &[Word]) -> bool) -> bool {
        self.earlier
            .iter()
            .filter(|run| run.program() == "git")
            .any(|run| open(run.args(), &self.here).is_some_and(|(_, verb, rest)| like(verb, rest)))
    }

    /// Whether the newest stash entry is one that this line made.
    fn stashed(&self, and: impl Fn(&Args<'_>) -> bool) -> bool {
        self.did(|verb, rest| {
            let word = rest.first().map_or("push", |w| w.text.as_str());
            verb == "stash"
                && (matches!(word, "push" | "save") || word.starts_with('-'))
                && and(&parse(rest, "m", &["--message", "--pathspec-from-file"]))
        })
    }

    fn only(&mut self, paths: Vec<String>, to: Target) {
        if !paths.is_empty() {
            let only = Some(paths);
            self.found.push(Loss::Uncommitted { within: self.within.clone(), only, to });
        }
    }

    fn references(&mut self, names: impl IntoIterator<Item = String>) {
        let names: Vec<String> = names.into_iter().filter(|n| !n.is_empty()).collect();
        if !names.is_empty() {
            self.found.push(Loss::References { within: self.within.clone(), names });
        }
    }

    fn branches(&mut self, names: &[&Word]) {
        self.references(self.texts(names).into_iter().map(|n| format!("refs/heads/{n}")));
    }

    fn reset(&mut self, rest: &[Word]) {
        let args = parse(rest, "", &["--pathspec-from-file"]);
        // `--keep` stops by itself when it would lose something, and the
        // others leave the files alone.
        if args.is("--hard") || args.is("--merge") {
            self.everything(args.plain.first().map_or(Target::Head, |w| revision(w)));
        }
    }

    fn checkout(&mut self, rest: &[Word]) {
        let args = parse(rest, "bB", &["--orphan", "--conflict", "--pathspec-from-file"]);
        self.branches(&args.values('B', ""));
        let Args { plain, before_dashes, .. } = &args;
        let named = |from: usize| self.texts(plain.get(from..).unwrap_or(&[]));
        match (before_dashes, plain.as_slice()) {
            _ if args.has('p', "--patch") => {}
            (Some(1), [source, _, ..]) => self.only(named(1), revision(source)),
            (Some(_), _) => self.only(named(0), Target::Staged),
            (None, []) if args.has('f', "--force") => self.everything(Target::Head),
            (None, [to]) if args.has('f', "--force") => self.everything(revision(to)),
            // A branch or a file; the keeper looks whether such a file exists.
            (None, [_]) if !args.has('b', "") && !args.has('B', "") => {
                self.only(named(0), Target::Staged);
            }
            // Two words: a commit and a file, or two files.
            (None, [first, _, ..]) if !args.has('b', "") && !args.has('B', "") => {
                self.only(named(1), revision(first));
            }
            _ => {}
        }
    }

    fn restore(&mut self, rest: &[Word]) {
        let args = parse(rest, "s", &["--source", "--conflict", "--pathspec-from-file"]);
        let staged = args.has('S', "--staged");
        if args.has('p', "--patch") || (staged && !args.has('W', "--worktree")) {
            return;
        }
        let source = args.values('s', "--source").first().map(|w| revision(w));
        let to = source.unwrap_or(if staged { Target::Head } else { Target::Staged });
        self.only(self.texts(&args.plain), to);
    }

    fn switch(&mut self, rest: &[Word]) {
        let args = parse(rest, "cC", &["--create", "--force-create", "--orphan", "--conflict"]);
        self.branches(&args.values('C', "--force-create"));
        if args.has('f', "--force") || args.is("--discard-changes") {
            self.everything(args.plain.first().map_or(Target::Head, |w| revision(w)));
        }
    }

    fn clean(&mut self, rest: &[Word]) {
        let args = parse(rest, "e", &["--exclude"]);
        if !args.has('f', "--force") || args.has('n', "--dry-run") || args.has('i', "--interactive")
        {
            return;
        }
        self.found.push(Loss::Unknown {
            within: self.within.clone(),
            only: self.texts(&args.plain),
            which: match (args.has('X', ""), args.has('x', "")) {
                (true, _) => Unknown::Ignored,
                (_, true) => Unknown::All,
                _ => Unknown::NotIgnored,
            },
            folders: args.has('d', ""),
            projects: args.count('f', "--force") > 1,
        });
    }

    fn stash(&mut self, rest: &[Word]) {
        let args = parse(rest.get(1..).unwrap_or(&[]), "", &[]);
        let word = rest.first().map(|w| w.text.as_str());
        let made = matches!(word, Some("clear" | "drop")) && self.stashed(|_| true);
        if made {
            self.everything(Target::Head);
            if self.stashed(|a| a.has('u', "--include-untracked") || a.has('a', "--all")) {
                self.new_files();
            }
        }
        match word {
            Some("clear") => self.references(["stash".to_owned()]),
            Some("drop") => {
                let name = args.plain.first().map_or("0", |w| w.text.as_str());
                let bare = name.trim_start_matches("refs/").strip_prefix("stash@{");
                let number = bare.map_or(name, |n| n.trim_end_matches('}'));
                // The entries that are there now move down by the new one.
                let number = number.parse::<usize>().ok();
                if let Some(number) = number.and_then(|n| n.checked_sub(usize::from(made))) {
                    self.references([format!("stash@{{{number}}}")]);
                }
            }
            _ => {}
        }
    }

    fn branch(&mut self, rest: &[Word]) {
        let args = parse(rest, "u", &["--set-upstream-to", "--contains", "--format", "--sort"]);
        if args.has('r', "--remotes") {
            if args.has('d', "--delete") || args.has('D', "") {
                let names = self.texts(&args.plain);
                self.references(names.into_iter().map(|n| format!("refs/remotes/{n}")));
            }
        } else if args.has('d', "--delete") || args.has('D', "") || args.has('M', "") {
            self.branches(&args.plain);
        } else if args.has('f', "--force") {
            self.branches(args.plain.get(..1).unwrap_or(&[]));
        }
    }

    fn tag(&mut self, rest: &[Word]) {
        let args =
            parse(rest, "muFn", &["--message", "--file", "--local-user", "--sort", "--format"]);
        let names = self.texts(&args.plain);
        let most = if args.has('d', "--delete") { names.len() } else { 1 };
        if args.has('d', "--delete") || args.has('f', "--force") {
            self.references(names.into_iter().take(most).map(|n| format!("refs/tags/{n}")));
        }
    }

    fn remove(&mut self, rest: &[Word]) {
        let args = parse(rest, "", &["--pathspec-from-file"]);
        if args.is("--cached") || args.has('n', "--dry-run") {
            return;
        }
        let paths = args.plain.iter().filter_map(|w| {
            let path = self.here.place(w)?;
            // Git reads `'*.log'` as every such file, in any folder.
            let quoted = w.source.starts_with(['"', '\'']) && w.text.contains(['*', '?', '[']);
            Some(if quoted { path.with_file_name("**").join(path.file_name()?) } else { path })
        });
        let paths: Vec<PathBuf> = paths.collect();
        if !paths.is_empty() {
            self.found.push(Loss::Paths(paths));
            self.only(self.texts(&args.plain), Target::Unclear);
        }
    }

    fn rename(&mut self, rest: &[Word]) {
        let args = parse(rest, "", &[]);
        if !args.has('f', "--force") || args.has('n', "--dry-run") {
            return;
        }
        let Some((to, from)) = args.plain.split_last() else { return };
        if let Some(at) = self.here.place(to) {
            self.found.push(Loss::Onto {
                at,
                from: self.here.all(from.iter().copied()),
                moves: true,
            });
            self.only(self.texts(&args.plain), Target::Unclear);
        }
    }

    fn worktree(&mut self, rest: &[Word]) {
        let args = parse(rest.get(1..).unwrap_or(&[]), "", &[]);
        // Without `--force`, Git keeps a folder with unsaved work in it.
        if rest.first().is_some_and(|w| w.text == "remove")
            && args.has('f', "--force")
            && let Some(path) = args.plain.first().and_then(|w| self.here.place(w))
        {
            self.found.push(Loss::Worktree(path));
        }
    }

    fn submodule(&mut self, rest: &[Word]) {
        let args = parse(rest.get(1..).unwrap_or(&[]), "", &[]);
        if rest.first().is_some_and(|w| w.text == "deinit") && args.has('f', "--force") {
            let paths = self.here.all(args.plain.iter().copied());
            if !paths.is_empty() {
                self.found.push(Loss::Paths(paths));
            }
        }
    }

    fn apply(&mut self, verb: &str, rest: &[Word], run: &Run) {
        let args = parse(rest, "pC", &["--directory", "--exclude", "--include", "--whitespace"]);
        if verb == "am" && (args.is("--abort") || args.is("--skip")) {
            return self.leave(rest);
        }
        let only_looks = ["--check", "--cached", "--stat", "--numstat", "--summary"];
        if only_looks.iter().any(|option| args.is(option)) {
            return;
        }
        for list in self.here.all(args.plain.iter().copied()) {
            let into = self.within.clone();
            self.found.push(Loss::Listed { list, kind: List::Patch, into });
        }
        if args.plain.is_empty()
            && let Some(text) = &run.fed
        {
            for at in find_in_patch(text.as_bytes(), &self.within) {
                self.found.push(Loss::Onto { at, from: Vec::new(), moves: false });
            }
        }
    }

    /// `--abort` and `--skip` put every file back to what it was, and half a
    /// conflict's worth of work with it.
    fn leave(&mut self, rest: &[Word]) {
        let args = parse(rest, "", &[]);
        if args.is("--abort") {
            self.everything(Target::Start);
        } else if args.is("--skip") {
            self.everything(Target::Unclear);
        }
    }
}
