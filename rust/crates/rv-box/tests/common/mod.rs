//! A home folder with a project in it, and copies of the project.

#![allow(dead_code, reason = "every test file uses a part of this")]

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;

use rv_box::ProjectCopy;
use rv_box::home::{Homecoming, Landed, Landing};
use rv_core::Host;
use rv_keys::Loan;
use rv_undo::Keeper;

pub struct World {
    _folder: tempfile::TempDir,
    pub home: PathBuf,
    pub project: PathBuf,
}

impl World {
    /// A Git project with one commit.
    pub fn new() -> Self {
        let world = Self::without_git();
        git(&world.project, &["init", "-q", "-b", "main"]);
        put(&world.project, "README.md", "hello\n");
        git(&world.project, &["add", "-A"]);
        git(&world.project, &["commit", "-qm", "first"]);
        world
    }

    pub fn without_git() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let home = folder.path().canonicalize().unwrap().join("home");
        let project = home.join("project");
        std::fs::create_dir_all(&project).unwrap();
        Self { _folder: folder, home, project }
    }

    pub fn copy(&self) -> (ProjectCopy, Vec<Loan>) {
        self.copy_of(&self.project)
    }

    pub fn copy_of(&self, project: &Path) -> (ProjectCopy, Vec<Loan>) {
        self.try_copy_of(project).unwrap()
    }

    pub fn try_copy_of(&self, project: &Path) -> rv_core::Result<(ProjectCopy, Vec<Loan>)> {
        let copies = self.home.join(".rv2/box/copies");
        std::fs::create_dir_all(&copies).unwrap();
        let folder = tempfile::Builder::new().tempdir_in(copies).unwrap().keep();
        ProjectCopy::make(project, &folder)
    }

    pub fn keeper(&self) -> Keeper {
        Keeper::at(self.home.join(".rv2/undo")).with_home(&self.home).started_in(&self.project)
    }

    pub fn held(&self) -> PathBuf {
        self.home.join(".rv2/box/held")
    }

    /// Brings everything home, and says yes to these.
    pub fn land(&self, copy: &ProjectCopy, yes: &[&str]) -> Landed {
        self.try_land(copy, yes).unwrap()
    }

    pub fn try_land(&self, copy: &ProjectCopy, yes: &[&str]) -> rv_core::Result<Landed> {
        let mut home = Homecoming::look(copy)?;
        for path in yes {
            home.let_in(Path::new(path));
        }
        self.land_now(home, copy)
    }

    pub fn land_now(&self, home: Homecoming, copy: &ProjectCopy) -> rv_core::Result<Landed> {
        let (keeper, held) = (self.keeper(), self.held());
        let landing =
            Landing { keeper: &keeper, host: Host::Claude, command: "rv claude", held: &held };
        home.land(copy, &landing)
    }

    /// Changes files in the box, and removes those without a text.
    pub fn boxed(copy: &ProjectCopy, files: &[(&str, Option<&str>)]) {
        change(&copy.work, files);
    }
}

pub fn change(root: &Path, files: &[(&str, Option<&str>)]) {
    // The next change is later than the last one on any disk's clock.
    std::thread::sleep(std::time::Duration::from_millis(12));
    for (name, text) in files {
        match text {
            Some(text) => put(root, name, text),
            None => std::fs::remove_file(root.join(name)).unwrap(),
        }
    }
}

pub fn put(root: &Path, name: &str, text: impl AsRef<[u8]>) {
    let path = root.join(name);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

pub fn read(root: &Path, name: &str) -> String {
    let bytes = std::fs::read(root.join(name)).unwrap_or_else(|why| panic!("{name}: {why}"));
    String::from_utf8_lossy(&bytes).into_owned()
}

/// Everything below a folder, without what is in `.git`.
pub fn names(root: &Path) -> Vec<String> {
    let mut found = Vec::new();
    let mut folders = vec![root.to_path_buf()];
    while let Some(folder) = folders.pop() {
        for entry in std::fs::read_dir(folder).unwrap() {
            let entry = entry.unwrap();
            let name = entry.path().strip_prefix(root).unwrap().display().to_string();
            if entry.file_type().unwrap().is_dir() && name != ".git" {
                folders.push(entry.path());
            }
            found.push(name);
        }
    }
    found.sort();
    found
}

/// The files outside `.git`, and what is in them.
pub fn files(root: &Path) -> BTreeMap<String, Vec<u8>> {
    let is_file = |name: &String| root.join(name).symlink_metadata().unwrap().is_file();
    let names = names(root).into_iter().filter(is_file);
    names.map(|name| (name.clone(), std::fs::read(root.join(&name)).unwrap())).collect()
}

/// Runs the person's Git, without this computer's own settings.
pub fn git(folder: &Path, words: &[&str]) -> String {
    let output = Command::new("git")
        .arg("-C")
        .arg(folder)
        .args(["-c", "commit.gpgsign=false"])
        .args(words)
        .envs([("GIT_CONFIG_GLOBAL", "/dev/null"), ("GIT_CONFIG_NOSYSTEM", "1")])
        .envs(["AUTHOR", "COMMITTER"].map(|who| (format!("GIT_{who}_NAME"), "Test")))
        .envs(["AUTHOR", "COMMITTER"].map(|who| (format!("GIT_{who}_EMAIL"), "test@localhost")))
        .output()
        .unwrap();
    assert!(output.status.success(), "{words:?}: {}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap()
}
