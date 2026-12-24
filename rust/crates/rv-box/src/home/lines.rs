//! How many lines came and went.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use super::Lines;
use crate::hide::contents;

/// A larger file is counted as none.
const LARGEST: u64 = 4 * 1024 * 1024;

fn text(path: &Path) -> Vec<u8> {
    let text = contents(path, LARGEST).ok().flatten().unwrap_or_default();
    let is_binary = text.iter().take(8000).any(|byte| *byte == 0);
    if is_binary { Vec::new() } else { text }
}

pub(super) fn count(path: &Path) -> usize {
    text(path).split_inclusive(|byte| *byte == b'\n').count()
}

/// The lines that one file has and the other does not. A line that only
/// moved is neither.
pub(super) fn between(before: Option<PathBuf>, after: Option<PathBuf>) -> Lines {
    let (before, after) = (before.as_deref().map(text), after.as_deref().map(text));
    let mut counts: HashMap<&[u8], isize> = HashMap::new();
    for line in after.iter().flat_map(|text| text.split_inclusive(|byte| *byte == b'\n')) {
        *counts.entry(line).or_default() += 1;
    }
    for line in before.iter().flat_map(|text| text.split_inclusive(|byte| *byte == b'\n')) {
        *counts.entry(line).or_default() -= 1;
    }
    let of = |sign: isize| counts.values().map(|n| usize::try_from(n * sign).unwrap_or(0)).sum();
    Lines { added: of(1), removed: of(-1) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_are_counted_like_a_diff() {
        let folder = tempfile::tempdir().unwrap();
        let file = |name: &str, text: &[u8]| {
            std::fs::write(folder.path().join(name), text).unwrap();
            Some(folder.path().join(name))
        };
        let (one, two) = (file("a", b"a\nb\nc\n"), file("b", b"a\nB\nc\nc\n"));
        assert_eq!(between(one.clone(), two), Lines { added: 2, removed: 1 });
        assert_eq!(between(None, one.clone()), Lines { added: 3, removed: 0 });
        assert_eq!(between(one, None), Lines { added: 0, removed: 3 });
        assert_eq!(between(None, file("c", &[0, b'\n', b'\n'])), Lines::default());
    }
}
