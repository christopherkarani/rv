//! What a copy does not hold, in sentences a person can act on.

use std::path::{Path, PathBuf};

/// Why something is not in a copy, or not as it was.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Why {
    TooBig,
    TooMany,
    TooSlow,
    Unreadable,
    NotAFile,
    ChangedMeanwhile,
    HoldsKeys,
    Rebuilt,
    DiskFull,
}

#[derive(Debug)]
struct Group {
    why: Why,
    /// The first ones of it are in the copy.
    partly: bool,
    first: PathBuf,
    count: usize,
    bytes: u64,
}

/// Collects what is missing, so that a thousand files with one reason make
/// one sentence.
#[derive(Debug, Default)]
pub(crate) struct Missing {
    groups: Vec<Group>,
    said: Vec<String>,
}

impl Missing {
    pub(crate) fn add(&mut self, path: &Path, why: Why, bytes: u64) {
        self.group(path, why, bytes, false);
    }

    /// The rest of a folder, when only some of it could be kept.
    pub(crate) fn add_rest(&mut self, path: &Path, why: Why, partly: bool) {
        self.group(path, why, 0, partly);
    }

    fn group(&mut self, path: &Path, why: Why, bytes: u64, partly: bool) {
        let same = self.groups.iter_mut().find(|g| (g.why, g.partly) == (why, partly));
        if let Some(group) = same {
            group.count += usize::from(group.first != path);
            group.bytes = group.bytes.max(bytes);
        } else {
            self.groups.push(Group { why, partly, first: path.to_owned(), count: 1, bytes });
        }
    }

    pub(crate) fn say(&mut self, sentence: String) {
        if !self.said.contains(&sentence) {
            self.said.push(sentence);
        }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.groups.is_empty() && self.said.is_empty()
    }

    /// Grows with everything that is added.
    pub(crate) fn count(&self) -> usize {
        self.said.len() + self.groups.iter().map(|g| g.count).sum::<usize>()
    }

    /// What a person would want to know is gone, in a few words: the first of
    /// it, and how many more. Not what tools make again, and nothing that the
    /// command only changes or that never held anything.
    pub(crate) fn lost(&self, project: Option<&Path>) -> Option<String> {
        let is_lost = |group: &&Group| {
            matches!(
                group.why,
                Why::TooBig | Why::TooMany | Why::TooSlow | Why::Unreadable | Why::DiskFull
            )
        };
        let lost = || self.groups.iter().filter(is_lost);
        let first = lost().next()?;
        let name = short(&first.first, project);
        let name = if first.partly { format!("the rest of {name}") } else { name };
        Some(match lost().map(|group| group.count).sum::<usize>() {
            0 | 1 => name,
            count => format!("{name} and {} more", grouped(count - 1)),
        })
    }

    /// One sentence for each reason. Names are shown from `project`.
    pub(crate) fn sentences(self, project: Option<&Path>, budget: &crate::Budget) -> Vec<String> {
        let one = |group: &Group| {
            let name = short(&group.first, project);
            let (name, was) = match group.count {
                _ if group.partly => (format!("The rest of {name}"), "was"),
                1 => (name, "was"),
                2 => (format!("{name} and one more"), "were"),
                count => (format!("{name} and {} more", grouped(count - 1)), "were"),
            };
            let many = group.count > 1;
            match group.why {
                Why::TooBig => format!(
                    "{name} {was} not kept: too big ({}). rv keeps up to {} before a command.",
                    size(group.bytes),
                    size(budget.bytes)
                ),
                Why::TooMany => format!(
                    "{name} {was} not kept: rv keeps up to {} files before a command.",
                    grouped(budget.entries)
                ),
                Why::TooSlow => format!("{name} {was} not kept: copying took too long."),
                Why::Unreadable => {
                    format!(
                        "{name} {was} not kept: rv may not read {}.",
                        if many { "them" } else { "it" }
                    )
                }
                Why::NotAFile => {
                    format!("{name} {was} not kept: a socket, a pipe or a device is no file.")
                }
                Why::ChangedMeanwhile => format!(
                    "{name} changed while rv copied it, so the copy may be half old and half new."
                ),
                Why::HoldsKeys if many => format!(
                    "{name} were not kept: they hold keys, and the command only changes them."
                ),
                Why::HoldsKeys => {
                    format!("{name} was not kept: it holds keys, and the command only changes it.")
                }
                Why::Rebuilt if many => {
                    format!("{name} were not kept: they are large, and your tools make them again.")
                }
                Why::Rebuilt => {
                    format!("{name} was not kept: it is large, and your tools make it again.")
                }
                Why::DiskFull => format!("{name} {was} not kept: the disk is almost full."),
            }
        };
        self.groups.iter().map(one).chain(self.said).collect()
    }
}

/// A path as a person would say it: from the project when it is in it.
pub(crate) fn short(path: &Path, project: Option<&Path>) -> String {
    let inside =
        project.and_then(|p| path.strip_prefix(p).ok()).filter(|p| !p.as_os_str().is_empty());
    // A name can hold a line break or an escape; it must not reach a terminal.
    inside.unwrap_or(path).display().to_string().replace(|c: char| c.is_control(), "?")
}

/// `1,203`
pub(crate) fn grouped(number: usize) -> String {
    let digits = number.to_string();
    let first = digits.len() % 3;
    let mut out = digits.get(..first).unwrap_or("").to_owned();
    for (at, digit) in digits.chars().enumerate().skip(first) {
        if !out.is_empty() && (at - first).is_multiple_of(3) {
            out.push(',');
        }
        out.push(digit);
    }
    out
}

/// `512 MB`
pub(crate) fn size(bytes: u64) -> String {
    let (mut left, mut unit) = (bytes, "bytes");
    for next in ["KB", "MB", "GB", "TB"] {
        if left < 1024 {
            break;
        }
        left /= 1024;
        unit = next;
    }
    format!("{left} {unit}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Budget;

    #[test]
    fn one_reason_is_one_sentence() {
        let mut missing = Missing::default();
        for name in ["a.bin", "b.bin", "c.bin"] {
            missing.add(&Path::new("/p").join(name), Why::TooBig, 3 << 30);
        }
        missing.add(Path::new("/p/a\u{1b}[2Jb"), Why::Unreadable, 0);
        assert_eq!(
            missing.sentences(Some(Path::new("/p")), &Budget::default()),
            [
                "a.bin and 2 more were not kept: too big (3 GB). rv keeps up to 512 MB before a command.",
                "a?[2Jb was not kept: rv may not read it.",
            ]
        );
    }

    #[test]
    fn what_is_lost_is_named_in_a_few_words() {
        let mut missing = Missing::default();
        let project = Some(Path::new("/p"));
        missing.add(Path::new("/p/node_modules"), Why::Rebuilt, 0);
        missing.add(Path::new("/p/.env"), Why::HoldsKeys, 0);
        missing.add(Path::new("/p/s"), Why::NotAFile, 0);
        assert_eq!(missing.lost(project), None);
        missing.add(Path::new("/p/a.bin"), Why::TooBig, 3 << 30);
        assert_eq!(missing.lost(project).unwrap(), "a.bin");
        missing.add(Path::new("/p/b.bin"), Why::TooBig, 3 << 30);
        missing.add(Path::new("/p/c"), Why::Unreadable, 0);
        assert_eq!(missing.lost(project).unwrap(), "a.bin and 2 more");
        let mut missing = Missing::default();
        missing.add_rest(Path::new("/p/many"), Why::TooMany, true);
        assert_eq!(missing.lost(project).unwrap(), "the rest of many");
    }

    #[test]
    fn numbers_are_grouped() {
        assert_eq!((grouped(7).as_str(), grouped(50_000).as_str()), ("7", "50,000"));
        assert_eq!((grouped(100).as_str(), grouped(1_234_567).as_str()), ("100", "1,234,567"));
        assert_eq!((size(12).as_str(), size(5 << 20).as_str()), ("12 bytes", "5 MB"));
    }
}
