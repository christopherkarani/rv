//! Reads the lines of a file from its end, so that the newest entries of a
//! long log come at once.

use std::fs::File;
use std::io;
use std::os::unix::fs::FileExt as _;
use std::path::Path;

const STEP: u64 = 64 * 1024;

pub(crate) struct Backwards {
    file: File,
    /// Everything before this place in the file is not read yet.
    unread: u64,
    /// What was read and not given yet.
    read: Vec<u8>,
}

impl Backwards {
    pub(crate) fn open(path: &Path) -> io::Result<Self> {
        let file = File::open(path)?;
        let unread = file.metadata()?.len();
        Ok(Self { file, unread, read: Vec::new() })
    }

    fn read_more(&mut self) -> io::Result<()> {
        let from = self.unread.saturating_sub(STEP);
        let mut more = vec![0; usize::try_from(self.unread - from).unwrap_or(0)];
        self.file.read_exact_at(&mut more, from)?;
        self.unread = from;
        more.append(&mut self.read);
        self.read = more;
        Ok(())
    }
}

impl Iterator for Backwards {
    type Item = io::Result<Vec<u8>>;

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            if let Some(end) = self.read.iter().rposition(|b| *b == b'\n') {
                let line = self.read.split_off(end + 1);
                self.read.pop();
                if !line.is_empty() {
                    return Some(Ok(line));
                }
            } else if self.unread == 0 {
                let first = std::mem::take(&mut self.read);
                return (!first.is_empty()).then_some(Ok(first));
            } else if let Err(e) = self.read_more() {
                self.unread = 0;
                self.read.clear();
                return Some(Err(e));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_line_comes_once_and_the_last_one_first() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("x");
        let step = usize::try_from(STEP).unwrap();
        for lengths in
            [vec![], vec![1], vec![step], vec![step - 1, 1, 0, 3], vec![step * 3, 2, step + 1]]
        {
            for ending in ["", "\n"] {
                let lines: Vec<String> = lengths.iter().map(|l| "x".repeat(*l)).collect();
                std::fs::write(&path, lines.join("\n") + ending).unwrap();
                let got: Vec<usize> =
                    Backwards::open(&path).unwrap().map(|line| line.unwrap().len()).collect();
                let want: Vec<usize> = lengths.iter().rev().copied().filter(|l| *l > 0).collect();
                assert_eq!(got, want);
            }
        }
    }
}
