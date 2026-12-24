//! The list of staged files: compared and changed entry by entry, so that
//! what was staged in the meantime stays.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::path::Path;

use crate::git::{Git, parts};
use crate::put_git::deadline;

/// Names of files, as Git writes them.
pub(crate) type Names = HashSet<Vec<u8>>;

/// The entries of one file: one, or up to three in the middle of a merge.
/// `100644 <hash> <stage>`
type Entries = BTreeMap<Vec<u8>, Vec<Vec<u8>>>;

/// A project's list of staged files, or the part of it that a command was
/// limited to.
pub(crate) struct Staged<'a> {
    pub(crate) git: &'a Git,
    pub(crate) only: &'a [String],
}

/// Git's name for a commit with no files in it.
pub(crate) fn no_files(git: &Git) -> Option<String> {
    let name =
        git.ask(&["hash-object", "-t", "tree", "--stdin"], Some(Vec::new()), deadline()).ok()?;
    Some(String::from_utf8_lossy(&name).trim().to_owned())
}

impl Staged<'_> {
    /// The project's own list, or the one in the file `at`.
    fn entries(&self, at: Option<&Path>) -> Result<Entries, String> {
        let everything = [":/".to_owned()];
        let only = if self.only.is_empty() { &everything } else { self.only };
        let words = ["ls-files", "--stage", "-z", "--full-name"];
        let answer = self.git.ask_index(at, &words, only, deadline())?;
        let mut entries = Entries::new();
        for line in parts(&answer) {
            let mut halves = line.splitn(2, |b| *b == b'\t');
            if let (Some(what), Some(name)) = (halves.next(), halves.next()) {
                entries.entry(name.to_owned()).or_default().push(what.to_owned());
            }
        }
        Ok(entries)
    }

    /// The files that were staged after the command that is undone: neither
    /// as in the commit it took them from, nor as `rv undo` left them.
    pub(crate) fn since(&self, then: Option<&str>, left: Option<&Path>) -> Result<Names, String> {
        let Some(then) = then else { return Ok(Names::new()) };
        let words = [
            "diff-index",
            "--cached",
            "--name-only",
            "-z",
            "--no-renames",
            "--ignore-submodules=all",
            then,
        ];
        let names = self.git.ask_about(&words, self.only, deadline())?;
        let mut newer: Names = parts(&names).map(<[u8]>::to_vec).collect();
        if let Some(left) = left.filter(|_| !newer.is_empty()) {
            let (left, now) = (self.entries(Some(left))?, self.entries(None)?);
            newer.retain(|name| left.get(name) != now.get(name));
        }
        Ok(newer)
    }

    /// Stages again what was staged in the list `old`, except the files in
    /// `newer`. Gives whether anything changed, how many files were left out,
    /// and how many Git no longer has.
    pub(crate) fn put(&self, old: &Path, newer: &Names) -> Result<(bool, usize, usize), String> {
        let (old, now) = (self.entries(Some(old))?, self.entries(None)?);
        let names: BTreeSet<&Vec<u8>> = old.keys().chain(now.keys()).collect();
        let differ = names.into_iter().filter(|n| old.get(*n) != now.get(*n));
        let (newer, wanted): (Vec<_>, Vec<_>) = differ.partition(|n| newer.contains(*n));
        let newer = newer.len();
        let hash = |entry: &[u8]| entry.split(|b| *b == b' ').nth(1).map(<[u8]>::to_vec);
        let is_project = |entry: &[u8]| entry.starts_with(b"160000 ");
        let mut asked: Vec<u8> = Vec::new();
        for entry in wanted.iter().filter_map(|n| old.get(*n)).flatten().filter(|e| !is_project(e))
        {
            asked.extend(hash(entry).unwrap_or_default());
            asked.push(b'\n');
        }
        let gone: Names = if asked.is_empty() {
            Names::new()
        } else {
            let answer = self.git.ask(&["cat-file", "--batch-check"], Some(asked), deadline())?;
            let lines = answer.split(|b| *b == b'\n');
            lines.filter_map(|l| l.strip_suffix(b" missing")).map(<[u8]>::to_vec).collect()
        };
        let mut lost = 0;
        let mut input: Vec<u8> = Vec::new();
        for name in wanted {
            let new = old.get(name).map(Vec::as_slice).unwrap_or_default();
            if new.iter().any(|e| !is_project(e) && hash(e).is_some_and(|h| gone.contains(&h))) {
                lost += 1;
                continue;
            }
            // First out, then in again, because the number of entries can
            // differ.
            let any = new.first().or_else(|| now.get(name)?.first());
            let zeros = vec![b'0'; any.and_then(|e| hash(e)).map_or(40, |h| h.len())];
            for entry in
                std::iter::once([b"0 ", zeros.as_slice()].concat()).chain(new.iter().cloned())
            {
                input.extend(entry);
                input.push(b'\t');
                input.extend(name);
                input.push(0);
            }
        }
        if input.is_empty() {
            return Ok((false, newer, lost));
        }
        self.git.ask(&["update-index", "-z", "--index-info"], Some(input), deadline())?;
        Ok((true, newer, lost))
    }
}
