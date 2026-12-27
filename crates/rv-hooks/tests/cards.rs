//! The recorded stop cards, for every agent: `stop-shape` and
//! `self-protection` in `rv-testkit/fixtures`.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use rv_core::{Deed, Host, RuleId, Stop};
use rv_hooks::codec;
use serde_json::Value;

/// The cards were recorded for this first name.
const PERSON: Option<&str> = Some("Sam");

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
        deed: Deed::Run,
        names: Vec::new(),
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
        "no answer in time" => Stop {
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
        let all = recorded(&rv_testkit::stop_shapes(host));
        assert_eq!(all.len(), 8, "{host}");
        for one in &all {
            same(host, &shapes(&one.name), one);
        }
    }
}

#[test]
fn self_protection_cards_are_the_recorded_ones() {
    for host in Host::ALL {
        let all = recorded(&rv_testkit::self_protection(host));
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
        "✕ rv stopped this · is too tangled for rv to read\n  Safer  split it into smaller commands\n\
         Don't retry it as it is. Do that instead, or ask your user to run it, in their own \
         terminal.\nrv2 why explains it."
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
        "✕ rv stopped this · deletes .git\n  rm -rf .git\n  nothing brings it back\n  \
         Safer  use a git command\nDon't retry it or reword it. Do the safer thing, or tell your \
         user what you needed. Don't ask your user to run this.\nrv2 why explains it."
    );
}

/// A person opens a file, and does not run it.
#[test]
fn a_file_is_opened_or_changed_and_not_run() {
    let file =
        |deed, reason: &str| Stop { deed, ..stop(Some("secrets/id-rsa"), reason, "~/.ssh/id_rsa") };
    let open = file(Deed::Open, "opens id_rsa, which holds keys");
    assert_eq!(
        rv_hooks::card::for_person(&open),
        "✕ rv stopped this · opens id_rsa, which holds keys\n  ~/.ssh/id_rsa\n\n  \
         You    meant it? open it yourself\n  Why    rv2 why"
    );
    assert_eq!(
        rv_hooks::card::for_agent(&open, None),
        "✕ rv stopped this · opens id_rsa, which holds keys\n  ~/.ssh/id_rsa\n\
         Don't retry it or reword it. Tell your user what you needed. Only your user can open \
         it.\nrv2 why explains it."
    );
    let change = file(Deed::Change, "changes id_rsa, which holds keys");
    assert_eq!(rv_hooks::card::next(&change), "meant it? change it yourself");
}

/// The names in a file with keys are what the agent mostly wanted.
#[test]
fn a_file_with_keys_gives_their_names() {
    let names = ["STRIPE_SECRET_KEY", "PORT"].map(str::to_owned).to_vec();
    let mut stop = Stop { names, ..stop(Some("secrets/env"), ".env holds keys", "cat .env") };
    assert_eq!(
        rv_hooks::card::for_person(&stop),
        "✕ rv stopped this · .env holds keys\n  \
         It sets STRIPE_SECRET_KEY and PORT. rv doesn't show their values.\n\n  \
         You    meant it? run it yourself, in your terminal\n  Why    rv2 why"
    );
    assert_eq!(
        rv_hooks::card::for_agent(&stop, None),
        "✕ rv stopped this · .env holds keys\n  \
         It sets STRIPE_SECRET_KEY and PORT. rv doesn't show their values.\n\
         Don't retry it or reword it. Go on with the names. If something needs the values, ask \
         your user. Only your user can run it, in their own terminal.\nrv2 why explains it."
    );
    stop.names = (0..9).map(|nth| format!("KEY_{nth}")).collect();
    let card = rv_hooks::card::for_person(&stop);
    assert!(card.contains("It sets KEY_0, KEY_1, KEY_2, KEY_3, KEY_4 and 4 more."), "{card}");
}

/// Antigravity's manual names these two for a stop. It may throw away an
/// answer with anything else in it, and the stop with it.
#[test]
fn antigravity_reads_nothing_it_does_not_know() {
    let stops = [
        stop(Some("git/discard-changes"), "throws away changes", "git reset --hard"),
        stop(None, "rv couldn't read this request, so nothing ran", ""),
    ];
    for stop in &stops {
        let reply = codec(Host::Antigravity).stop(stop, PERSON);
        let answer: Value = serde_json::from_str(&reply.stdout).unwrap();
        let names: Vec<&str> = answer.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!((names, reply.exit), (vec!["decision", "reason"], 0));
        assert_eq!(answer["decision"], "deny");
    }
}

/// Where an agent has a place for a line, the person reads what rv kept. The
/// call runs either way.
#[test]
fn what_rv_kept_is_told_quietly() {
    let line = rv_hooks::card::kept(12, None);
    assert_eq!(line, "rv kept 12 files · rv2 undo");
    assert_eq!(rv_hooks::card::kept(1, None), "rv kept 1 file · rv2 undo");
    let not = Some("db/big.bin and 2 more");
    assert_eq!(
        rv_hooks::card::kept(3, not),
        "rv kept 3 files, but not db/big.bin and 2 more · rv2 undo"
    );
    assert_eq!(rv_hooks::card::kept(0, not), "rv could not keep db/big.bin and 2 more · rv2 why");
    for host in Host::ALL {
        let (told, run) = (codec(host).run_and_tell(&line), codec(host).run());
        assert_eq!(told.exit, 0, "{host}");
        match host {
            Host::Claude | Host::Codex => {
                assert_eq!(told.stdout, r#"{"systemMessage":"rv kept 12 files · rv2 undo"}"#);
            }
            Host::Opencode | Host::Pi => {
                assert_eq!((&told.stdout, &told.stderr), (&run.stdout, &line), "{host}");
            }
            _ => assert_eq!((told.stdout, told.stderr), (run.stdout, run.stderr), "{host}"),
        }
    }
}
