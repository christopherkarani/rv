//! `rv claude` from the first word to the receipt, with an `msb` that boots
//! nothing and an agent that is a script.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

struct World {
    home: tempfile::TempDir,
}

fn sh(folder: &Path, line: &str) {
    let mut shell = Command::new("sh");
    shell.args(["-c", line]).current_dir(folder).env("GIT_CONFIG_GLOBAL", "/dev/null");
    let output = shell.output().unwrap();
    assert!(output.status.success(), "{line}: {output:?}");
}

fn program(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
    std::fs::set_permissions(path, PermissionsExt::from_mode(0o755)).unwrap();
}

impl World {
    /// A computer on which a box started before, with a project in `shop`.
    fn new() -> Self {
        let world = Self::first();
        std::fs::write(world.boxes("image"), rv_box::IMAGE).unwrap();
        world
    }

    fn first() -> Self {
        // A short path: sockets have to fit below it.
        let home = tempfile::tempdir_in("/tmp").unwrap();
        let root = home.path().join(".rv2");
        std::fs::create_dir_all(root.join("bin")).unwrap();
        std::fs::create_dir_all(root.join("box")).unwrap();
        // By another program: a file that this one has open for writing
        // cannot be started.
        std::fs::create_dir_all(root.join("lib")).unwrap();
        for to in ["bin/rv", "lib/rv-linux"] {
            let rv = env!("CARGO_BIN_EXE_rv");
            assert!(Command::new("cp").arg(rv).arg(root.join(to)).status().unwrap().success());
        }
        let msb = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/common/msb.sh");
        assert!(Command::new("cp").arg(msb).arg(root.join("lib/msb")).status().unwrap().success());
        std::fs::set_permissions(root.join("lib/msb"), PermissionsExt::from_mode(0o755)).unwrap();
        let world = Self { home };
        let shop = world.shop("");
        std::fs::create_dir(&shop).unwrap();
        sh(
            &shop,
            "git init -q -b main && git config user.name t && git config user.email t@example.com \
             && printf 'one\\n' > a.txt && printf 'two\\n' > b.txt && git add -A && git commit -qm 1",
        );
        world
    }

    fn shop(&self, name: &str) -> PathBuf {
        self.home.path().canonicalize().unwrap().join("shop").join(name)
    }

    fn boxes(&self, name: &str) -> PathBuf {
        self.home.path().join(".rv2/box").join(name)
    }

    /// What the agent does in the box: lines for a shell.
    fn agent(&self, script: &str) {
        let paths = rv_core::Paths::at(self.home.path().join(".rv2"), self.home.path());
        let home = rv_box::run::home(&paths, rv_core::Host::Claude).unwrap();
        program(&home.join(".local/bin/claude"), &format!("#!/bin/bash\n{script}\n"));
    }

    fn rv(&self, folder: &Path, line: &str) -> Command {
        let mut rv = Command::new(self.home.path().join(".rv2/bin/rv"));
        rv.args(line.split_whitespace()).current_dir(folder);
        rv.env("RV_TEST_MSB", "1").env("GIT_CONFIG_GLOBAL", "/dev/null");
        rv.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        rv
    }

    fn run(&self, line: &str) -> (String, Output) {
        let output = self.rv(&self.shop(""), line).output().unwrap();
        (String::from_utf8(output.stderr.clone()).unwrap(), output)
    }

    fn start(&self) -> Child {
        self.rv(&self.shop(""), "claude").spawn().unwrap()
    }

    fn runs(&self) -> Vec<PathBuf> {
        let folders = std::fs::read_dir(self.boxes("copies")).into_iter().flatten();
        folders.map(|entry| entry.unwrap().path()).collect()
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.shop(name)).unwrap_or_default()
    }
}

fn wait_for(what: &str, is_there: impl Fn() -> bool) {
    let start = Instant::now();
    while !is_there() {
        assert!(start.elapsed() < Duration::from_secs(20), "{what} did not happen");
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn work_comes_home_and_undo_takes_it_back() {
    let world = World::new();
    world.agent(
        "printf 'three\\n' >> a.txt; rm b.txt; mkdir src; echo new > src/new.txt; \
         printf '%s' \"$*\" > words.txt; echo said-by-the-agent; exit 3",
    );
    let (said, output) = world.run("claude --continue");
    println!("{said}");
    assert_eq!(output.status.code(), Some(3));
    assert_eq!(String::from_utf8_lossy(&output.stdout), "said-by-the-agent\n");
    assert_eq!(world.read("a.txt"), "one\nthree\n");
    assert_eq!(world.read("words.txt"), "--continue");
    assert!(!world.shop("b.txt").exists());
    assert!(said.contains("✓ rv claude · changed 4 files +3 −1 · "), "{said}");
    assert!(said.contains("landed in ~/shop · box stopped · rv2 undo takes it back"), "{said}");
    assert!(world.runs().is_empty());

    let undone = world.rv(&world.shop(""), "undo").output().unwrap();
    assert!(undone.status.success(), "{undone:?}");
    assert_eq!((&*world.read("a.txt"), &*world.read("b.txt")), ("one\n", "two\n"));
    assert!(!world.shop("src").exists());
}
