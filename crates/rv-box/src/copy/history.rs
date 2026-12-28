//! Git's history, copied while Git is at work in it.
//!
//! Git packs a history by itself after a commit or a fetch, and another agent
//! may commit while a box starts. Files then go while rv copies them, and what
//! was in them is somewhere else.
//!
//! One order of work makes the copy whole. Git writes an object before the
//! name that leads to it, and a pack before it deletes what it took into the
//! pack. So rv copies the names first, then the single objects, then the
//! packs: what is gone from one is in the next.

use std::ffi::OsStr;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::time::Duration;

use rv_core::{Error, Result};

use super::{Coming, one};
use crate::tree::{self, Take, Tree, What};

/// How often rv looks for new packs when the old ones go meanwhile.
const TRIES: u32 = 8;

/// Where a project's history is.
pub(super) struct History {
    /// The folder that holds `packed-refs`.
    common: PathBuf,
    /// Its objects, and those of repositories that it borrows from.
    pub(super) objects: Vec<PathBuf>,
}

impl History {
    /// `common` is the Git folder that all checkouts of a project share.
    pub(super) fn of(common: PathBuf) -> Self {
        let own = common.join("objects");
        let borrowed = std::fs::read_to_string(own.join("info/alternates")).unwrap_or_default();
        let borrowed = borrowed.lines().map(|line| own.join(line)).filter(|from| from.is_dir());
        let objects = std::iter::once(own.clone()).chain(borrowed).collect();
        Self { common, objects }
    }

    /// Brings two copies up to date, whose names were copied before this.
    /// `gone` are files that went while they were.
    pub(super) fn complete(&self, gone: &[PathBuf], sides: [&Path; 2]) -> Result<()> {
        let to = Path::new(".git/objects");
        let is_ours = |side: &Path| {
            let there = tree::look(&side.join(to)).ok().flatten();
            there.is_some_and(|there| there.what == What::Folder)
        };
        if !sides.into_iter().all(is_ours) {
            return Ok(());
        }
        let copies = Copies { sides, clones: AtomicBool::new(true) };
        // Git writes them here before it deletes the files with the names. When it
        // does that for the first time, this one may not have been there yet, and
        // the files not any more.
        copies.again(&self.common.join("packed-refs"), Path::new(".git/packed-refs"))?;
        for objects in &self.objects {
            let single = tree::read(objects, |path, _, _| {
                if is_pack(path) || path == Path::new("info") { Take::Nothing } else { Take::All }
            })?;
            copies.bring(objects, &single)?;
        }
        let mut is_torn = gone.iter().any(|name| name.starts_with(to.join("pack")));
        for objects in &self.objects {
            let mut tries = 0;
            loop {
                let packs =
                    tree::read(
                        objects,
                        |path, _, _| {
                            if is_pack(path) { Take::All } else { Take::Nothing }
                        },
                    )?;
                if copies.bring(objects, &packs)? {
                    break;
                }
                is_torn = true;
                tries += 1;
                if tries == TRIES {
                    return Err(Error::NotHere(
                        "Git is tidying up this project's history. Try again in a minute."
                            .to_owned(),
                    ));
                }
                std::thread::sleep(Duration::from_millis(50) * tries);
            }
        }
        if is_torn {
            copies.mend(to)?;
        }
        Ok(())
    }
}

fn is_pack(path: &Path) -> bool {
    path.starts_with("pack")
}

struct Copies<'a> {
    sides: [&'a Path; 2],
    clones: AtomicBool,
}

impl Copies<'_> {
    /// Copies what is not there yet. `false` when a file went meanwhile.
    fn bring(&self, objects: &Path, found: &Tree) -> Result<bool> {
        let mut is_whole = true;
        for (name, seen) in found {
            let to = Path::new(".git/objects").join(name);
            let has = |side: &Path| side.join(&to).symlink_metadata().is_ok();
            if seen.what != What::File || self.sides.into_iter().all(has) {
                continue;
            }
            let file = Coming { from: objects.join(name), seen: seen.clone(), text: None };
            is_whole &= self.put(&file, &to)?;
        }
        Ok(is_whole)
    }

    /// Copies one file over what is there. It may be absent.
    fn again(&self, from: &Path, to: &Path) -> Result<()> {
        let Some(seen) = tree::look(from).map_err(Error::file("Reading", from))? else {
            return Ok(());
        };
        self.put(&Coming { from: from.to_owned(), seen, text: None }, to).map(|_| ())
    }

    /// `false` when the file is not there any more.
    fn put(&self, file: &Coming, to: &Path) -> Result<bool> {
        let [before, work] = self.sides.map(|side| side.join(to));
        for place in [&before, &work] {
            remove(place).map_err(Error::file("Copying", place))?;
        }
        match one(file, None, &before, &work, &self.clones) {
            Ok(_) => Ok(true),
            Err(why) if tree::is_absent(&why) => {
                for place in [&before, &work] {
                    remove(place).map_err(Error::file("Copying", place))?;
                }
                Ok(false)
            }
            Err(why) => Err(Error::file("Copying", &file.from)(why)),
        }
    }

    /// Takes out packs of which a part is missing, and the lists that name
    /// packs. Git makes the lists again.
    fn mend(&self, objects: &Path) -> Result<()> {
        for side in self.sides {
            let folder = side.join(objects).join("pack");
            let found = tree::read(&folder, |_, _, _| Take::Alone)?;
            for name in found.keys() {
                let has = |end: &str| found.contains_key(&name.with_extension(end));
                let is_list = name.as_os_str().as_encoded_bytes().starts_with(b"multi-pack-index");
                let is_part = name.extension() != Some(OsStr::new("keep"));
                if is_list || is_part && !(has("pack") && has("idx")) {
                    let place = folder.join(name);
                    remove(&place).map_err(Error::file("Copying", &place))?;
                }
            }
        }
        Ok(())
    }
}

/// Whether a file that could not be copied is there no more.
pub(super) fn is_gone(path: &Path) -> bool {
    matches!(tree::look(path), Ok(None))
}

pub(super) fn remove(path: &Path) -> io::Result<()> {
    match std::fs::remove_file(path) {
        Err(why) if !tree::is_absent(&why) => Err(why),
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::*;

    fn git(folder: &Path, words: &[&str]) -> String {
        let output = Command::new("git")
            .arg("-C")
            .arg(folder)
            .args(["-c", "user.name=Sam", "-c", "user.email=sam@example.com"])
            .args(words)
            .output()
            .unwrap();
        assert!(output.status.success(), "{words:?}: {output:?}");
        String::from_utf8(output.stdout).unwrap()
    }

    #[test]
    fn a_branch_that_git_packed_for_the_first_time_meanwhile_is_there() {
        let folder = tempfile::tempdir().unwrap();
        let [project, before, work] =
            ["project", "before", "work"].map(|name| folder.path().join(name));
        for place in [&project, &before, &work] {
            std::fs::create_dir(place).unwrap();
            git(place, &["init", "-q", "-b", "main"]);
        }
        git(&project, &["commit", "-q", "--allow-empty", "-m", "one"]);
        // rv read the project's names when the list was not there yet, and the
        // folder of the branches when the branch was gone from it.
        assert!(!project.join(".git/packed-refs").exists());
        git(&project, &["pack-refs", "--all", "--prune"]);
        assert!(!project.join(".git/refs/heads/main").exists());
        History::of(project.join(".git")).complete(&[], [&before, &work]).unwrap();
        for side in [&before, &work] {
            assert_eq!(git(side, &["log", "--format=%s", "main"]), "one\n");
            git(side, &["fsck", "--strict"]);
        }
    }
}
