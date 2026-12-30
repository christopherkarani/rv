//! A computer with an `msb` that boots nothing and an agent that is a script.

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

pub struct World {
    pub home: tempfile::TempDir,
}

pub fn sh(folder: &Path, line: &str) {
    let mut shell = Command::new("sh");
    shell.args(["-c", line]).current_dir(folder).env("GIT_CONFIG_GLOBAL", "/dev/null");
    let output = shell.output().unwrap();
    assert!(output.status.success(), "{line}: {output:?}");
}

/// A script that can be started. Another process writes it: a program that
/// another test starts at this moment would hold a file that this one has open,
/// and Linux starts no file that somebody still writes.
pub fn program(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let written = path.with_extension("text");
    std::fs::write(&written, text).unwrap();
    let mut install = Command::new("install");
    let made = install.args(["-m", "755"]).args([&written, path]).status().unwrap();
    assert!(made.success());
    std::fs::remove_file(written).unwrap();
}

impl World {
    /// A computer on which a box started before, with a project in `shop`.
    pub fn new() -> Self {
        let world = Self::first();
        std::fs::write(world.boxes("image"), rv_box::IMAGE).unwrap();
        world
    }

    pub fn first() -> Self {
        // A short path: sockets have to fit below it.
        let home = tempfile::tempdir_in("/tmp").unwrap();
        let root = home.path().join(".rv");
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
        // Nothing comes from the internet.
        program(&world.curl(), "#!/bin/sh\ntouch \"$0.ran\"\nexit 6\n");
        let shop = world.shop("");
        std::fs::create_dir(&shop).unwrap();
        sh(
            &shop,
            "git init -q -b main && git config user.name t && git config user.email t@example.com \
             && printf 'one\\n' > a.txt && printf 'two\\n' > b.txt && git add -A && git commit -qm 1",
        );
        world
    }

    pub fn shop(&self, name: &str) -> PathBuf {
        self.home.path().canonicalize().unwrap().join("shop").join(name)
    }

    pub fn boxes(&self, name: &str) -> PathBuf {
        self.home.path().join(".rv/box").join(name)
    }

    pub fn curl(&self) -> PathBuf {
        self.home.path().join("bin/curl")
    }

    /// The box has the service that says what the real one says, and the
    /// browser is on this computer.
    pub fn with_browser(self) -> Self {
        let service = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/common/browser.py");
        std::fs::copy(service, self.boxes("browser.py")).unwrap();
        let paths = rv_core::Paths::at(self.home.path().join(".rv"), self.home.path());
        program(&rv_box::fetch::browser(&paths).join("bin/chromium"), "");
        self
    }

    /// Claude's home in the boxes of the project.
    pub fn agent_home(&self) -> PathBuf {
        let paths = rv_core::Paths::at(self.home.path().join(".rv"), self.home.path());
        rv_box::homes::home(&paths, rv_core::Host::Claude, &self.shop("")).unwrap().home
    }

    /// What the agent does in the box: lines for a shell.
    pub fn agent(&self, script: &str) {
        let home = self.agent_home();
        // rv asks which Claude it is before it writes Claude's settings.
        let version = "[ \"$1\" != --version ] || exec echo '2.1.358 (Claude Code)'";
        program(&home.join(".local/bin/claude"), &format!("#!/bin/bash\n{version}\n{script}\n"));
    }

    pub fn rv(&self, folder: &Path, line: &str) -> Command {
        let mut rv = Command::new(self.home.path().join(".rv/bin/rv"));
        rv.args(line.split_whitespace()).current_dir(folder);
        rv.env("RV_TEST_MSB", "1").env("GIT_CONFIG_GLOBAL", "/dev/null").env("NO_COLOR", "1");
        let path = std::env::var("PATH").unwrap();
        rv.env("PATH", format!("{}/bin:{path}", self.home.path().display()));
        // Never the keyring of whoever runs these tests.
        rv.env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent");
        rv.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        rv
    }

    pub fn run(&self, line: &str) -> (String, Output) {
        let output = self.rv(&self.shop(""), line).output().unwrap();
        (String::from_utf8(output.stderr.clone()).unwrap(), output)
    }

    pub fn start(&self) -> Child {
        self.rv(&self.shop(""), "claude").spawn().unwrap()
    }

    pub fn runs(&self) -> Vec<PathBuf> {
        let folders = std::fs::read_dir(self.boxes("copies")).into_iter().flatten();
        folders.map(|entry| entry.unwrap().path()).collect()
    }

    pub fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.shop(name)).unwrap_or_default()
    }
}

pub fn wait_for(what: &str, is_there: impl Fn() -> bool) {
    let start = Instant::now();
    while !is_there() {
        assert!(start.elapsed() < Duration::from_secs(20), "{what} did not happen");
        std::thread::sleep(Duration::from_millis(20));
    }
}
