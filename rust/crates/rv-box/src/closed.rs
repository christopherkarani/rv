//! Files of data in which rv can see a key and not take it out: a database, or
//! an archive with a `.env` in it. The box does not get them.

use std::fs::File;
use std::io::{Read as _, Seek as _, SeekFrom};
use std::path::Path;

use crate::{mask, private_key};

const DATABASE: &[u8] = b"SQLite format 3\0";
const ARCHIVE: &[u8] = b"PK\x03\x04";
/// How much of a database is read at once.
const STEP: usize = 1024 * 1024;
/// Longer than any key: what a step reads again of the one before it.
const OVERLAP: usize = 1024;
/// An archive has its list of names at its end.
const NAMES: u64 = 4 * 1024 * 1024;

/// Whether a file that is no text holds a key.
pub(crate) fn has_keys(path: &Path) -> bool {
    let Ok(mut file) = File::open(path) else { return false };
    let mut start = [0; 16];
    if file.read_exact(&mut start).is_err() {
        return false;
    }
    if start.starts_with(DATABASE) {
        file.rewind().is_ok_and(|()| in_a_database(&file))
    } else {
        start.starts_with(ARCHIVE) && in_an_archive(&mut file)
    }
}

/// A database has its texts as they are. A random word in one that has a table
/// or a column for keys is one of them.
fn in_a_database(file: &File) -> bool {
    let mut bytes = Vec::with_capacity(STEP + OVERLAP);
    let (mut is_for_keys, mut has_random) = (false, false);
    loop {
        let read = file.take(STEP as u64).read_to_end(&mut bytes).unwrap_or(0);
        let runs = bytes.split(|b| !(0x20..0x7f).contains(b)).filter(|run| run.len() >= 16);
        for run in runs.filter_map(|run| std::str::from_utf8(run).ok()) {
            is_for_keys |= mask::makes_a_place_for_keys(run);
            let (is_known, is_random) = mask::random_in_data(run);
            has_random |= is_random;
            if is_known || (is_for_keys && has_random) {
                return true;
            }
        }
        if read < STEP {
            return false;
        }
        bytes.drain(..bytes.len().saturating_sub(OVERLAP));
    }
}

/// Whether a file by such a name would have its keys taken out, or stay out.
fn in_an_archive(file: &mut File) -> bool {
    /// Before each entry of the list, and how far behind it the name is.
    const ENTRY: &[u8] = b"PK\x01\x02";
    const LENGTH: usize = 28;
    const NAME: usize = 46;
    let length = file.metadata().map_or(0, |meta| meta.len());
    let mut bytes = Vec::new();
    let read = file
        .seek(SeekFrom::Start(length.saturating_sub(NAMES)))
        .and_then(|_| file.read_to_end(&mut bytes));
    read.is_ok()
        && memchr::memmem::find_iter(&bytes, ENTRY).any(|at| {
            let number = |at: usize| usize::from(bytes.get(at).copied().unwrap_or(0));
            let length = number(at + LENGTH) | number(at + LENGTH + 1) << 8;
            let name = bytes.get(at + NAME..at + NAME + length).unwrap_or(&[]);
            let name = String::from_utf8_lossy(name);
            let name = Path::new(&*name);
            mask::kind(name).is_some() || private_key::is_called_one(name)
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    const KEY: &str = "a1B2c3D4e5F6g7H8i9J0k1L2";

    fn has(bytes: &[u8]) -> bool {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("file");
        std::fs::write(&path, bytes).unwrap();
        has_keys(&path)
    }

    #[test]
    fn a_database_with_keys_is_told_from_another() {
        let made = |table: &str, value: &str| {
            let pad = "\0".repeat(STEP - 40);
            has(format!("SQLite format 3\0\x01{table}\0{pad}\0{value}\x02").as_bytes())
        };
        let users = "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT)";
        assert!(made("CREATE TABLE api_keys(k)", KEY));
        assert!(made("CREATE TABLE users(name TEXT, session_token TEXT)", KEY));
        assert!(made(users, &format!("ghp_{KEY}")));
        assert!(!made(users, KEY));
        assert!(!made("CREATE TABLE api_keys(k)", "nothing to see in here"));
    }

    #[test]
    fn an_archive_is_judged_by_the_names_in_it() {
        let made = |name: &str| {
            let mut bytes = b"PK\x03\x04 packed packed packed PK\x01\x02".to_vec();
            bytes.extend([0; 24]);
            bytes.extend([u8::try_from(name.len()).unwrap(), 0]);
            bytes.extend([0; 16]);
            bytes.extend(name.as_bytes());
            has(&bytes)
        };
        assert!(made(".env") && made("site/.env.production") && made("home/id_ed25519"));
        assert!(!made("src/main.rs") && !made(".env.example") && !has(b"PK\x03\x04"));
    }
}
