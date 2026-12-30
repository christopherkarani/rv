//! OpenCode's sign-ins from the home of earlier rv.
//!
//! OpenCode keeps its own sign-ins in its database, with the chats. When the
//! one home of earlier rv goes aside, its chats must reach no box, but its
//! sign-ins should reach every project. So until a box has shared them, an
//! OpenCode box gets the database for a moment, under another name in its
//! notes: rv in there takes the sign-in rows out of it by SQL before OpenCode
//! starts, and the rv outside takes the database away again before the agent
//! may start.
//! rv out here only gives the file another name; it opens nothing in it.

use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};

use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags};

use crate::talk::Talk;

const BELOW: [&str; 3] = [".local", "share", "opencode"];
const ENDINGS: [&str; 2] = ["-wal", "-shm"];

/// Lends the newest database of a home that went aside to the box. Whether
/// there was one.
#[must_use]
pub fn lend(aside: &Path, talk: &Talk) -> bool {
    let Some(at) = open(aside) else { return false };
    let Some(name) = newest(&at) else { return false };
    let to = talk.opencode_before();
    let Some(folder) = to.parent().and_then(|folder| open_dir(folder, None)) else { return false };
    let mine = to.file_name().unwrap_or_default().to_string_lossy().into_owned();
    take_back(talk);
    if rustix::fs::linkat(&at, &name, &folder, &mine, AtFlags::empty()).is_err() {
        return false;
    }
    // The newest changes may still be in its log.
    let log = format!("{name}-wal");
    if is_file(&at, &log) {
        let _ = rustix::fs::linkat(&at, &log, &folder, format!("{mine}-wal"), AtFlags::empty());
    }
    true
}

/// Before the agent may start, whatever the box did with it.
pub fn take_back(talk: &Talk) {
    let path = talk.opencode_before();
    let _ = std::fs::remove_file(&path);
    for ending in ENDINGS {
        let mut name = path.clone().into_os_string();
        name.push(ending);
        let _ = std::fs::remove_file(PathBuf::from(name));
    }
}

fn open_dir(path: &Path, at: Option<&OwnedFd>) -> Option<OwnedFd> {
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    match at {
        Some(at) => rustix::fs::openat(at, path, flags, Mode::empty()).ok(),
        None => rustix::fs::open(path, flags, Mode::empty()).ok(),
    }
}

/// OpenCode's folder in the home, by each name in the one before, so that
/// none of them is a link.
fn open(home: &Path) -> Option<OwnedFd> {
    let mut at = open_dir(home, None)?;
    for name in BELOW {
        at = open_dir(Path::new(name), Some(&at))?;
    }
    Some(at)
}

fn is_file(at: &OwnedFd, name: &str) -> bool {
    rustix::fs::statat(at, name, AtFlags::SYMLINK_NOFOLLOW)
        .is_ok_and(|stat| FileType::from_raw_mode(stat.st_mode) == FileType::RegularFile)
}

/// `opencode.db`, or the database of another seat that changed last.
fn newest(at: &OwnedFd) -> Option<String> {
    let names = Dir::read_from(at).ok()?.filter_map(std::result::Result::ok);
    let names = names.filter_map(|entry| entry.file_name().to_str().ok().map(str::to_owned));
    let databases = names.filter(|name| name.starts_with("opencode") && name.ends_with(".db"));
    let touched = |name: &String| {
        [name.clone(), format!("{name}-wal")]
            .iter()
            .filter_map(|one| rustix::fs::statat(at, one, AtFlags::SYMLINK_NOFOLLOW).ok())
            .map(|stat| (stat.st_mtime, stat.st_mtime_nsec))
            .max()
    };
    databases.filter(|name| is_file(at, name)).max_by_key(touched)
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::{MetadataExt as _, symlink};

    use super::*;

    #[test]
    fn the_newest_database_is_lent_and_taken_back() {
        let folder = tempfile::tempdir().unwrap();
        let aside = folder.path().join("aside");
        let opencode = aside.join(".local/share/opencode");
        std::fs::create_dir_all(&opencode).unwrap();
        std::fs::write(opencode.join("opencode.db"), "one").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(opencode.join("opencode-2.db"), "two").unwrap();
        std::fs::write(opencode.join("opencode-2.db-wal"), "log").unwrap();
        std::fs::write(opencode.join("sign-ins.db"), "not a database of chats").unwrap();
        let talk = Talk::at(folder.path().join("talk"));
        std::fs::create_dir(folder.path().join("talk")).unwrap();
        assert!(lend(&aside, &talk));
        let lent = talk.opencode_before();
        let ino = |path: &Path| path.metadata().unwrap().ino();
        assert_eq!(ino(&lent), ino(&opencode.join("opencode-2.db")));
        assert!(folder.path().join("talk/opencode-before.db-wal").exists());
        take_back(&talk);
        assert!(!lent.exists() && !folder.path().join("talk/opencode-before.db-wal").exists());
        // The home that went aside keeps all of it.
        assert!(opencode.join("opencode-2.db").exists());
    }

    #[test]
    fn nothing_behind_a_link_is_lent() {
        let folder = tempfile::tempdir().unwrap();
        let real = folder.path().join("real");
        std::fs::create_dir_all(&real).unwrap();
        std::fs::write(real.join("opencode.db"), "the person's").unwrap();
        let aside = folder.path().join("aside");
        std::fs::create_dir_all(aside.join(".local/share")).unwrap();
        symlink(&real, aside.join(".local/share/opencode")).unwrap();
        let talk = Talk::at(folder.path().join("talk"));
        std::fs::create_dir(folder.path().join("talk")).unwrap();
        assert!(!lend(&aside, &talk));
        std::fs::remove_file(aside.join(".local/share/opencode")).unwrap();
        std::fs::create_dir(aside.join(".local/share/opencode")).unwrap();
        symlink(real.join("opencode.db"), aside.join(".local/share/opencode/opencode.db")).unwrap();
        assert!(!lend(&aside, &talk));
        assert!(!talk.opencode_before().exists());
    }
}
