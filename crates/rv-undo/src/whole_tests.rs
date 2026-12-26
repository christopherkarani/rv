//! Folders that are copied in one go, on any system. A Mac does it itself; here
//! `cp` acts as if.
#![allow(clippy::unwrap_used, clippy::panic, reason = "tests")]
#![allow(clippy::duplicate_mod, reason = "each file of tests brings its own")]

#[path = "../tests/attacks.rs"]
mod attacks;
#[path = "../tests/common/mod.rs"]
mod common;
#[path = "../tests/in_case.rs"]
mod in_case;
#[path = "../tests/kept.rs"]
mod kept;
#[path = "../tests/round_trips.rs"]
mod round_trips;

use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::time::Duration;

use self::common::World;
use crate::{Budget, Copy};

/// What a Mac does: everything but the times of folders, and names of one file
/// become files of their own. In a folder with a file `refused` nothing is
/// made, as with a file that rv may not read. `changing.txt` is written to a moment
/// after it was copied, and `stray` comes along out of nowhere.
#[cfg(not(target_vendor = "apple"))]
pub(crate) fn pretend(
    from: &std::fs::File,
    folder: std::os::fd::BorrowedFd<'_>,
    name: &std::ffi::OsStr,
) -> std::io::Result<()> {
    use std::os::fd::{AsFd as _, AsRawFd as _};
    let place = |fd: std::os::fd::BorrowedFd<'_>| {
        std::fs::read_link(format!("/proc/self/fd/{}", fd.as_raw_fd()))
    };
    let (from, to) = (place(from.as_fd())?, place(folder)?.join(name));
    if to.symlink_metadata().is_ok() {
        return Err(std::io::ErrorKind::AlreadyExists.into());
    }
    if below(&from).iter().any(|path| path.ends_with("refused")) {
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    let done = std::process::Command::new("cp")
        .args(["-a", "--no-preserve=links", "--"])
        .args([&from, &to])
        .stderr(std::process::Stdio::null())
        .status()?;
    if !done.success() {
        // A file in there that may not be read: a Mac makes nothing then.
        let _ = std::fs::remove_dir_all(&to).or_else(|_| std::fs::remove_file(&to));
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    for path in below(&to) {
        if path.is_dir() && !path.is_symlink() {
            std::fs::File::open(&path)?.set_modified(std::time::SystemTime::now())?;
        }
    }
    let changing = from.join("changing.txt");
    if changing.exists() && !from.iter().any(|part| part == ".rv2") {
        std::fs::write(changing, "written late\n")?;
        std::fs::write(to.join("stray"), "")?;
    }
    Ok(())
}

/// A folder and everything in it.
fn below(top: &Path) -> Vec<PathBuf> {
    let mut all = vec![top.to_owned()];
    let mut at = 0;
    while let Some(path) = all.get(at) {
        if path.is_dir() && !path.is_symlink() {
            let mut names: Vec<_> =
                path.read_dir().unwrap().map(|entry| entry.unwrap().path()).collect();
            names.sort();
            all.extend(names);
        }
        at += 1;
    }
    all
}

#[derive(Debug, PartialEq)]
struct Looks {
    path: PathBuf,
    mode: u32,
    time: (i64, i64),
    /// How many names a file has.
    names: Option<u64>,
    bytes: Vec<u8>,
}

fn looks(top: &Path) -> Vec<Looks> {
    let one = |path: PathBuf| {
        let meta = path.symlink_metadata().unwrap();
        let bytes = if meta.is_file() { std::fs::read(&path).unwrap() } else { Vec::new() };
        let names = meta.is_file().then(|| meta.nlink());
        // The time of a link is its own, and nobody sets it.
        let time = if meta.is_symlink() { (0, 0) } else { (meta.mtime(), meta.mtime_nsec()) };
        Looks { path, mode: meta.mode(), time, names, bytes }
    };
    below(top).into_iter().map(one).collect()
}

/// The names in the copy's folder `files/`.
fn stored(world: &World, copy: &Copy) -> Vec<String> {
    let files = world.keeper.folder().join(&copy.id).join("files");
    let entries = files.read_dir().unwrap();
    let mut names: Vec<String> =
        entries.map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
    names.sort();
    names
}

#[test]
fn a_folder_comes_back_as_it_was() {
    let world = World::empty();
    world.run(
        "mkdir -p lib/a/deep lib/b lib/empty lib/shut && cd lib && for n in $(seq 80); do \
         echo $n > a/$n; echo $n$n > a/deep/$n; echo $n > b/$n; done; : > a/nothing; \
         ln -s ../a/1 b/link; ln -s nowhere b/broken; echo two > b/one; ln b/one a/other; \
         echo x > shut/x; chmod 755 a/7; chmod 400 a/8; chmod 4711 a/9; chmod 555 shut; \
         chmod 700 b; touch -d 2020-02-02T02:02:02.5 a b/3 empty .",
    );
    let lib = world.project.join("lib");
    let before = looks(&lib);
    let copy = world.keep("rm -rf lib").unwrap();
    assert_eq!(copy.missing, Vec::<String>::new());
    // The file with two names is one file only by itself.
    assert_eq!(stored(&world, &copy), ["1", "w1"]);
    world.run("chmod 755 lib/shut; rm -rf lib");
    let back = world.undo(&copy);
    assert_eq!((back.files, back.folders, back.left.len()), (246, 6, 0), "{back:?}");
    assert_eq!(looks(&lib), before);

    // And once more, after that was undone itself.
    let taken = world.keeper.find(&back.replaced.unwrap()).unwrap();
    assert_eq!(world.undo(&taken).removed, 246);
    assert!(!lib.exists());
    world.undo(&copy);
    assert_eq!(looks(&lib), before);
}

#[test]
fn a_part_that_is_gone_comes_back_by_itself() {
    let world = World::empty();
    world.run(
        "mkdir -p lib/a lib/b && for n in $(seq 40); do echo $n | tee lib/a/$n > lib/b/$n; done",
    );
    let copy = world.keep("rm -rf lib").unwrap();
    assert_eq!(stored(&world, &copy), ["w1"]);
    world.run("rm lib/a/1* && echo mine > lib/b/2 && rm -r lib/b/3");
    let back = world.undo(&copy);
    assert_eq!((back.files, back.left.len()), (13, 0), "{back:?}");
    assert_eq!((world.read("lib/a/12"), world.read("lib/b/2")), ("12\n".into(), "2\n".into()));
}

/// What is not in the list is not in the copy, and a file that changed before
/// it was looked at is copied anew.
#[cfg(not(target_vendor = "apple"))]
#[test]
fn only_what_was_looked_at_comes_back() {
    let world = World::empty();
    world.run(
        "mkdir lib && for n in $(seq 40); do echo $n > lib/$n; done; echo early > lib/changing.txt",
    );
    let copy = world.keep("rm -rf lib").unwrap();
    assert_eq!(stored(&world, &copy).len(), 2);
    world.run("rm -rf lib");
    assert_eq!(world.undo(&copy).left, Vec::<String>::new());
    assert_eq!(world.read("lib/40"), "40\n");
    assert_eq!(world.read("lib/changing.txt"), "written late\n");
    assert_eq!(world.project.join("lib").read_dir().unwrap().count(), 41);
}

/// One file that rv may not read costs only the folders it is in.
#[cfg(not(target_vendor = "apple"))]
#[test]
fn a_folder_that_cannot_be_copied_whole_is_copied_in_parts() {
    let world = World::empty();
    world.run(
        "mkdir -p lib/a/x lib/b lib/c; for f in a/x a b c; do echo $f | tee lib/$f/{1..9}; done",
    );
    world.write("lib/a/refused", "x\n");
    let before = looks(&world.project.join("lib"));
    let copy = world.keep("rm -rf lib").unwrap();
    assert_eq!(copy.missing, Vec::<String>::new());
    assert_eq!(stored(&world, &copy).iter().filter(|name| name.starts_with('w')).count(), 3);
    world.run("rm -rf lib");
    assert_eq!(world.undo(&copy).left, Vec::<String>::new());
    assert_eq!(looks(&world.project.join("lib")), before);
}

/// What tools make again waits, and is not copied with the folder it is in.
#[test]
fn installed_packages_are_whole_or_not_there() {
    let world = World::empty();
    world.run(
        "for d in src node_modules/a node_modules/a/node_modules/b node_modules/a/.venv; do \
         mkdir -p web/$d; for n in $(seq 40); do echo $n > web/$d/$n; done; done",
    );
    let web = world.project.join("web");
    let before = looks(&web);
    let copy = world.keep("rm -rf web").unwrap();
    assert_eq!((copy.missing.len(), stored(&world, &copy)), (0, vec!["w1".into(), "w2".into()]));
    world.run("rm -rf web");
    world.undo(&copy);
    assert_eq!(looks(&web), before);

    let budget = Budget { quick: Duration::ZERO, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf web", budget).unwrap();
    assert_eq!(stored(&world, &copy), ["w1"]);
    world.run("rm -rf web");
    world.undo(&copy);
    assert!(world.exists("web/src/40") && !world.exists("web/node_modules"));
}

#[test]
fn a_shut_folder_does_not_stay_in_the_store() {
    let world = World::empty();
    world.run("mkdir -p lib/shut && echo x > lib/shut/x && chmod 500 lib/shut");
    let copy = world.keep("rm -rf lib").unwrap();
    let kept = world.keeper.folder().join(&copy.id);
    assert_eq!(kept.join("files/w1/shut").metadata().unwrap().permissions().mode() & 0o777, 0o500);
    crate::put::discard(&kept).unwrap();
    assert!(!kept.exists());
}
