//! An installed rv in a throwaway home folder, asked the way an agent and a
//! person ask it.

#![allow(dead_code, unreachable_pub)]

pub mod terminal;
pub mod world;

use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

use serde_json::{Value, json};

pub struct Installed {
    pub home: tempfile::TempDir,
}

impl Installed {
    pub fn new() -> Self {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let bin = home.path().join(".rv/bin");
        std::fs::create_dir_all(&bin).unwrap();
        // A link, not a copy: a file that is still being written cannot be
        // started, and another test may be starting a process right now.
        std::fs::hard_link(env!("CARGO_BIN_EXE_rv"), bin.join("rv")).unwrap();
        Self { home }
    }

    /// The same with a small Git project in `shop`.
    pub fn with_project() -> Self {
        let rv = Self::new();
        std::fs::create_dir(rv.project()).unwrap();
        rv.sh("git init -q -b main . && echo one > a.txt && mkdir dist && echo js > dist/1.js \
             && echo js > dist/2.js && echo dist > .gitignore && git add -A && git commit -qm one \
             && echo work >> a.txt");
        rv
    }

    pub fn project(&self) -> PathBuf {
        self.home.path().canonicalize().unwrap().join("shop")
    }

    pub fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.project().join(name)).unwrap()
    }

    /// Starts rv in `folder`.
    pub fn start(&self, folder: &Path, args: &[&str]) -> std::process::Child {
        self.start_with(folder, args, &[])
    }

    /// The same, with these variables.
    pub fn start_with(
        &self,
        folder: &Path,
        args: &[&str],
        variables: &[(&str, &str)],
    ) -> std::process::Child {
        Command::new(self.home.path().join(".rv/bin/rv"))
            .args(args)
            .envs(variables.iter().copied())
            .current_dir(folder)
            // Neither of these may move rv's folder.
            .env("HOME", "/tmp/elsewhere")
            .env("RV_HOME", "/tmp/elsewhere")
            // An agent may be the one who runs these tests.
            .env_remove("CLAUDECODE")
            .env_remove("CLAUDE_CODE_ENTRYPOINT")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap()
    }

    pub fn rv(&self, args: &[&str], input: &str) -> Output {
        let mut child = self.start(self.home.path(), args);
        // One that has nothing to ask for may leave before it has read all of it.
        match child.stdin.take().unwrap().write_all(input.as_bytes()) {
            Err(why) if why.kind() == std::io::ErrorKind::BrokenPipe => {}
            written => written.unwrap(),
        }
        child.wait_with_output().unwrap()
    }

    /// What a person sees who types `rv …` in the project, and the exit code.
    pub fn screen(&self, folder: &Path, line: &str) -> (String, i32) {
        let args: Vec<&str> = line.split_whitespace().collect();
        let output = self.start(folder, &args).wait_with_output().unwrap();
        let text = [output.stdout, output.stderr].concat();
        (String::from_utf8(text).unwrap(), output.status.code().unwrap())
    }

    pub fn call(folder: &Path, command: &str) -> String {
        json!({
            "hook_event_name": "PreToolUse",
            "session_id": "s1",
            "cwd": folder,
            "tool_name": "Bash",
            "tool_input": { "command": command },
        })
        .to_string()
    }

    pub fn ask_claude(&self, command: &str) -> Output {
        self.rv(&["hook", "claude"], &Self::call(self.home.path(), command))
    }

    /// An agent runs a command in the project: rv is asked first, and the
    /// command runs when rv lets it.
    pub fn agent_runs(&self, command: &str) -> bool {
        let answer = self.rv(&["hook", "claude"], &Self::call(&self.project(), command));
        assert_eq!(answer.status.code(), Some(0), "{answer:?}");
        let runs = !String::from_utf8_lossy(&answer.stdout).contains("\"deny\"");
        if runs {
            self.sh(command);
        }
        runs
    }

    pub fn sh(&self, command: &str) -> String {
        let output = Command::new("sh")
            .args(["-c", command])
            .current_dir(self.project())
            .env("HOME", self.home.path())
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .envs(["AUTHOR", "COMMITTER"].map(|who| (format!("GIT_{who}_NAME"), "t")))
            .envs(["AUTHOR", "COMMITTER"].map(|who| (format!("GIT_{who}_EMAIL"), "t@example.com")))
            .output()
            .unwrap();
        assert!(output.status.success(), "{command}: {output:?}");
        String::from_utf8(output.stdout).unwrap()
    }

    pub fn log(&self) -> String {
        let folder = self.home.path().join(".rv/log");
        let mut text = String::new();
        for file in std::fs::read_dir(folder).unwrap() {
            text += &std::fs::read_to_string(file.unwrap().path()).unwrap();
        }
        text
    }

    /// The log, oldest first.
    pub fn entries(&self) -> Vec<Value> {
        self.log().lines().map(|line| serde_json::from_str(line).unwrap()).collect()
    }
}
