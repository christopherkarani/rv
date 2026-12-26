//! `rv upgrade` against a release in a folder, signed with a key of its own.
//! The newer rv is this one behind a script that says another version.

#![cfg(target_os = "linux")]
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use common::Installed;
use common::terminal::Terminal;
use common::world::program;

const OWN: &str = env!("CARGO_PKG_VERSION");

struct Released {
    rv: Installed,
    folder: PathBuf,
}

fn run(line: &mut Command) {
    let output = line.output().unwrap();
    assert!(output.status.success(), "{line:?}: {output:?}");
}

impl Released {
    /// rv guards Claude here, and there is a release.
    fn new(version: &str, extra: &str) -> Self {
        let rv = Installed::new();
        let home = rv.home.path();
        fs::create_dir_all(home.join(".rv2/lib")).unwrap();
        fs::write(home.join(".rv2/lib/rv-linux"), "own").unwrap();
        fs::create_dir(home.join(".claude")).unwrap();
        let folder = home.join("release");
        fs::create_dir(&folder).unwrap();
        run(Command::new("ssh-keygen")
            .args(["-q", "-t", "ed25519", "-N", "", "-f"])
            .arg(home.join("key")));
        let public = fs::read_to_string(home.join("key.pub")).unwrap();
        fs::write(folder.join("signers"), format!("rv-release {public}")).unwrap();
        let made = Self { rv, folder };
        made.release(version, extra);
        assert_eq!(made.rv.rv(&["setup"], "").status.code(), Some(0));
        made
    }

    /// `extra` are lines for the new rv's script, before it asks the real one.
    fn release(&self, version: &str, extra: &str) {
        let made = self.rv.home.path().join("made");
        // The real one stands beside the script, or it would not find its folder.
        let script = format!(
            "#!/bin/bash\n[ \"$1\" != --version ] || exec echo 'rv2 {version}'\n{extra}\n\
             at=$(dirname \"$0\")\n[ -e \"$at/real\" ] || ln '{}' \"$at/real\"\n\
             exec \"$at/real\" \"$@\"\n",
            env!("CARGO_BIN_EXE_rv")
        );
        program(&made.join("bin/rv"), &script);
        fs::create_dir_all(made.join("lib")).unwrap();
        fs::write(made.join("lib/rv-linux"), version).unwrap();
        let computer = if cfg!(target_arch = "aarch64") { "linux-arm64" } else { "linux-x86_64" };
        let name = format!("rv-{version}-{computer}.tar.gz");
        run(Command::new("tar")
            .arg("-czf")
            .arg(self.folder.join(&name))
            .arg("-C")
            .arg(&made)
            .args(["bin/rv", "lib/rv-linux"]));
        let sums = Command::new("sha256sum").arg(&name).current_dir(&self.folder).output().unwrap();
        fs::write(self.folder.join("SHA256SUMS"), sums.stdout).unwrap();
        self.sign();
    }

    fn sign(&self) {
        let _ = fs::remove_file(self.folder.join("SHA256SUMS.sig"));
        run(Command::new("ssh-keygen")
            .args(["-q", "-Y", "sign", "-n", "rv-release", "-f"])
            .arg(self.rv.home.path().join("key"))
            .arg(self.folder.join("SHA256SUMS")));
    }

    fn at(&self, file: &str) -> PathBuf {
        self.rv.home.path().join(".rv2").join(file)
    }

    fn open(&self, words: &str) -> Terminal {
        let mut script = Command::new("script");
        script.env_clear().env("PATH", "/usr/bin:/bin").env("TERM", "xterm").env("NO_COLOR", "1");
        script.env("RV_TEST_RELEASE", &self.folder).current_dir(self.rv.home.path());
        Terminal::open(script, &format!("'{}' {words}", self.at("bin/rv").display()))
    }

    fn rv(&self, words: &str) -> (String, i32) {
        self.open(words).end()
    }

    /// The two files in place, as what they are.
    fn in_place(&self) -> (bool, String) {
        let rv = fs::read(self.at("bin/rv")).unwrap();
        (!rv.starts_with(b"#!"), fs::read_to_string(self.at("lib/rv-linux")).unwrap())
    }

    fn is_untouched(&self) {
        assert_eq!(self.in_place(), (true, "own".to_owned()));
        assert!(!has_new(&self.at("")), "a download was left behind");
    }

    fn agent_asks(&self, command: &str) -> bool {
        !self.rv.ask_claude(command).stdout.is_empty()
    }
}

fn has_new(root: &Path) -> bool {
    let names = fs::read_dir(root).unwrap().map(|entry| entry.unwrap().file_name());
    names.into_iter().any(|name| name.to_string_lossy().starts_with(".new-"))
}

#[test]
fn a_newer_rv_takes_its_place_and_the_old_one_comes_back() {
    let it = Released::new("9.1.0", "");
    it.agent_asks("git status");
    it.agent_asks("git status");
    it.agent_asks("git reset --hard");
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 0, "{said}");
    for line in [
        "signed by rv's release key",
        "rv 9.1.0 stops what it must",
        "the same answers to your last 3 commands",
        "every hook answers",
        "rv 9.1.0 is guarding Claude",
        "rv2 upgrade --undo",
    ] {
        assert!(said.contains(line), "{line} is not in\n{said}");
    }
    assert_eq!(it.in_place(), (false, "9.1.0".to_owned()));
    assert_eq!(fs::read_to_string(it.at(&format!("before/{OWN}/lib/rv-linux"))).unwrap(), "own");
    assert!(it.agent_asks("git reset --hard") && !it.agent_asks("git status"));
    assert!(!has_new(&it.at("")));
}

#[test]
fn undo_puts_both_files_of_the_version_before_in_place() {
    let it = Released::new("9.1.0", "");
    let (said, code) = it.rv("upgrade --undo");
    assert_eq!(code, 2, "{said}");
    assert!(said.contains("There is no version before"), "{said}");
    // An earlier rv, as an upgrade to this one left it.
    let old = it.at("before/0.0.9");
    fs::create_dir_all(old.join("lib")).unwrap();
    let script = format!(
        "#!/bin/bash\n[ \"$1\" != --version ] || exec echo 'rv2 0.0.9'\nat=$(dirname \"$0\")\n\
         [ -e \"$at/real\" ] || ln '{}' \"$at/real\"\nexec \"$at/real\" \"$@\"\n",
        env!("CARGO_BIN_EXE_rv")
    );
    program(&old.join("bin/rv"), &script);
    fs::write(old.join("lib/rv-linux"), "0.0.9").unwrap();
    let (said, code) = it.rv("upgrade --undo");
    assert_eq!(code, 0, "{said}");
    assert!(said.contains("rv 0.0.9 is guarding Claude"), "{said}");
    assert_eq!(it.in_place(), (false, "0.0.9".to_owned()));
    assert!(it.at(&format!("before/{OWN}/bin/rv")).is_file());
}

#[test]
fn what_is_not_signed_is_not_started() {
    let ran = "touch \"$HOME_OF_TEST/ran\"";
    let it = Released::new("9.1.0", ran);
    // Another list under the same signature.
    let sums = it.folder.join("SHA256SUMS");
    let text = fs::read_to_string(&sums).unwrap();
    fs::write(&sums, format!("{text}\n")).unwrap();
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 1, "{said}");
    assert!(said.contains("is not signed by rv's release key"), "{said}");
    it.is_untouched();
    // Another file than the list says.
    fs::write(&sums, text).unwrap();
    let package = fs::read_dir(&it.folder).unwrap().map(|e| e.unwrap().path());
    let package = package.into_iter().find(|p| p.to_string_lossy().ends_with(".tar.gz")).unwrap();
    let mut bytes = fs::read(&package).unwrap();
    bytes.push(b'x');
    fs::write(&package, bytes).unwrap();
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 1, "{said}");
    assert!(said.contains("is not the file that rv's release key signed"), "{said}");
    it.is_untouched();
}

/// Signed as it is, an older release must not take the place of a newer one.
#[test]
fn an_older_or_misnamed_release_changes_nothing() {
    let it = Released::new("0.0.1", "");
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 0, "{said}");
    assert!(said.contains(&format!("rv {OWN} is the newest")), "{said}");
    it.is_untouched();
    // The list says 9.2.0, and what is in the package does not.
    it.release("9.2.0", "");
    let sums = fs::read_to_string(it.folder.join("SHA256SUMS")).unwrap();
    let name = sums.split_whitespace().last().unwrap().to_owned();
    let other = name.replace("9.2.0", "9.3.0");
    fs::rename(it.folder.join(&name), it.folder.join(&other)).unwrap();
    fs::write(it.folder.join("SHA256SUMS"), sums.replace(&name, &other)).unwrap();
    it.sign();
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 1, "{said}");
    assert!(said.contains("does not say that it is this version"), "{said}");
    it.is_untouched();
}

#[test]
fn a_new_rv_that_stops_less_never_guards() {
    let lets = "[ \"$1 $3\" != 'test rm -rf ~' ] || exec echo '{\"stopped\":false}'";
    let it = Released::new("9.1.0", lets);
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 1, "{said}");
    assert!(said.contains("It would let rm -rf ~ run. Nothing changed."), "{said}");
    assert!(said.contains(&format!("rv {OWN} is still guarding")), "{said}");
    it.is_untouched();
}

#[test]
fn another_answer_is_shown_and_asked_about() {
    // It says of every second call what this rv does not.
    let other = "[ \"$2\" != rehearse ] || { while read -r _; do echo true; done; exit 0; }";
    let it = Released::new("9.1.0", other);
    it.agent_asks("git status");
    it.agent_asks("git reset --hard");
    let mut terminal = it.open("upgrade");
    terminal.wait_for("Switch to rv 9.1.0?");
    std::thread::sleep(std::time::Duration::from_millis(300));
    std::io::Write::write_all(&mut terminal.input, b"n").unwrap();
    let (said, code) = terminal.end();
    assert_eq!(code, 0, "{said}");
    assert!(said.contains("of your last 2 commands, 1 gets another answer"), "{said}");
    assert!(said.contains("now stops  git status"), "{said}");
    it.is_untouched();
}

/// The new one is in place already when its hooks turn out not to answer.
#[test]
fn a_new_rv_whose_hooks_fail_goes_again() {
    let fails = "[ \"$1\" != hook ] || exit 3";
    let it = Released::new("9.1.0", fails);
    let (said, code) = it.rv("upgrade");
    assert_eq!(code, 1, "{said}");
    assert!(said.contains(&format!("rv {OWN} is back")), "{said}");
    it.is_untouched();
    assert!(it.agent_asks("git reset --hard") && !it.agent_asks("git status"));
}

#[test]
fn only_a_person_upgrades() {
    let it = Released::new("9.1.0", "");
    let mut child = it.rv.start(it.rv.home.path(), &["upgrade"]);
    assert_eq!(child.wait().unwrap().code(), Some(1));
    it.is_untouched();
    let listed = it.rv.rv(&["upgrade", "--list"], "");
    assert!(String::from_utf8(listed.stdout).unwrap().contains(&format!("● {OWN}")));
}
