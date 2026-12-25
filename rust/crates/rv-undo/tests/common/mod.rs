//! A home folder, a project in it, and a keeper, all thrown away afterwards.
#![allow(
    dead_code,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::missing_panics_doc
)]

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs::Permissions;
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use jiff::Timestamp;
use rv_core::{Host, new_id};
use rv_undo::{Budget, Copy, Folders, Keeper, Loss, PutBack, losses};

/// A name that is hard to handle. A Mac's disk takes only text.
pub const ODD: &[u8] =
    if cfg!(target_vendor = "apple") { b"\x01\x1b[31m\x7f" } else { b"\xff\xfe not text" };

pub struct World {
    folder: tempfile::TempDir,
    pub home: PathBuf,
    pub project: PathBuf,
    pub keeper: Keeper,
}

/// One file, link or folder as a test compares it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Seen {
    File { mode: u32, bytes: Vec<u8> },
    Link(PathBuf),
    Folder { mode: u32 },
}

pub type Tree = BTreeMap<PathBuf, Seen>;

impl World {
    /// A home folder and an empty folder for a project.
    pub fn empty() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let home = folder.path().canonicalize().unwrap().join("home");
        let project = home.join("project");
        std::fs::create_dir_all(&project).unwrap();
        let keeper = Keeper::at(home.join(".rv2/undo")).with_home(&home);
        Self { folder, home, project, keeper }
    }

    /// The same with a Git project of two commits and a bit of everything.
    pub fn new() -> Self {
        static FIRST: std::sync::OnceLock<World> = std::sync::OnceLock::new();
        let first = FIRST.get_or_init(Self::build);
        let world = Self::empty();
        let from = first.project.join(".");
        let copied = Command::new("cp").arg("-a").args([&from, &world.project]).status();
        assert!(copied.unwrap().success());
        world
    }

    fn build() -> Self {
        let world = Self::empty();
        world.run(
            "git init -q -b main . && printf 'one\\n' > a.txt && printf 'two\\n' > b.txt \
             && mkdir -p src/deep && printf 'fn main() {}\\n' > src/main.rs \
             && printf 'x\\n' > src/deep/x.txt && ln -s a.txt link && ln -s nowhere broken \
             && printf '#!/bin/sh\\n' > run.sh && chmod 755 run.sh && printf 'out/\\n*.log\\n' > .gitignore \
             && git add -A && git commit -qm first \
             && printf 'more\\n' >> b.txt && printf 'late\\n' > late.txt && git add -A && git commit -qm second \
             && printf 'edited\\n' >> a.txt && printf 'staged\\n' >> b.txt && git add b.txt \
             && printf 'and edited\\n' >> b.txt && printf 'new\\n' > staged-new.txt && git add staged-new.txt \
             && printf 'unknown\\n' > unknown.txt && mkdir -p notes/empty out && printf 'n\\n' > notes/n.md \
             && printf 'built\\n' > out/app && printf 'log\\n' > debug.log && rm late.txt && chmod 700 notes",
        );
        world
    }

    pub fn path(&self) -> &Path {
        self.folder.path()
    }

    pub fn write(&self, name: impl AsRef<Path>, text: impl AsRef<[u8]>) -> PathBuf {
        let path = self.project.join(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, text).unwrap();
        path
    }

    pub fn read(&self, name: impl AsRef<Path>) -> String {
        String::from_utf8_lossy(&std::fs::read(self.project.join(name)).unwrap()).into_owned()
    }

    pub fn exists(&self, name: impl AsRef<Path>) -> bool {
        self.project.join(name).symlink_metadata().is_ok()
    }

    /// Runs a command in a shell in the project, as an agent would.
    pub fn try_run(&self, command: &str) -> Output {
        self.try_run_in(&self.project, command)
    }

    pub fn try_run_in(&self, folder: &Path, command: &str) -> Output {
        Command::new("bash")
            .args(["-c", command])
            .current_dir(folder)
            .env("HOME", &self.home)
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_EDITOR", "true")
            .envs(["AUTHOR", "COMMITTER"].map(|who| (format!("GIT_{who}_NAME"), "Test")))
            .envs(["AUTHOR", "COMMITTER"].map(|who| (format!("GIT_{who}_EMAIL"), "test@localhost")))
            .output()
            .unwrap()
    }

    #[track_caller]
    pub fn run(&self, command: &str) -> String {
        let done = self.try_run(command);
        assert!(done.status.success(), "{command}: {}", String::from_utf8_lossy(&done.stderr));
        String::from_utf8_lossy(&done.stdout).into_owned()
    }

    pub fn losses(&self, folder: &Path, command: &str) -> Vec<Loss> {
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        let known = Folders { start: folder, home: &self.home, project: Some(&self.project) };
        losses(&reading, &known)
    }

    /// Keeps what a command would take away, without running it.
    pub fn keep(&self, command: &str) -> Option<Copy> {
        self.keep_in(&self.project, command, Budget::default())
    }

    pub fn keep_in(&self, folder: &Path, command: &str, budget: Budget) -> Option<Copy> {
        let losses = self.losses(folder, command);
        let keeper = self.keeper.clone().started_in(folder);
        keeper.keep(&self.id(), Host::Claude, command, &losses, budget).unwrap()
    }

    /// The same for a command that also reaches files outside the project.
    /// These worlds are in a temporary folder themselves, where such files do
    /// not count.
    pub fn keep_outside(&self, command: &str) -> Option<Copy> {
        let losses = self.losses(&self.project, command);
        let keeper = self.keeper.clone().started_in(&self.home);
        keeper.keep(&self.id(), Host::Claude, command, &losses, Budget::default()).unwrap()
    }

    /// An id no copy has yet.
    pub fn id(&self) -> String {
        loop {
            let id = new_id(Timestamp::now());
            if !self.keeper.folder().join(&id).exists() {
                return id;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    }

    /// Keeps, and then runs the command.
    pub fn does(&self, command: &str) -> Option<Copy> {
        let copy = self.keep(command);
        self.run(command);
        copy
    }

    pub fn undo(&self, copy: &Copy) -> PutBack {
        self.keeper.put_back(&copy.id).unwrap()
    }

    /// Every file in the project except Git's own.
    pub fn tree(&self) -> Tree {
        tree(&self.project, &|path| path.file_name() != Some(OsStr::new(".git")))
    }

    /// Git's own files, byte for byte.
    pub fn git_data(&self) -> Tree {
        tree(&self.project.join(".git"), &|_| true)
    }

    /// Everything Git says about the project.
    pub fn git_state(&self) -> String {
        self.run(
            "git status --porcelain=v2 --branch --ignored; git for-each-ref; \
             git stash list --format='%H %gs'; git ls-files -s; true",
        )
    }

    /// Checks that a command takes something away, that undo brings it all
    /// back, and that undoing the undo does too.
    #[track_caller]
    pub fn round_trip(&self, command: &str) -> PutBack {
        let (tree, git) = (self.tree(), self.git_state());
        // `git status` may have refreshed the index just now.
        let data = self.git_data();
        let copy = self.keep(command).unwrap_or_else(|| panic!("{command}: nothing was kept"));
        assert!(data == self.git_data(), "{command}: keeping wrote into .git");
        assert_eq!(copy.missing, Vec::<String>::new(), "{command}");
        self.try_run(command);
        let (tree_after, git_after) = (self.tree(), self.git_state());
        assert!((&tree, &git) != (&tree_after, &git_after), "{command} did nothing");

        let back = self.undo(&copy);
        assert_eq!(back.left, Vec::<String>::new(), "{command}");
        same(&self.tree(), &tree, &format!("{command}, undone"));
        assert_eq!(self.git_state(), git, "{command}, undone");

        let replaced = back.replaced.clone().unwrap();
        let again = self.keeper.put_back(&replaced).unwrap();
        assert_eq!(again.left, Vec::<String>::new(), "{command}, undone twice");
        same(&self.tree(), &tree_after, &format!("{command}, undone twice"));
        assert_eq!(self.git_state(), git_after, "{command}, undone twice");

        let third = self.keeper.put_back(&again.replaced.unwrap()).unwrap();
        assert_eq!(third.left, Vec::<String>::new(), "{command}, undone three times");
        same(&self.tree(), &tree, &format!("{command}, undone three times"));
        assert_eq!(self.git_state(), git, "{command}, undone three times");
        back
    }
}

#[track_caller]
pub fn same(now: &Tree, want: &Tree, what: &str) {
    let all: std::collections::BTreeSet<_> = now.keys().chain(want.keys()).collect();
    let wrong: Vec<_> = all.into_iter().filter(|p| now.get(*p) != want.get(*p)).collect();
    if let Some(first) = wrong.first() {
        panic!("{what}: {wrong:?}\n now {:?}\nwant {:?}", now.get(*first), want.get(*first));
    }
}

pub fn tree(top: &Path, wanted: &dyn Fn(&Path) -> bool) -> Tree {
    let mut found = Tree::new();
    let mut waiting = vec![top.to_owned()];
    while let Some(folder) = waiting.pop() {
        for entry in std::fs::read_dir(&folder).unwrap().map(Result::unwrap) {
            let path = entry.path();
            if !wanted(&path) {
                continue;
            }
            let meta = path.symlink_metadata().unwrap();
            let mode = meta.permissions().mode() & 0o7777;
            let seen = if meta.is_symlink() {
                Seen::Link(path.read_link().unwrap())
            } else if meta.is_dir() {
                waiting.push(path.clone());
                Seen::Folder { mode }
            } else if meta.is_file() {
                Seen::File { mode, bytes: read_locked(&path, mode) }
            } else {
                continue;
            };
            found.insert(path.strip_prefix(top).unwrap().to_owned(), seen);
        }
    }
    found
}

/// Reads a file that even its owner may not.
fn read_locked(path: &Path, mode: u32) -> Vec<u8> {
    std::fs::read(path).unwrap_or_else(|_| {
        let set = |mode| std::fs::set_permissions(path, Permissions::from_mode(mode)).unwrap();
        set(0o400);
        let bytes = std::fs::read(path).unwrap();
        set(mode);
        bytes
    })
}

pub fn inode(path: &Path) -> u64 {
    path.symlink_metadata().unwrap().ino()
}
