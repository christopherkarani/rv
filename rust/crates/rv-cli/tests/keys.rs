//! `rv run` in a terminal, with the sealed file of a Linux that has no
//! keyring. On a Mac this would open the real Keychain, so there a person
//! tries it.
//!
//! The test keeps its made-up key through the library: `rv keys add` talks to
//! a person only.

#![cfg(target_os = "linux")]
#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

use std::io::{Read as _, Write as _};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Output, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use rv_keys::{Key, KeyKind, Site, Value, index, store};

const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";
const PASSWORD: &str = "correct horse battery";

struct Installed {
    home: tempfile::TempDir,
}

impl Installed {
    fn new() -> Self {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let bin = home.path().join(".rv2/bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(home.path().join("tmp")).unwrap();
        std::fs::hard_link(env!("CARGO_BIN_EXE_rv"), bin.join("rv")).unwrap();
        let installed = Self { home };
        installed.project("shop");
        installed.project("blog");
        installed
    }

    fn project(&self, name: &str) -> PathBuf {
        let folder = self.home.path().canonicalize().unwrap().join("work").join(name);
        std::fs::create_dir_all(folder.join(".git")).unwrap();
        folder
    }

    /// What `rv keys add STRIPE_SECRET_KEY` leaves behind.
    fn keep_a_key(&self) {
        let folder = self.home.path().join(".rv2/keys");
        let sites = vec![Site::new("api.stripe.com")];
        let key = Key { name: "STRIPE_SECRET_KEY".into(), sites, kind: KeyKind::Sent };
        let sealed = store::sealed(&folder, &Value::new(PASSWORD.into())).unwrap();
        store::add(&folder, sealed.as_ref(), &key, &Value::new(REAL.into())).unwrap();
        index::allow(&folder, &key.name, &self.project("shop")).unwrap();
    }

    /// A program with nothing of this test's own environment, and without a
    /// way to a real keyring.
    fn command(&self, program: impl AsRef<std::ffi::OsStr>, project: &str) -> Command {
        let mut command = Command::new(program);
        command
            .env_clear()
            .env("PATH", std::env::var_os("PATH").unwrap())
            .env("HOME", self.home.path())
            .env("TMPDIR", self.home.path().join("tmp"))
            .env("TERM", "xterm")
            .env("NO_COLOR", "1")
            .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent")
            .current_dir(self.project(project));
        command
    }

    /// Without a terminal, as a script runs it.
    fn piped(&self, project: &str, args: &[&str]) -> Output {
        let rv = self.home.path().join(".rv2/bin/rv");
        self.command(rv, project).args(args).stdin(Stdio::null()).output().unwrap()
    }

    /// Types this line into a new terminal, which `script` makes.
    fn typed(&self, project: &str, line: &str) -> Terminal {
        let line = line.replace("rv ", &format!("{}/.rv2/bin/rv ", self.home.path().display()));
        let mut child = self
            .command("script", project)
            .args(["-qefc", &line, "/dev/null"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let shown = Arc::new(Mutex::new(Vec::new()));
        let (mut output, seen) = (child.stdout.take().unwrap(), Arc::clone(&shown));
        let reader = std::thread::spawn(move || {
            let mut piece = [0; 4096];
            while let Ok(read @ 1..) = output.read(&mut piece) {
                seen.lock().unwrap().extend(piece.iter().take(read));
            }
        });
        let input = child.stdin.take().unwrap();
        Terminal { child, input, shown, reader }
    }

    /// The same for `rv run`, with the password it asks for. All that was
    /// shown, and the exit code.
    fn unlocked(&self, project: &str, line: &str) -> (String, i32) {
        let mut terminal = self.typed(project, line);
        terminal.answer("The password for your rv keys:", PASSWORD);
        terminal.end()
    }

    /// Everything rv has written anywhere.
    fn files(&self) -> Vec<(PathBuf, Vec<u8>)> {
        let mut found = Vec::new();
        let mut folders = vec![self.home.path().join(".rv2"), self.home.path().join("tmp")];
        while let Some(folder) = folders.pop() {
            for entry in std::fs::read_dir(folder).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    folders.push(path);
                } else if !path.ends_with("bin/rv") {
                    found.push((path.clone(), std::fs::read(path).unwrap()));
                }
            }
        }
        found
    }
}

struct Terminal {
    child: Child,
    input: ChildStdin,
    shown: Arc<Mutex<Vec<u8>>>,
    reader: std::thread::JoinHandle<()>,
}

impl Terminal {
    fn shown(&self) -> String {
        String::from_utf8_lossy(&self.shown.lock().unwrap()).replace('\r', "")
    }

    fn wait_for(&self, text: &str) {
        let start = Instant::now();
        while !self.shown().contains(text) {
            assert!(start.elapsed() < Duration::from_secs(60), "no {text:?} in: {}", self.shown());
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    fn answer(&mut self, question: &str, text: &str) {
        self.wait_for(question);
        writeln!(self.input, "{text}").unwrap();
    }

    fn end(mut self) -> (String, i32) {
        let code = self.child.wait().unwrap().code().unwrap();
        self.reader.join().unwrap();
        let shown = String::from_utf8_lossy(&self.shown.lock().unwrap()).replace('\r', "");
        (shown, code)
    }
}

fn has(bytes: &[u8], text: &str) -> bool {
    bytes.windows(text.len()).any(|part| part == text.as_bytes())
}

#[test]
fn a_program_runs_as_ever_and_the_key_never_shows() {
    let rv = Installed::new();
    let shop = rv.project("shop");
    let mut everything = String::new();
    let mut check = |(shown, code): (String, i32), expected: i32, parts: &[&str]| {
        assert_eq!(code, expected, "{shown}");
        for part in parts {
            assert!(shown.contains(part), "no {part:?} in: {shown}");
        }
        println!("{shown}[{code}]\n");
        everything.push_str(&shown);
    };

    // Nothing yet.
    let empty = rv.typed("shop", "rv keys").end();
    check(empty, 0, &["◆ rv keys", "○ No keys yet", "> Add one: rv2 keys add STRIPE_SECRET_KEY"]);
    let empty = rv.typed("shop", "rv run env").end();
    check(empty, 125, &["✕ rv keeps no key yet", "rv2 keys add STRIPE_SECRET_KEY"]);

    rv.keep_a_key();
    let mut list = rv.typed("shop", "rv keys");
    // The list stays open for a person.
    let _ = write!(list.input, "q");
    let shown = ["Work in this folder", "● Stripe    STRIPE_SECRET_KEY", "not used yet"];
    check(list.end(), 0, &shown);

    // The program gets a stand-in, also in place of what this terminal has.
    let variables = format!("export STRIPE_SECRET_KEY={REAL} OLD='key={REAL}' LEFT=1\n");
    std::fs::write(shop.join(".env"), &variables).unwrap();
    let ran = rv.unlocked("shop", ". ./.env; rv run env");
    let line = ran.0.lines().find(|l| l.starts_with("STRIPE_SECRET_KEY=")).unwrap().to_owned();
    let long = "STRIPE_SECRET_KEY=".len() + REAL.len();
    assert!(line.starts_with("STRIPE_SECRET_KEY=sk_live_") && line.len() == long, "{line}");
    assert!(!ran.0.contains("\nOLD=") && ran.0.contains("\nLEFT=1"), "{}", ran.0);
    check(
        ran,
        0,
        &[
            "◆ rv  env gets a stand-in for STRIPE_SECRET_KEY",
            "◆ rv  left out OLD, because a real key is in it",
            "◆ rv  .env still holds the real STRIPE_SECRET_KEY on line 1",
            "STRIPE_API_BASE=http://127.0.0.1:",
        ],
    );
    std::fs::remove_file(shop.join(".env")).unwrap();

    // The processes of this terminal, with their arguments and environment.
    let ran = rv.unlocked("shop", "rv run sh -c 'ps eww'");
    check(ran, 0, &["PID", ".rv2/bin/rv"]);

    // How a program ends.
    let ran = rv.unlocked("shop", "rv run sh -c 'echo \"$0 $1\"; exit 3' -- --help");
    check(ran, 3, &["-- --help"]);
    let ran = rv.unlocked("shop", "rv run no-such-program --at all");
    check(ran, 127, &["✕ There is no program called no-such-program."]);
    let ran = rv.unlocked("shop", "rv run ./");
    check(ran, 126, &["✕ ./ does not start"]);

    // Ctrl-C belongs to the program, and reaches it once.
    let script = "trap \"echo caught\" INT; echo rea\"\"dy; sleep 2; sleep 0.3; echo go\"\"ne";
    // `exec`, because the shell around it would end by the Ctrl-C itself.
    let mut running = rv.typed("shop", &format!("exec rv run sh -c '{script}'"));
    running.answer("The password for your rv keys:", PASSWORD);
    running.wait_for("ready");
    // dash drops a signal that comes in the moment it starts a program.
    std::thread::sleep(Duration::from_millis(300));
    running.input.write_all(&[3]).unwrap();
    let ran = running.end();
    assert_eq!(ran.0.matches("caught\n").count(), 1, "{}", ran.0);
    check(ran, 0, &["gone"]);

    // Another project has nothing until a person says so.
    let ran = rv.typed("blog", "rv run env").end();
    check(ran, 125, &["✕ No key works in this folder.", "Elsewhere: STRIPE_SECRET_KEY."]);

    // The wrong password.
    let mut running = rv.typed("shop", "rv run env");
    running.answer("The password for your rv keys:", "not the password");
    check(running.end(), 125, &["✕ That is not the password. Your keys are untouched."]);

    // Nothing anywhere holds the value, and nothing is left of the runs.
    let files = rv.files();
    assert_eq!(files.len(), 2, "{files:?}");
    for (path, bytes) in files {
        assert!(!has(&bytes, REAL), "{}", path.display());
        assert!(path.starts_with(rv.home.path().join(".rv2/keys")), "{}", path.display());
    }
    assert!(!everything.contains(REAL) && !everything.contains(&REAL[12..]), "it was shown");
    assert!(!everything.contains(PASSWORD), "the password was shown");
}

#[test]
fn a_key_is_never_taken_from_a_command_line_or_a_script() {
    let rv = Installed::new();
    let run = |args: &[&str], code: i32, part: &str| {
        let output = rv.piped("shop", args);
        let shown = String::from_utf8([output.stdout, output.stderr].concat()).unwrap();
        assert_eq!(output.status.code(), Some(code), "{args:?}: {shown}");
        assert!(shown.contains(part), "{args:?}: {shown}");
        println!("{shown}[{code}]\n");
        shown
    };
    let shown = run(&["keys", "add", REAL], 64, "This looks like the key itself");
    assert!(!shown.contains(REAL), "{shown}");
    run(&["keys", "add", "STRIPE KEY"], 64, "letters, digits and _");
    run(&["keys", "add", "ACME_API_KEY"], 64, "rv does not know what ACME_API_KEY opens");
    run(
        &["keys", "add", "ACME_API_KEY", "--for", "http://acme.com"],
        64,
        "only travels over https",
    );
    run(&["keys", "add", "AWS_ACCESS_KEY_ID"], 64, "Which part of AWS");
    run(
        &["keys", "add", "ACME_API_KEY", "--for", "api.acme.com"],
        1,
        "Only a person can add a key",
    );
    run(&["keys", "forget", "ACME_API_KEY"], 2, "no key by that name");
    run(&["run", "env"], 125, "rv keeps no key yet");
    assert!(!rv.home.path().join(".rv2/keys").exists());
}

/// A no changes nothing. With an agent above, as when one runs this test, rv
/// does not even ask.
#[test]
fn a_key_is_not_added_without_a_yes() {
    let rv = Installed::new();
    let mut asking = rv.typed("shop", "rv keys add STRIPE_SECRET_KEY");
    let _ = writeln!(asking.input, "n");
    let (shown, code) = asking.end();
    let refused = code == 1 && shown.contains("Only a person can add a key");
    assert!(refused || (code == 0 && shown.contains("Nothing changed.")), "[{code}] {shown}");
    assert!(!rv.home.path().join(".rv2/keys").exists());
}
