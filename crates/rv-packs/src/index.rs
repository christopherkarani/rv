//! Finds a program's rules by its name, in a table sorted when rv is built.

use crate::{PACKS, Pack, Tool};

/// The name under which rules about `>` and `>>` are kept.
pub(crate) const REDIRECT: &str = ">";

#[derive(Clone, Copy)]
pub(crate) struct Entry {
    name: &'static str,
    /// The sub-command that the name stands for.
    pub(crate) means: &'static str,
    pub(crate) pack: &'static Pack,
    pub(crate) tool: &'static Tool,
}

/// The rules for a program. `mkfs.ext4` and `git.exe` fall back to `mkfs` and
/// `git`, and `prisma@latest` to `prisma`, but `shutdown.sh` is no `shutdown`.
pub(crate) fn find(program: &str) -> &'static [Entry] {
    let exact = named(program);
    match program.split_once(['.', '@']) {
        Some((name, _)) if exact.is_empty() => {
            let entries = named(name);
            if entries.iter().any(|entry| entry.tool.is_common_word) { &[] } else { entries }
        }
        _ => exact,
    }
}

fn named(name: &str) -> &'static [Entry] {
    let from = TABLE.partition_point(|entry| entry.name < name);
    let rest = TABLE.get(from..).unwrap_or(&[]);
    let count = rest.iter().take_while(|entry| entry.name == name).count();
    rest.get(..count).unwrap_or(&[])
}

static TABLE: [Entry; count()] = sorted();

#[expect(clippy::indexing_slicing, reason = "it runs in the compiler")]
const fn count() -> usize {
    let (mut sum, mut pack) = (0, 0);
    while pack < PACKS.len() {
        let mut tool = 0;
        while tool < PACKS[pack].tools.len() {
            let found = &PACKS[pack].tools[tool];
            sum += found.names.len() + found.short_for.len();
            tool += 1;
        }
        pack += 1;
    }
    sum
}

#[expect(clippy::indexing_slicing, reason = "it runs in the compiler")]
const fn sorted() -> [Entry; count()] {
    let first = Entry { name: "", means: "", pack: &PACKS[0], tool: &PACKS[0].tools[0] };
    let mut table = [first; count()];
    let (mut filled, mut pack) = (0, 0);
    while pack < PACKS.len() {
        let mut tool = 0;
        while tool < PACKS[pack].tools.len() {
            let found = &PACKS[pack].tools[tool];
            let mut at = 0;
            while at < found.names.len() + found.short_for.len() {
                let (name, means) = if at < found.names.len() {
                    (found.names[at], "")
                } else {
                    found.short_for[at - found.names.len()]
                };
                let mut place = filled;
                while place > 0 && is_before(name, table[place - 1].name) {
                    table[place] = table[place - 1];
                    place -= 1;
                }
                table[place] = Entry { name, means, pack: &PACKS[pack], tool: found };
                filled += 1;
                at += 1;
            }
            tool += 1;
        }
        pack += 1;
    }
    table
}

#[expect(clippy::indexing_slicing, reason = "it runs in the compiler")]
const fn is_before(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    let mut at = 0;
    while at < a.len() && at < b.len() {
        if a[at] != b[at] {
            return a[at] < b[at];
        }
        at += 1;
    }
    a.len() < b.len()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn programs_are_found_by_name() {
        assert!(TABLE.is_sorted_by_key(|entry| entry.name));
        assert_eq!(find("git").len(), 1);
        assert_eq!(find("mkfs.xfs").first().unwrap().tool.names, ["mkfs"]);
        assert!(find("ls").is_empty() && find("").is_empty());
    }
}
