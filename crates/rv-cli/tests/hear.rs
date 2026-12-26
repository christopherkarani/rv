//! What an agent tells rv beside its calls. It ends well and prints nothing,
//! whatever comes in.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::os::unix::fs::PermissionsExt as _;

use common::Installed;
use serde_json::{Value, json};

fn tell(rv: &Installed, host: &str, sent: &str) {
    let output = rv.rv(&["hear", host], sent);
    assert_eq!(output.status.code(), Some(0), "{sent}: {output:?}");
    assert!(output.stdout.is_empty() && output.stderr.is_empty(), "{sent}: {output:?}");
}

fn asked(prompt: &str) -> String {
    json!({ "hook_event_name": "UserPromptSubmit", "session_id": "s1", "prompt": prompt })
        .to_string()
}

#[test]
fn what_it_cannot_read_is_passed_over() {
    let rv = Installed::new();
    let deep = "[".repeat(100_000);
    let long = format!("{}\u{0}", "x".repeat(200_000));
    for sent in ["", "{", "[]", "null", "{\"hook_event_name\": 3}", "\u{0}\u{1}", &deep, &long] {
        tell(&rv, "claude", sent);
    }
    tell(&rv, "nobody", &asked("hello"));
    let output = rv.rv(&["hear"], &asked("hello"));
    assert!(output.status.success() && output.stdout.is_empty() && output.stderr.is_empty());
    assert!(!rv.home.path().join(".rv2/log").exists());
}

#[test]
fn a_log_that_cannot_be_written_stops_nothing() {
    let rv = Installed::new();
    // Root may write anywhere, but not into a file as if it was a folder.
    std::fs::write(rv.home.path().join(".rv2/log"), "").unwrap();
    tell(&rv, "claude", &asked("hello"));
    let output = rv.ask_claude("ls");
    assert!(output.status.success() && output.stdout.is_empty(), "{output:?}");
}

#[test]
fn a_job_is_written_down_from_the_message_to_the_answer() {
    let rv = Installed::with_project();
    let github = format!("ghp_{}", "aB3dE6gH9jK2mN5pQ8sT1vW4yZ7bC0fG3iJ6");
    tell(&rv, "claude", &asked(&format!("Fix the checkout. The token is {github}.")));
    let mut call: Value =
        serde_json::from_str(&Installed::call(&rv.project(), "npm test")).unwrap();
    call["tool_use_id"] = json!("t1");
    assert!(rv.rv(&["hook", "claude"], &call.to_string()).stdout.is_empty());
    let ended = json!({
        "hook_event_name": "PostToolUse", "session_id": "s1", "tool_name": "Bash",
        "tool_use_id": "t1", "tool_input": { "command": "npm test" },
        "tool_response": { "stdout": format!("{github}\nTests:  2 failed, 9 passed"), "stderr": "" },
    });
    tell(&rv, "claude", &ended.to_string());
    let done = json!({
        "hook_event_name": "Stop", "session_id": "s1",
        "last_assistant_message": format!("Done. I used {github}."),
    });
    tell(&rv, "claude", &done.to_string());
    let events = rv.entries();
    assert_eq!(events[0]["words"], "Fix the checkout. The token is [redacted].");
    assert_eq!(events[1]["call"], "t1");
    assert_eq!((&events[2]["event"], &events[2]["call"]), (&json!("ended"), &json!("t1")));
    assert_eq!((&events[2]["failed"], &events[2]["tests"]), (&json!(false), &json!(false)));
    assert_eq!(events[3]["words"], "Done. I used [redacted].");
    assert!(!rv.log().contains("aB3dE6"), "{}", rv.log());
    let folder = rv.home.path().join(".rv2/log");
    let file = std::fs::read_dir(folder).unwrap().next().unwrap().unwrap();
    assert_eq!(file.metadata().unwrap().permissions().mode() & 0o077, 0);
}

/// Agents can type `rv log`. They must not learn from it what the person asked
/// another agent.
#[test]
fn the_words_are_in_no_screen_that_an_agent_can_read() {
    let rv = Installed::with_project();
    tell(&rv, "claude", &asked("the secret plan"));
    let id = rv.entries()[0]["id"].as_str().unwrap().to_owned();
    for line in ["log", "log --all", "log --json", "log --stopped", "", "why", &format!("why {id}")]
    {
        let (screen, _) = rv.screen(&rv.project(), line);
        assert!(!screen.contains("secret"), "{line}: {screen}");
    }
}

/// OpenCode and Pi give rv no name for a call.
#[test]
fn an_end_without_a_name_finds_its_command() {
    let rv = Installed::with_project();
    for command in ["cargo test", "ls"] {
        let sent = json!({
            "tool": "bash", "args": { "command": command }, "cwd": rv.project(), "sessionID": "o1",
        });
        assert!(rv.rv(&["hook", "opencode"], &sent.to_string()).stdout.is_empty());
    }
    let ended = json!({
        "hook_event_name": "PostToolUse", "session_id": "o1", "exit": 101,
        "tool_input": { "command": "cargo test" },
        "tool_response": "test result: FAILED. 1 passed; 1 failed",
    });
    tell(&rv, "opencode", &ended.to_string());
    let entries = rv.entries();
    let end = &entries[2];
    assert_eq!(end["call"], entries[0]["id"]);
    assert_eq!((&end["failed"], &end["tests"]), (&json!(true), &json!(false)));
}

#[test]
fn a_file_that_is_written_over_counts_its_lines() {
    let rv = Installed::with_project();
    std::fs::write(rv.project().join("a.ts"), "one\ntwo\nthree\n").unwrap();
    let write = json!({
        "hook_event_name": "PreToolUse", "session_id": "s1", "cwd": rv.project(),
        "tool_name": "Write",
        "tool_input": { "file_path": rv.project().join("a.ts"), "content": "one\n2\nthree\nfour\n" },
    });
    let output = rv.rv(&["hook", "claude"], &write.to_string());
    assert!(output.status.success(), "{output:?}");
    let change = &rv.entries()[0]["changes"][0];
    assert_eq!((&change["added"], &change["removed"]), (&json!(2), &json!(1)));
}

/// Antigravity sends the person's last message with every call.
#[test]
fn a_message_that_comes_with_each_call_is_written_once() {
    let rv = Installed::with_project();
    for (words, command) in [("make it blue", "ls"), ("make it blue", "ls src"), ("now red", "ls")]
    {
        let sent = json!({
            "toolCall": { "name": "run_command", "args": { "CommandLine": command } },
            "lastUserInput": words, "conversationId": "g1", "workspacePaths": [rv.project()],
        });
        let output = rv.rv(&["hook", "antigravity"], &sent.to_string());
        assert!(output.status.success(), "{output:?}");
    }
    let all = rv.entries();
    let asked: Vec<&Value> =
        all.iter().filter(|one| one["event"] == "asked").map(|one| &one["words"]).collect();
    assert_eq!(asked, ["make it blue", "now red"]);
}
