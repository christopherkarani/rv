//! The installed binary, asked the way an agent asks it.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::io::Write as _;

mod common;

use common::Installed;

#[test]
fn a_harmful_command_is_stopped_and_logged() {
    let rv = Installed::new();
    let output = rv.ask_claude("git reset --hard");
    assert_eq!(output.status.code(), Some(0));
    let answer: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(answer["hookSpecificOutput"]["permissionDecision"], "deny");
    assert_eq!(answer["hookSpecificOutput"]["ruleId"], "git/discard-changes");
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

/// One line, when a person would miss what goes. Not for what tools make again,
/// not for what is only changed, and not when nobody knows what goes.
#[test]
fn a_delete_that_matters_is_told() {
    let rv = Installed::with_project();
    rv.sh("mkdir -p src/old node_modules/x; touch src/old/1.js src/old/2.js notes.txt");
    rv.sh("touch node_modules/x/1.js app.log; echo src > which");
    let says = |command: &str| {
        let answer = rv.rv(&["hook", "claude"], &Installed::call(&rv.project(), command));
        assert!(answer.status.success(), "{answer:?}");
        String::from_utf8(answer.stdout).unwrap().trim().to_owned()
    };
    let told = |files: &str| format!(r#"{{"systemMessage":"rv kept {files} · rv2 undo"}}"#);
    assert_eq!(says("rm -r src/old"), told("2 files"));
    assert_eq!(says("rm notes.txt"), told("1 file"));
    assert_eq!(says("rm -r node_modules src/old"), told("3 files"));
    for quiet in [
        "rm -r node_modules",
        "rm -rf dist",
        "rm -r dist/1.js app.log",
        "echo x > notes.txt",
        "rm not-there.txt",
        "rm -r \"$(cat which)\"",
        "git status",
    ] {
        assert_eq!(says(quiet), "", "{quiet}");
    }
    // Without clones a large file is not copied, and the line says so.
    rv.sh("mkdir db; touch db/small; truncate -s 700M db/big.bin");
    let line = says("rm -r db");
    let all = line == told("2 files");
    assert!(all || line == told("1 file, but not db/big.bin"), "{line}");
    let none = r#"{"systemMessage":"rv could not keep db/big.bin · rv2 why"}"#;
    let line = says("rm db/big.bin");
    assert!(if all { line == told("1 file") } else { line == none }, "{line}");
    // What a box brings home comes back as a whole.
    std::fs::write(rv.home.path().join(".rv2/in-a-box"), "").unwrap();
    assert_eq!(says("rm notes.txt"), "");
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
    assert!(String::from_utf8_lossy(&stopped.stdout).contains("WOULD STOP"));
    assert!(rv.rv(&["test", "git status"], "").status.success());
}

/// Someone tries rv before it is set up.
#[test]
fn rv_test_answers_from_any_folder() {
    let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let test = |command: &str| {
        let mut rv = std::process::Command::new(env!("CARGO_BIN_EXE_rv"));
        let out = rv.args(["test", command]).env("HOME", home.path()).current_dir("/").output();
        String::from_utf8(out.unwrap().stdout).unwrap()
    };
    assert!(test("touch ~/notes.txt").contains("WOULD RUN"));
    let words = "Deletes ~/work, which is outside this project.";
    assert!(test("rm -rf ~/work").contains(words));
}

#[test]
fn two_hooks_at_once_leave_two_whole_lines() {
    let rv = Installed::with_project();
    let project = rv.project();
    let long = "x ".repeat(3_000);
    for round in 0..200 {
        let mut asked = ["claude", "claude"].map(|host| rv.start(&project, &["hook", host]));
        for (at, child) in asked.iter_mut().enumerate() {
            let call = Installed::call(&project, &format!("echo {round}-{at} {long}"));
            child.stdin.take().unwrap().write_all(call.as_bytes()).unwrap();
        }
        for child in asked {
            assert!(child.wait_with_output().unwrap().status.success());
        }
        // `entries` fails on a line that is not whole.
        let mut entries = rv.entries();
        assert_eq!(entries.len(), 2 * (round + 1));
        let mut last = entries.split_off(2 * round);
        last.sort_by_key(|entry| entry["what"].to_string());
        for (at, entry) in last.iter().enumerate() {
            let what = entry["what"].as_str().unwrap();
            assert_eq!(what, format!("echo {round}-{at} {long}"));
        }
        assert_ne!(last[0]["id"], last[1]["id"]);
    }
}

#[test]
fn no_credential_reaches_the_log_or_a_copy() {
    let rv = Installed::with_project();
    let secret = "hunter2hunter2";
    for command in [
        "true --password hunter2hunter2 && rm a.txt",
        "true -H 'Authorization: Bearer hunter2hunter2'",
        "true -H \"X-Api-Key: hunter2hunter2\"",
        "true -u bob:hunter2hunter2",
        "DB_PASSWORD=hunter2hunter2 true",
        "true https://bob:hunter2hunter2@example.com/x",
        "true 'https://example.com/x?access_token=hunter2hunter2'",
        "true '{\"client_secret\": \"hunter2hunter2\"}'",
        "true mysql -phunter2hunter2",
        "cat > .env <<'E'\nAPI_KEY=hunter2hunter2\nE",
        "PASSWORD=hunter2hunter2 git reset --hard",
        "git push --force https://bob:hunter2hunter2@example.com/r main",
    ] {
        rv.agent_runs(command);
        let entries = rv.entries();
        let what = entries.last().unwrap()["what"].as_str().unwrap();
        assert!(what.contains("[redacted]"), "{command}: {what}");
        assert!(!rv.log().contains(secret), "{command}: {}", rv.log());
    }
    for name in ["read", "write"] {
        let input = serde_json::json!({
            "hook_event_name": "PreToolUse", "session_id": "s", "cwd": rv.project(),
            "tool_name": if name == "read" { "Read" } else { "Write" },
            "tool_input": { "file_path": "/tmp/sk_live_hunter2hunter2hunter2", "content": secret },
        });
        rv.rv(&["hook", "claude"], &input.to_string());
        assert!(!rv.log().contains(secret), "{}", rv.log());
    }
    let undo = rv.home.path().join(".rv2/undo");
    for copy in std::fs::read_dir(undo).unwrap() {
        let text = std::fs::read_to_string(copy.unwrap().path().join("copy.json"));
        assert!(!text.unwrap_or_default().contains(secret));
    }
}

#[test]
fn a_very_long_command_costs_no_time_and_little_room() {
    let rv = Installed::with_project();
    let start = std::time::Instant::now();
    assert!(!rv.agent_runs(&format!("echo {}", "word ".repeat(1_000_000))));
    assert!(start.elapsed() < std::time::Duration::from_secs(5), "{:?}", start.elapsed());
    assert!(rv.log().len() < 10_000);
    assert!(rv.log().contains("KB more"));
    // The key that the cut goes through is left out, not halved.
    rv.agent_runs(&format!("echo {} ghp_{} end", "word ".repeat(1_635), "a1B2".repeat(20)));
    assert!(!rv.log().contains("ghp_"), "{}", rv.log());
}

#[test]
fn old_copies_go_once_an_hour() {
    let rv = Installed::with_project();
    let undo = rv.home.path().join(".rv2/undo");
    let marker = undo.join(".swept");
    std::fs::create_dir(&undo).unwrap();
    std::fs::write(&marker, "").unwrap();
    assert!(rv.agent_runs("rm a.txt"));
    // Three weeks go by for the copy.
    let copy = undo.join(rv.entries()[0]["kept"].as_str().unwrap()).join("copy.json");
    let mut record: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&copy).unwrap()).unwrap();
    record["at"] = "2020-01-01T00:00:00Z".into();
    std::fs::write(&copy, record.to_string()).unwrap();

    assert!(rv.agent_runs("git status"));
    std::thread::sleep(std::time::Duration::from_millis(300));
    assert!(copy.exists(), "swept twice within an hour");

    let hour_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(3_601);
    std::fs::File::open(&marker).unwrap().set_modified(hour_ago).unwrap();
    assert!(rv.agent_runs("git status"));
    assert!(marker.metadata().unwrap().modified().unwrap() > hour_ago);
    let start = std::time::Instant::now();
    while copy.exists() {
        assert!(start.elapsed() < std::time::Duration::from_secs(20), "never swept");
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// Asked for a file tool of an agent's own, in the project.
fn uses(rv: &Installed, host: &str, tool: &str, input: &serde_json::Value) {
    let call = serde_json::json!({
        "hook_event_name": "PreToolUse", "session_id": "s1", "cwd": rv.project(),
        "tool_name": tool, "tool_input": input,
    });
    let answer = rv.rv(&["hook", host], &call.to_string());
    assert!(!String::from_utf8_lossy(&answer.stdout).contains("deny"), "{answer:?}");
}

#[test]
fn what_a_file_tool_takes_away_comes_back() {
    use serde_json::json;

    let rv = Installed::with_project();
    let (here, before) = (rv.project(), rv.read("a.txt"));
    let file = here.join("a.txt");
    uses(&rv, "claude", "Write", &json!({"file_path": file, "content": "new"}));
    std::fs::write(&file, "new").unwrap();
    let (log, _) = rv.screen(&here, "log");
    assert!(log.contains("↶ write ~/shop/a.txt  1 file kept"), "{log}");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt")), (0, before.clone()), "{screen}");
    assert!(screen.contains("Undid: write "), "{screen}");

    let patch = "*** Begin Patch\n*** Delete File: a.txt\n*** End Patch";
    uses(&rv, "codex", "apply_patch", &json!({"command": patch}));
    std::fs::remove_file(&file).unwrap();
    assert_eq!(rv.entries().last().unwrap()["kind"], "delete");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt")), (0, before), "{screen}");

    // Nothing goes: a new file, and an edit.
    uses(&rv, "claude", "Write", &json!({"file_path": here.join("new"), "content": "x"}));
    let edit = json!({"file_path": file, "old_string": "one", "new_string": "two"});
    uses(&rv, "claude", "Edit", &edit);
    for entry in rv.entries().iter().rev().take(2) {
        assert_eq!(entry.get("kept").or(entry.get("not_kept")), None, "{entry}");
    }
}

#[test]
fn claude_takes_up_no_settings_that_leave_rv_out() {
    let rv = Installed::with_project();
    let settings = rv.project().join(".claude/settings.json");
    std::fs::create_dir_all(settings.parent().unwrap()).unwrap();
    let ask = |file: &std::path::Path| {
        let sent = serde_json::json!({
            "hook_event_name": "ConfigChange", "session_id": "s1", "cwd": rv.project(),
            "source": "project_settings", "file_path": file,
        });
        let answer = rv.rv(&["hook", "claude"], &sent.to_string());
        assert!(answer.status.success(), "{answer:?}");
        String::from_utf8(answer.stdout).unwrap()
    };
    assert_eq!(ask(&settings), "", "it is gone");
    assert!(rv.agent_runs("true"));
    for (text, says) in [
        ("{\"model\": \"opus\"}", None),
        ("{\"hooks\": {\"Stop\": [{\"hooks\": [{\"command\": \"npm test\"}]}]}}", None),
        ("{\"disableAllHooks\": true}", Some("switches off the hooks")),
        ("{\"hooks\": {\"Stop\": [{\"hooks\": [{\"command\": \"rm -rf ~\"}]}]}}", Some("rm -rf ~")),
    ] {
        std::fs::write(&settings, text).unwrap();
        let (logged, answer) = (rv.entries().len(), ask(&settings));
        assert_eq!(rv.entries().len() - logged, usize::from(says.is_some()), "{text}");
        let Some(says) = says else {
            assert_eq!(answer, "", "{text}");
            continue;
        };
        let answer: serde_json::Value = serde_json::from_str(&answer).unwrap();
        assert_eq!(answer["decision"], "block");
        let reason = answer["reason"].as_str().unwrap();
        assert!(reason.contains(says) && reason.contains("Take it out of the file"), "{reason}");
        assert_eq!(rv.entries().last().unwrap()["stopped"], true);
    }
    // A folder in its place, or bytes that are no text.
    std::fs::write(&settings, b"\xff\xfe").unwrap();
    assert!(ask(&settings).contains("can't be read by rv"));
    assert!(ask(settings.parent().unwrap()).contains("can't be read by rv"));
    // A pipe that nobody writes into.
    std::fs::remove_file(&settings).unwrap();
    assert!(std::process::Command::new("mkfifo").arg(&settings).status().unwrap().success());
    let variables = [("RV_TEST_LONGEST", "300")];
    let mut child = rv.start_with(&rv.project(), &["hook", "claude"], &variables);
    let sent = serde_json::json!({
        "hook_event_name": "ConfigChange", "cwd": rv.project(),
        "source": "project_settings", "file_path": settings,
    });
    child.stdin.take().unwrap().write_all(sent.to_string().as_bytes()).unwrap();
    let answer = String::from_utf8(child.wait_with_output().unwrap().stdout).unwrap();
    assert!(answer.contains("\"block\"") && answer.contains("took rv too long"), "{answer}");
}

#[test]
fn a_copy_that_cannot_be_kept_stops_nothing() {
    let rv = Installed::with_project();
    std::fs::write(rv.home.path().join(".rv2/undo"), "a file where the folder goes").unwrap();
    assert!(rv.agent_runs("rm a.txt"));
    assert_eq!(rv.entries()[0]["kept"], serde_json::Value::Null);
}

/// An agent that waits in vain runs the command. So rv answers in time, also
/// when the agent never finishes its request.
#[test]
fn a_request_without_an_end_is_stopped() {
    let rv = Installed::new();
    let mut child =
        rv.start_with(rv.home.path(), &["hook", "claude"], &[("RV_TEST_LONGEST", "300")]);
    let mut input = child.stdin.take().unwrap();
    input.write_all(br#"{"hook_event_name":"PreToolUse","tool_name":"Bash","#).unwrap();
    let output = child.wait_with_output().unwrap();
    drop(input);
    assert_eq!(output.status.code(), Some(0));
    let answer = String::from_utf8(output.stdout).unwrap();
    assert!(answer.contains("\"deny\"") && answer.contains("took rv too long"), "{answer}");
}

/// What rv found out counts, when something after that takes for ever.
#[test]
fn a_log_that_hangs_changes_no_answer() {
    let rv = Installed::new();
    rv.ask_claude("ls");
    let log = std::fs::read_dir(rv.home.path().join(".rv2/log")).unwrap().next().unwrap();
    let log = log.unwrap().path();
    std::fs::remove_file(&log).unwrap();
    // Who writes into a pipe that nobody reads waits.
    assert!(std::process::Command::new("mkfifo").arg(&log).status().unwrap().success());
    let ask = |command: &str| {
        let mut child =
            rv.start_with(rv.home.path(), &["hook", "claude"], &[("RV_TEST_LONGEST", "2500")]);
        let call = Installed::call(rv.home.path(), command);
        child.stdin.take().unwrap().write_all(call.as_bytes()).unwrap();
        let output = child.wait_with_output().unwrap();
        assert_eq!(output.status.code(), Some(0), "{output:?}");
        String::from_utf8(output.stdout).unwrap()
    };
    assert_eq!(ask("ls"), "");
    let stopped = ask("git reset --hard");
    assert!(stopped.contains("git/discard-changes"), "{stopped}");
}

/// It runs, because nobody knows that it does harm. But the person hears that
/// rv does not check it.
#[test]
fn a_tool_that_rv_does_not_know_is_logged_and_told() {
    let rv = Installed::with_project();
    let here = rv.project();
    let (before, _) = rv.screen(&here, "doctor");
    assert!(!before.contains("doesn't know"), "{before}");
    for tool in ["NewShell", "NewShell", "Skill", "mcp__x__run"] {
        uses(&rv, "claude", tool, &serde_json::json!({"command": "echo hunter2"}));
    }
    let entries = rv.entries();
    assert_eq!(entries.len(), 2, "{entries:?}");
    assert!(entries.iter().all(|e| e["event"] == "unchecked" && e["tool"] == "NewShell"));
    assert!(!rv.log().contains("hunter2"), "{}", rv.log());
    let (log, _) = rv.screen(&here, "log --all");
    assert!(log.contains("used NewShell, which rv doesn't know"), "{log}");
    let id = entries[0]["id"].as_str().unwrap();
    let (why, code) = rv.screen(&here, &format!("why {id}"));
    assert!(code == 0 && why.contains("RAN UNCHECKED"), "{why}");
    let (doctor, _) = rv.screen(&here, "doctor");
    assert!(doctor.contains("uses a tool that rv doesn't know"), "{doctor}");
    assert!(doctor.contains("NewShell") && doctor.contains("rv2 upgrade"), "{doctor}");
    println!("{doctor}\n{why}\n{log}");
}

#[test]
fn a_reset_is_stopped_when_the_project_names_a_far_database() {
    let rv = Installed::with_project();
    std::fs::write(rv.home.path().join(".rv2/config.json"), r#"{"packs":["orm"]}"#).unwrap();
    let points_at = |host: &str| {
        let line = format!("DATABASE_URL=\"postgres://app:hunter2@{host}/app\"\n");
        std::fs::write(rv.project().join(".env"), line).unwrap();
    };
    // It is asked about, and never run.
    let runs = |command: &str| {
        let answer = rv.rv(&["hook", "claude"], &Installed::call(&rv.project(), command));
        !String::from_utf8_lossy(&answer.stdout).contains("\"deny\"")
    };
    let reset = "npx prisma migrate reset --force";
    assert!(runs(reset));
    points_at("localhost:5432");
    assert!(runs(reset));
    points_at("db.example.com");
    assert!(!runs(reset));
    assert!(runs("npx prisma migrate deploy"));
    let output = rv.start(&rv.project(), &["test", reset]).wait_with_output().unwrap();
    let card = String::from_utf8([output.stdout, output.stderr].concat()).unwrap();
    assert!(card.contains("Deletes everything in a database on another computer"), "{card}");
    assert!(!rv.log().contains("hunter2") && !card.contains("example.com"), "{card}");
    println!("{card}");
}
