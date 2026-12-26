//! Finds what a pattern names, the way a shell or `find -name` would.

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Path, PathBuf};
use std::time::Instant;

/// How far a search may go.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Limits {
    pub(crate) deadline: Instant,
    /// How many names may still be looked at.
    pub(crate) names: usize,
}

impl Limits {
    /// Counts one name. `false` when there is no room or time for it.
    pub(crate) fn one_more(&mut self) -> bool {
        if self.names == 0 || Instant::now() > self.deadline {
            return false;
        }
        self.names -= 1;
        true
    }
}

/// The paths a pattern names. A path without `*`, `?` or `[` is itself,
/// whether or not it is there. `**` is any depth, hidden files too; the
/// folders a tool fills by itself, and Git's own, are not searched.
pub(crate) fn matches(pattern: &Path, limits: &mut Limits) -> Vec<PathBuf> {
    let is_glob = |part: &OsStr| part.as_bytes().iter().any(|b| b"*?[".contains(b));
    if !is_glob(pattern.as_os_str()) {
        return vec![pattern.to_owned()];
    }
    let mut found: Vec<PathBuf> =
        pattern.symlink_metadata().map(|_| pattern.to_owned()).into_iter().collect();
    let parts: Vec<&OsStr> = pattern.components().map(|c| c.as_os_str()).collect();
    let hidden = parts.contains(&OsStr::new("**"));
    let mut places = vec![PathBuf::new()];
    for (at, part) in parts.iter().enumerate() {
        let mut next = Vec::new();
        for place in places {
            if *part == "**" && at + 1 < parts.len() {
                folders_below(place, &mut next, limits);
            } else if is_glob(part) {
                let names = names_in(&place, limits);
                let wanted = names.into_iter().filter(|name| {
                    (hidden
                        || !name.as_bytes().starts_with(b".")
                        || part.as_bytes().starts_with(b"."))
                        && fits(part.as_bytes(), name.as_bytes())
                });
                next.extend(wanted.map(|name| place.join(name)));
            } else {
                next.push(place.join(part));
            }
        }
        places = next;
    }
    found.extend(places.into_iter().filter(|p| p != pattern));
    found
}

fn folders_below(top: PathBuf, found: &mut Vec<PathBuf>, limits: &mut Limits) {
    let mut waiting = vec![top];
    while let Some(folder) = waiting.pop() {
        for name in names_in(&folder, limits) {
            let path = folder.join(&name);
            let enters = name != ".git" && !is_rebuilt(&path);
            if enters && path.symlink_metadata().is_ok_and(|m| m.is_dir()) {
                waiting.push(path);
            }
        }
        found.push(folder);
    }
}

fn names_in(folder: &Path, limits: &mut Limits) -> Vec<std::ffi::OsString> {
    let Ok(entries) = folder.read_dir() else { return Vec::new() };
    let mut names: Vec<_> =
        entries.flatten().take_while(|_| limits.one_more()).map(|e| e.file_name()).collect();
    names.sort();
    names
}

/// Folders that a tool fills again by itself: installed packages, build
/// output, caches.
const REBUILT: [&str; 17] = [
    "node_modules",
    ".build",
    "DerivedData",
    "Pods",
    ".gradle",
    ".next",
    ".nuxt",
    ".turbo",
    ".parcel-cache",
    ".venv",
    "venv",
    ".tox",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    ".terraform",
];

/// Whether a folder is one that a tool fills again by itself.
pub(crate) fn is_rebuilt(path: &Path) -> bool {
    match path.file_name().and_then(OsStr::to_str) {
        Some("target") => path.join("CACHEDIR.TAG").exists(),
        Some(name) => REBUILT.contains(&name),
        None => false,
    }
}

/// Whether tools make this again: installed packages, caches, and what a build
/// writes. What a person made may be called the same, so this decides only
/// what rv says, never what it keeps.
#[must_use]
pub fn is_made_again(path: &Path) -> bool {
    const BUILT: [&str; 10] = [
        "dist",
        "build",
        "out",
        "target",
        "coverage",
        "tmp",
        "temp",
        ".cache",
        ".output",
        ".svelte-kit",
    ];
    const ENDS: [&str; 6] = ["log", "tmp", "pyc", "o", "tsbuildinfo", "swp"];
    let name = path.file_name().and_then(OsStr::to_str).unwrap_or_default();
    let end = path.extension().and_then(OsStr::to_str).unwrap_or_default();
    ENDS.contains(&end) || name == ".DS_Store" || BUILT.contains(&name) || is_rebuilt(path)
}

/// Whether a name fits a pattern of `*`, `?` and `[…]`.
fn fits(pattern: &[u8], name: &[u8]) -> bool {
    let (mut p, mut n) = (0, 0);
    // Where to go on after the last `*`: one more letter into it.
    let mut star: Option<(usize, usize)> = None;
    while n < name.len() {
        let step = match pattern.get(p) {
            Some(b'*') => {
                star = Some((p + 1, n));
                p += 1;
                continue;
            }
            Some(b'?') => Some((1, character(name, n))),
            Some(b'[') => class(pattern, p, name, n),
            Some(b'\\') if pattern.get(p + 1) == name.get(n) => Some((2, 1)),
            Some(byte) if Some(byte) == name.get(n) => Some((1, 1)),
            _ => None,
        };
        match (step, star) {
            (Some((in_pattern, in_name)), _) => {
                p += in_pattern;
                n += in_name;
            }
            (None, Some((after, from))) => {
                star = Some((after, from + 1));
                p = after;
                n = from + 1;
            }
            (None, None) => return false,
        }
    }
    pattern.get(p..).is_some_and(|rest| rest.iter().all(|b| *b == b'*'))
}

/// How many bytes the letter at `at` has.
fn character(name: &[u8], at: usize) -> usize {
    let more = name.get(at + 1..).unwrap_or(&[]);
    1 + more.iter().take_while(|b| **b & 0xC0 == 0x80).count()
}

/// `[a-z]`, `[!0-9]`: how far both sides move when the letter is in it.
fn class(pattern: &[u8], start: usize, name: &[u8], at: usize) -> Option<(usize, usize)> {
    let letter = *name.get(at)?;
    let negated = matches!(pattern.get(start + 1), Some(b'!' | b'^'));
    let first = start + 1 + usize::from(negated);
    // A `]` right at the start stands for itself.
    let length = pattern.get(first + 1..).and_then(|rest| rest.iter().position(|b| *b == b']'));
    let Some(length) = length else {
        return (letter == b'[').then_some((1, 1));
    };
    let inside = pattern.get(first..=first + length)?;
    let mut hit = false;
    let mut rest = inside;
    while let [low, more @ ..] = rest {
        if let [b'-', high, after @ ..] = more {
            hit |= (*low..=*high).contains(&letter);
            rest = after;
        } else {
            hit |= *low == letter;
            rest = more;
        }
    }
    (hit != negated)
        .then(|| (first + length + 2 - start, if negated { character(name, at) } else { 1 }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn patterns_fit_as_in_a_shell() {
        for (pattern, name, want) in [
            ("*.log", "a.log", true),
            ("*.log", "a.logs", false),
            ("a*b*c", "aXbXbc", true),
            ("a*b*c", "aXbXb", false),
            ("?.txt", "ä.txt", true),
            ("[ab]x", "bx", true),
            ("[!ab]x", "bx", false),
            ("[a-c]", "b", true),
            ("[]x]", "]", true),
            ("[id].tsx", "i.tsx", true),
            ("[id].tsx", "[id].tsx", false),
            ("a[", "a[", true),
            ("\\*", "*", true),
            ("\\*", "a", false),
            ("**", "anything", true),
        ] {
            assert_eq!(fits(pattern.as_bytes(), name.as_bytes()), want, "{pattern} on {name}");
        }
    }

    #[test]
    fn a_long_row_of_stars_ends() {
        let pattern = "*a".repeat(200) + "b";
        assert!(!fits(pattern.as_bytes(), "a".repeat(2_000).as_bytes()));
    }
}
