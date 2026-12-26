//! A person at a terminal.

use std::io::{Read as _, Write as _};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub struct Terminal {
    child: Child,
    pub input: ChildStdin,
    shown: Arc<Mutex<Vec<u8>>>,
    reader: std::thread::JoinHandle<()>,
}

impl Terminal {
    /// Types a line into a new terminal, which `script` makes. The command is
    /// for `script`, with its folder and variables.
    pub fn open(mut script: Command, line: &str) -> Self {
        // Linux and the Mac have the same name for two programs.
        let args: &[&str] = if cfg!(target_os = "macos") {
            &["-qe", "/dev/null", "/bin/sh", "-c", line]
        } else {
            &["-qefc", line, "/dev/null"]
        };
        let mut child =
            script.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
        let shown = Arc::new(Mutex::new(Vec::new()));
        let (mut output, seen) = (child.stdout.take().unwrap(), Arc::clone(&shown));
        let reader = std::thread::spawn(move || {
            let mut piece = [0; 4096];
            while let Ok(read @ 1..) = output.read(&mut piece) {
                seen.lock().unwrap().extend(piece.iter().take(read));
            }
        });
        let input = child.stdin.take().unwrap();
        Self { child, input, shown, reader }
    }

    pub fn shown(&self) -> String {
        String::from_utf8_lossy(&self.shown.lock().unwrap()).replace('\r', "")
    }

    pub fn wait_for(&self, text: &str) {
        self.wait_for_one_of(&[text]);
    }

    pub fn wait_for_one_of(&self, all: &[&str]) {
        let start = Instant::now();
        while !all.iter().any(|text| self.shown().contains(text)) {
            assert!(start.elapsed() < Duration::from_secs(60), "no {all:?} in: {}", self.shown());
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    pub fn answer(&mut self, question: &str, text: &str) {
        self.wait_for(question);
        writeln!(self.input, "{text}").unwrap();
    }

    pub fn end(mut self) -> (String, i32) {
        let code = self.child.wait().unwrap().code().unwrap();
        self.reader.join().unwrap();
        let shown = String::from_utf8_lossy(&self.shown.lock().unwrap()).replace('\r', "");
        (shown, code)
    }
}
