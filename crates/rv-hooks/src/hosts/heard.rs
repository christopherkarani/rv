//! Reads what an agent tells rv beside its calls: what the person asked, how
//! a command ended, and that the agent waits or is done.
//!
//! Nothing here can stop anything. What it does not know is `None`.
//!
//! Claude's names for these moments are everybody's: Codex has the same ones,
//! and rv's own scripts in OpenCode and Pi send them.

use serde_json::Value;

use super::request::{Fields, Parsed, field, fields, folder, parse, plain, text};
use crate::heard::{Heard, Told};

/// Claude's tools that ask the person something.
const ASK: &str = "askuserquestion";
const PLAN: &str = "exitplanmode";

pub(super) fn read(input: &[u8]) -> Option<Told> {
    let Parsed { sent, event } = parse(input)?;
    // A helper of the agent is not the one that the person talks to.
    let is_helper = field(&sent, &["agent_id"]).is_some();
    let heard = match event.as_str() {
        "userpromptsubmit" => asked(text(&sent, &["prompt"])?)?,
        "posttooluse" | "posttoolusefailure" => ended(&sent, event.ends_with("failure"))?,
        "pretooluse" | "permissionrequest" => waits(&sent, &event)?,
        "notification" => {
            let kind = text(&sent, &["notification_type"]).unwrap_or_default();
            // The others say that it is done, which `Stop` says better.
            let is_question = ["permission_prompt", "elicitation_dialog", "agent_needs_input"];
            let words = text(&sent, &["message"])?.to_owned();
            is_question.contains(&kind).then_some(Heard::Waits(words))?
        }
        "stop" | "stopfailure" if !is_helper => Heard::Answered {
            words: text(&sent, &["last_assistant_message", "error"]).unwrap_or_default().to_owned(),
            busy: field(&sent, &["background_tasks"])
                .and_then(Value::as_array)
                .is_some_and(|tasks| !tasks.is_empty()),
            failed: event == "stopfailure",
        },
        // `/clear` begins something new in the same window.
        "sessionend" | "interrupt" if !is_helper => {
            Heard::Answered { words: String::new(), busy: false, failed: false }
        }
        _ => return None,
    };
    let session = text(&sent, &["session_id", "conversation_id"]).map(str::to_owned);
    Some(Told { session, cwd: folder(&Fields::new(), &sent), heard })
}

/// A message of the person. Claude also sends notes of its own as one, and
/// some words are for the agent's program and ask for no work.
fn asked(prompt: &str) -> Option<Heard> {
    const NO_WORK: [&str; 14] = [
        "/clear", "/compact", "/config", "/cost", "/exit", "/help", "/hooks", "/login", "/logout",
        "/mcp", "/model", "/quit", "/resume", "/status",
    ];
    let prompt = prompt.trim();
    let first = prompt.split_whitespace().next()?;
    let is_a_note = ["<task-notification", "<system-", "<local-command", "<command-"]
        .iter()
        .any(|note| prompt.starts_with(note));
    (!is_a_note && !NO_WORK.contains(&first)).then(|| Heard::Asked(prompt.to_owned()))
}

fn ended(sent: &Fields, is_failure: bool) -> Option<Heard> {
    let call = text(sent, &["tool_use_id"]).map(str::to_owned);
    let input = fields(sent, &["tool_input"]);
    let command = input.as_ref().and_then(|input| text(input, &["command"])).map(str::to_owned);
    let answer = field(sent, &["tool_response", "error"]);
    let mut said = String::new();
    if let Some(answer) = answer {
        texts(answer, &mut said);
    }
    let exit = field(sent, &["exit"]).and_then(Value::as_i64);
    let failed = match exit {
        Some(exit) => Some(exit != 0),
        None if is_failure => Some(true),
        // Codex gives what a command printed, and not how it ended.
        None if answer.is_some_and(Value::is_string) => None,
        // Claude says so when a command goes on without it.
        None if answer.is_some_and(|all| all.get("backgroundTaskId").is_some()) => None,
        None => Some(false),
    };
    Some(Heard::Ended { call, command, failed, tests: tests(&said) })
}

fn texts(value: &Value, into: &mut String) {
    match value {
        Value::String(text) => {
            into.push_str(text);
            into.push('\n');
        }
        Value::Array(all) => all.iter().for_each(|one| texts(one, into)),
        Value::Object(all) => all.values().for_each(|one| texts(one, into)),
        _ => {}
    }
}

fn waits(sent: &Fields, event: &str) -> Option<Heard> {
    let tool = plain(text(sent, &["tool_name"])?);
    let input = fields(sent, &["tool_input"]).unwrap_or_default();
    if tool == ASK {
        let questions = field(&input, &["questions"])?.as_array()?;
        let all = questions.iter().filter_map(|one| one.get("question")?.as_str());
        return Some(Heard::Waits(all.collect::<Vec<_>>().join(" ")));
    }
    if tool == PLAN {
        return Some(Heard::Waits("Its plan is ready. May it begin?".to_owned()));
    }
    if event != "permissionrequest" {
        return None;
    }
    let what = text(&input, &["description", "command", "file_path"]).unwrap_or(&tool);
    Some(Heard::Waits(format!("May it do this? {what}")))
}

/// Whether tests passed, from the last line in which a test program sums up.
/// `npm test | tail` ends well when tests fail, so the end alone says nothing.
pub(super) fn tests(said: &str) -> Option<bool> {
    let mut lines = said.lines().rev().take(400);
    while let Some(line) = lines.next() {
        // Python's own tests end in a bare `OK`, a line or two after how many
        // they were. Many other programs say it too.
        let ran = || lines.clone().take(4).any(|line| is_how_many(&without_colours(line)));
        let found = sum(line).or_else(|| of_python(line).filter(|_| ran()));
        if found.is_some() {
            return found;
        }
    }
    None
}

/// `Ran 3 tests in 0.1s`
fn is_how_many(line: &str) -> bool {
    let mut words = line.split_whitespace();
    words.next() == Some("Ran")
        && words.next().is_some_and(|number| number.parse::<u64>().is_ok())
        && words.next().is_some_and(|word| word.starts_with("test"))
}

/// `OK`, `OK (skipped=1)`, `FAILED (failures=1)`
fn of_python(line: &str) -> Option<bool> {
    let line = without_colours(line);
    match line.trim().split(' ').next()? {
        "OK" => Some(true),
        "FAILED" => Some(false),
        _ => None,
    }
}

fn sum(line: &str) -> Option<bool> {
    let line = without_colours(line);
    let line = line.trim().trim_matches('=').trim();
    let low = line.to_lowercase();
    // Cargo, Swift, Xcode, Maven, Gradle, PHPUnit, .NET, Deno.
    for (start, is_good) in [
        ("test result: ok", true),
        ("test result: failed", false),
        ("** test succeeded **", true),
        ("** test failed **", false),
        ("failures!", false),
        ("failed!  - failed:", false),
        ("passed!  - failed:", true),
    ] {
        if low.starts_with(start) {
            return Some(is_good);
        }
    }
    // Go names each package: `ok  	pkg	0.1s`, `FAIL	pkg	0.1s`.
    if let Some((first, _)) = line.split_once('\t') {
        match first.trim() {
            "ok" => return Some(true),
            "FAIL" => return Some(false),
            _ => {}
        }
    }
    // Swift: `✔ Test run with 12 tests passed`, `Executed 12 tests, with 0 failures`.
    if low.contains("test run with ") {
        return Some(!low.contains("failed"));
    }
    let is_sum = ["tests:", "tests ", "executed ", "# fail ", "ℹ fail ", "tests run:"]
        .iter()
        .any(|start| low.starts_with(start));
    // Pytest: `1 failed, 3 passed in 0.12s`. Mocha: `12 passing (40ms)`.
    // RSpec: `12 examples, 0 failures`.
    let starts_with_number = low.starts_with(|c: char| c.is_ascii_digit());
    // PHPUnit: `OK (12 tests, 30 assertions)`.
    if low.starts_with("ok (") && number_before(&low, &["test", "tests"]).is_some() {
        return Some(true);
    }
    if !is_sum && !starts_with_number {
        return None;
    }
    // Compilers and linters count errors too, and no tests.
    let is_of_tests = low.split(|c: char| !c.is_alphanumeric()).any(|word| {
        ["test", "tests", "passed", "failed", "passing", "failing", "examples"].contains(&word)
    });
    let errors: &[&str] = if is_of_tests { &["error", "errors"] } else { &[] };
    let bad = number_before(&low, &["failed", "failing", "failure", "failures"])
        .max(number_before(&low, errors))
        .or_else(|| number_after(&low, &["fail ", "failures: ", "failed: "]));
    if bad.is_some_and(|bad| bad > 0) {
        return Some(false);
    }
    let good = number_before(&low, &["passed", "passing", "examples", "tests"]);
    let is_told = bad.is_some() || low.contains(" passed") || low.contains(" passing");
    (is_told && (good.is_some_and(|good| good > 0) || bad == Some(0))).then_some(true)
}

/// The number that stands before one of these words.
fn number_before(line: &str, words: &[&str]) -> Option<u64> {
    let all: Vec<&str> =
        line.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect();
    let pairs = all.windows(2).filter_map(|pair| match pair {
        [number, word] if words.contains(word) => number.parse::<u64>().ok(),
        _ => None,
    });
    pairs.max()
}

fn number_after(line: &str, words: &[&str]) -> Option<u64> {
    words.iter().find_map(|word| {
        let rest = line.split_once(word)?.1;
        rest.split(|c: char| !c.is_ascii_digit()).next()?.parse().ok()
    })
}

fn without_colours(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut letters = line.chars();
    while let Some(c) = letters.next() {
        if c == '\u{1b}' {
            for c in letters.by_ref() {
                if c.is_ascii_alphabetic() {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}

#[cfg(test)]
mod tests_of {
    use super::*;

    fn heard(sent: &Value) -> Option<Heard> {
        read(sent.to_string().as_bytes()).map(|told| told.heard)
    }

    #[test]
    fn test_programs_sum_up() {
        for (said, is_good) in [
            ("test result: ok. 12 passed; 0 failed; 0 ignored", Some(true)),
            ("test result: FAILED. 11 passed; 1 failed; 0 ignored", Some(false)),
            (
                "Test Suites: 1 failed, 3 passed, 4 total\nTests:       1 failed, 23 passed, 24 total\nTime: 1 s",
                Some(false),
            ),
            ("Tests:       24 passed, 24 total", Some(true)),
            (
                " \u{1b}[2m      Tests \u{1b}[22m \u{1b}[1m\u{1b}[31m2 failed\u{1b}[39m\u{1b}[22m | 9 passed (11)",
                Some(false),
            ),
            ("      Tests  9 passed (9)\n   Duration  1s", Some(true)),
            ("===== 1 failed, 3 passed in 0.12s =====", Some(false)),
            ("===== 3 passed in 0.12s =====", Some(true)),
            ("  12 passing (40ms)", Some(true)),
            ("  12 passing (40ms)\n  2 failing", Some(false)),
            ("ℹ tests 4\nℹ pass 3\nℹ fail 1\nℹ cancelled 0", Some(false)),
            ("# tests 4\n# pass 4\n# fail 0", Some(true)),
            ("ok  \tacme/shop\t0.2s", Some(true)),
            ("FAIL\tacme/shop\t0.2s", Some(false)),
            ("Executed 12 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds", Some(true)),
            ("Executed 12 tests, with 2 failures (0 unexpected) in 0.1 (0.1) seconds", Some(false)),
            ("✔ Test run with 12 tests passed after 0.1 seconds.", Some(true)),
            ("✘ Test run with 12 tests failed after 0.1 seconds with 1 issue.", Some(false)),
            ("Ran 3 tests in 0.1s\n\nOK", Some(true)),
            ("Ran 3 tests in 0.1s\n\nFAILED (failures=1)", Some(false)),
            ("12 examples, 0 failures", Some(true)),
            ("12 examples, 3 failures", Some(false)),
            ("4 files changed, 12 insertions(+)", None),
            ("two of them passed", None),
            ("ok", None),
            ("OK", None),
            ("0 errors, 0 warnings", None),
            ("12 files checked, 0 errors", None),
            ("3 errors generated.", None),
            ("OK (200)", None),
            ("FAILED (timeout)", None),
            ("Ran 3 tests in 0.1s\n\nOK (skipped=1)", Some(true)),
            ("OK (12 tests, 30 assertions)", Some(true)),
            ("2 passed, 1 error in 0.12s", Some(false)),
            ("", None),
        ] {
            assert_eq!(tests(said), is_good, "{said}");
        }
    }

    #[test]
    fn a_note_of_the_agents_own_is_no_message() {
        let sent = |prompt: &str| serde_json::json!({ "hook_event_name": "UserPromptSubmit", "prompt": prompt });
        assert_eq!(heard(&sent(" fix it ")), Some(Heard::Asked("fix it".to_owned())));
        assert_eq!(heard(&sent("/review 12")), Some(Heard::Asked("/review 12".to_owned())));
        for quiet in ["", "/clear", "/model opus", "<task-notification>\n<id>1</id>"] {
            assert_eq!(heard(&sent(quiet)), None, "{quiet}");
        }
    }

    #[test]
    fn what_it_does_not_know_is_nothing() {
        for input in ["", "[]", "{}", "{\"hook_event_name\":\"Stop\"", "{\"hook_event_name\":7}"] {
            assert_eq!(read(input.as_bytes()), None, "{input}");
        }
        let helper = serde_json::json!({ "hook_event_name": "Stop", "agent_id": "a1" });
        assert_eq!(heard(&helper), None);
        let call = serde_json::json!({
            "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "ls"},
        });
        assert_eq!(heard(&call), None);
    }

    #[test]
    fn a_question_of_the_agent_is_heard() {
        let ask = serde_json::json!({
            "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
            "tool_input": { "questions": [{ "question": "Keep the old jobs?" }] },
        });
        assert_eq!(heard(&ask), Some(Heard::Waits("Keep the old jobs?".to_owned())));
        let idle = serde_json::json!({
            "hook_event_name": "Notification", "notification_type": "idle_prompt", "message": "x",
        });
        assert_eq!(heard(&idle), None);
    }
}
