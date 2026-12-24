//! The installed binary, asked the way an agent asks it.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

use std::io::Write as _;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

struct Installed {
    home: tempfile::TempDir,
}

impl Installed {
    fn new() -> Self {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let bin = home.path().join(".rv2/bin");
        std::fs::create_dir_all(&bin).unwrap();
        // A link, not a copy: a file that is still being written cannot be
        // started, and another test may be starting a process right now.
        std::fs::hard_link(env!("CARGO_BIN_EXE_rv"), bin.join("rv")).unwrap();
        Self { home }
    }

    fn rv(&self, args: &[&str], input: &str) -> Output {
        let program: PathBuf = self.home.path().join(".rv2/bin/rv");
        let mut child = Command::new(program)
            .args(args)
            // Neither of these may move rv's folder.
            .env("HOME", "/tmp/elsewhere")
            .env("RV_HOME", "/tmp/elsewhere")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        child.wait_with_output().unwrap()
    }

    fn ask_claude(&self, command: &str) -> Output {
        let call = serde_json::json!({
            "hook_event_name": "PreToolUse",
            "session_id": "s1",
            "cwd": self.home.path(),
            "tool_name": "Bash",
            "tool_input": { "command": command },
        });
        self.rv(&["hook", "claude"], &call.to_string())
    }

    fn log(&self) -> String {
        let folder = self.home.path().join(".rv2/log");
        let mut text = String::new();
        for file in std::fs::read_dir(folder).unwrap() {
            text += &std::fs::read_to_string(file.unwrap().path()).unwrap();
        }
        text
    }
}

#[test]
fn a_harmful_command_is_stopped_and_logged() {
    let rv = Installed::new();
    let output = rv.ask_claude("git reset --hard");
    assert_eq!(output.status.code(), Some(0));
    let answer: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(answer["hookSpecificOutput"]["permissionDecision"], "deny");
    assert_eq!(answer["hookSpecificOutput"]["ruleId"], "core.git:reset-hard");
    let card = answer["hookSpecificOutput"]["permissionDecisionReason"].as_str().unwrap();
    assert!(card.contains("Only your user can run the original"), "{card}");
    assert!(card.contains("  Safer  git stash") && !card.contains("nothing brings"), "{card}");
    assert!(rv.log().contains("\"stopped\":true"), "{}", rv.log());
}

#[test]
fn nobody_is_asked_to_delete_a_home_folder() {
    let output = Installed::new().ask_claude("rm -rf ~");
    let answer: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let card = answer["hookSpecificOutput"]["permissionDecisionReason"].as_str().unwrap();
    assert!(card.contains("nothing brings it back"), "{card}");
    assert!(card.contains("Don't ask your user to run this"), "{card}");
}

#[test]
fn an_ordinary_command_runs_in_silence() {
    let rv = Installed::new();
    let output = rv.ask_claude("API_TOKEN=abcdef123456 git status");
    assert_eq!(output.status.code(), Some(0));
    assert!(output.stdout.is_empty() && output.stderr.is_empty(), "{output:?}");
    assert!(!rv.log().contains("abcdef123456"), "{}", rv.log());
}

#[test]
fn a_request_rv_cannot_read_is_stopped() {
    let rv = Installed::new();
    let output = rv.rv(&["hook", "claude"], "{not json");
    assert_eq!(output.status.code(), Some(0));
    assert!(String::from_utf8_lossy(&output.stdout).contains("rv2 doctor"));
}

#[test]
fn a_log_that_cannot_be_written_changes_nothing() {
    let rv = Installed::new();
    std::fs::write(rv.home.path().join(".rv2/log"), "a file where the folder goes").unwrap();
    let output = rv.ask_claude("git status");
    assert!(output.status.success() && output.stdout.is_empty(), "{output:?}");
    let output = rv.ask_claude("git reset --hard");
    assert!(String::from_utf8_lossy(&output.stdout).contains("deny"));
}

#[test]
fn rv_test_answers_a_person() {
    let rv = Installed::new();
    let stopped = rv.rv(&["test", "git reset --hard"], "");
    assert_eq!(stopped.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&stopped.stdout).contains("✕ Stopped"));
    assert!(rv.rv(&["test", "git status"], "").status.success());
}
