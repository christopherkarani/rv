//! The recorded stop cards, for every agent: `stop-shape` and
//! `self-protection` in `Tests/RVHooksTests/Fixtures`.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use rv_core::{Host, RuleId, Stop};
use rv_hooks::codec;
use serde_json::Value;

/// The cards were recorded for this first name.
const PERSON: Option<&str> = Some("Chris");

struct Recorded {
    name: String,
    exit: u8,
    stdout: String,
    stderr: String,
}

/// Reads `== name`, `exit 0`, `stdout …`, `stderr …` over several lines.
fn recorded(text: &str) -> Vec<Recorded> {
    let mut all: Vec<Recorded> = Vec::new();
    for line in text.lines() {
        if let Some(name) = line.strip_prefix("== ") {
            let name = name.to_owned();
            all.push(Recorded { name, exit: 0, stdout: String::new(), stderr: String::new() });
            continue;
        }
        let last = all.last_mut().unwrap();
        if let Some(exit) = line.strip_prefix("exit ") {
            last.exit = exit.parse().unwrap();
        } else if let Some(out) = line.strip_prefix("stdout ") {
            out.clone_into(&mut last.stdout);
        } else if let Some(err) = line.strip_prefix("stderr ") {
            err.clone_into(&mut last.stderr);
        } else if !line.is_empty() {
            last.stderr.push('\n');
            last.stderr.push_str(line);
        }
    }
    all
}

fn same(host: Host, stop: &Stop, recorded: &Recorded) {
    let reply = codec(host).stop(stop, PERSON);
    let name = format!("{host}: {}", recorded.name);
    assert_eq!(but_for_the_rule(&reply.stdout), but_for_the_rule(&recorded.stdout), "{name}");
    assert_eq!(reply.stderr, recorded.stderr, "{name}");
    assert_eq!(reply.exit, recorded.exit, "{name}");
}

/// The recordings name the rules of the rv they were made with.
fn but_for_the_rule(answer: &str) -> Value {
    let mut answer: Value = serde_json::from_str(answer).unwrap();
    answer.as_object_mut().unwrap().remove("rule");
    if let Some(decision) = answer.pointer_mut("/hookSpecificOutput") {
        decision
            .as_object_mut()
            .unwrap()
            .retain(|name, _| !["ruleId", "packId", "severity"].contains(&name.as_str()));
    }
    answer
}

fn stop(rule: Option<&'static str>, reason: &str, excerpt: &str) -> Stop {
    Stop {
        rule: rule.map(RuleId::fixed),
        reason: reason.to_owned(),
        instead: None,
        instead_note: None,
        yours_to_run: true,
        excerpt: excerpt.to_owned(),
    }
}

fn reset_hard(excerpt: &str) -> Stop {
    Stop {
        instead: Some("git stash".to_owned()),
        instead_note: Some("sets them aside; git stash pop brings them back".to_owned()),
        ..stop(Some("git/discard-changes"), "throws away changes you haven't committed", excerpt)
    }
}

fn shapes(name: &str) -> Stop {
    let secret = |command: &str| reset_hard(&rv_core::redact::command(command));
    match name {
        "reset-hard, ask tier" => reset_hard("git reset --hard origin/main"),
        "rm -rf home, who_acts" => Stop {
            yours_to_run: false,
            ..stop(Some("places/delete-home"), "deletes your home folder", "rm -rf ~")
        },
        "unresolved invocation" => {
            stop(None, "rv couldn't tell what program this runs", "$TOOL --apply")
        }
        "rvd timed out" => Stop {
            instead: Some("rv doctor".to_owned()),
            instead_note: Some("finds and fixes it".to_owned()),
            ..stop(None, "rv didn't answer in time, so nothing ran", "")
        },
        // What the four hold is made up, and the card may not show it.
        "secret-bearing command 1" => {
            secret("git clone https://bob:hunter2hunter2@github.com/acme/app.git")
        }
        "secret-bearing command 2" => secret(concat!(
            "GITHUB_TOKEN=ghp_",
            "0123456789abcdefghijABCDEFGHIJ456789 git reset --hard"
        )),
        // `rv_core::redact` leaves the word `Bearer`, which is no secret.
        "secret-bearing command 3" => {
            reset_hard("curl -H 'Authorization: [redacted] [redacted]' https://api.github.com/user")
        }
        "secret-bearing command 4" => {
            secret(concat!("rm -rf ~ # ghp_", "0123456789abcdefghijABCDEFGHIJ456789"))
        }
        other => panic!("a new recorded card: {other}"),
    }
}

#[test]
fn stop_cards_are_the_recorded_ones() {
    for host in Host::ALL {
        let all = recorded(&rv_testkit::stop_shapes(host).unwrap());
        assert_eq!(all.len(), 8, "{host}");
        for one in &all {
            same(host, &shapes(&one.name), one);
        }
    }
}

#[test]
fn self_protection_cards_are_the_recorded_ones() {
    let folder = rv_testkit::repository().join("Tests/RVHooksTests/Fixtures/self-protection");
    for host in Host::ALL {
        let text = std::fs::read_to_string(folder.join(format!("{host}.txt"))).unwrap();
        let all = recorded(&text);
        assert_eq!(all.len(), 2, "{host}");
        for one in &all {
            let instead = (one.name == "rv secrets set STRIPE_KEY")
                .then(|| "rv secrets set --help".to_owned());
            let reason = "agents can't change rv's settings";
            let stop = Stop { instead, ..stop(Some("rv/weakens"), reason, &one.name) };
            same(host, &stop, one);
        }
    }
}

/// Where rv gave up on a command, the way out is to say it another way.
#[test]
fn a_command_rv_cannot_finish() {
    let stop = Stop {
        instead: Some("split it into smaller commands".to_owned()),
        ..stop(None, "is too tangled for rv to read", "")
    };
    assert_eq!(
        rv_hooks::card::for_agent(&stop, None),
        "✕ Stopped · is too tangled for rv to read\n  Safer  split it into smaller commands\n\
         Don't retry it as it is. Do that instead, or ask your user to run it, in their own \
         terminal."
    );
}

/// Nobody should run it, and there is something else to do.
#[test]
fn a_command_for_nobody_with_a_way_out() {
    let stop = Stop {
        instead: Some("use a git command".to_owned()),
        yours_to_run: false,
        ..stop(Some("places/change-git-folder"), "deletes .git", "rm -rf .git")
    };
    assert_eq!(
        rv_hooks::card::for_agent(&stop, None),
        "✕ Stopped · deletes .git\n  rm -rf .git\n  nothing brings it back\n  \
         Safer  use a git command\nDon't retry it or reword it. Do the safer thing, or tell your \
         user what you needed. Don't ask your user to run this."
    );
}
