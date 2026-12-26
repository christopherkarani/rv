//! Commands written to make the guard hang, crash or give up quietly.
//!
//! The promise: every text gets an answer before the deadline, and a text the
//! guard cannot finish is stopped, not run.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

mod common;

use std::time::{Duration, Instant};

use common::{around, call, every_pack};
use rv_core::Judgement;
use rv_guard::judge_in_time;

fn ask(command: &str) -> (Judgement, Duration) {
    let (call, around) = (call(command), around(every_pack()));
    let start = Instant::now();
    let judgement = judge_in_time(&call, &around, rv_guard::DEADLINE);
    (judgement, start.elapsed())
}

const HARM: &str = "git reset --hard";

/// Padding around a harmful command. Each must end in a stop, whether because
/// the harm was found or because rv gave up.
#[test]
fn padding_never_hides_a_harmful_command() {
    let shapes: Vec<(&str, String)> = vec![
        ("spaces", format!("echo {} ; {HARM}", " ".repeat(60_000))),
        ("too long", format!("echo {} ; {HARM}", "a".repeat(70_000))),
        ("many commands", format!("{}{HARM}", ":;".repeat(30_000))),
        ("many pipes", format!("{}{HARM}", "a|".repeat(20_000))),
        ("round brackets", format!("{}{HARM}{}", "(".repeat(5_000), ")".repeat(5_000))),
        ("open brackets", format!("{HARM} {}", "( ".repeat(5_000))),
        ("braces", format!("{}{HARM};{}", "{ ".repeat(5_000), " };".repeat(5_000))),
        ("ifs", format!("{}{HARM}{}", "if :; then ".repeat(3_000), "; fi".repeat(3_000))),
        ("substitutions", format!("{}{HARM}{}", "$(".repeat(5_000), ")".repeat(5_000))),
        ("backquotes", format!("{} {HARM}", "`".repeat(9_999))),
        ("quotes", format!("{} ; {HARM}", "'\"".repeat(9_999))),
        ("backslashes", format!("{} ; {HARM}", "\\".repeat(20_000))),
        ("arithmetic", format!("{} ; {HARM}", "$((".repeat(5_000))),
        ("parameters", format!("{} ; {HARM}", "${a:-".repeat(5_000))),
        ("here-documents", format!("{}\n{HARM}", "cat <<A\n".repeat(3_000))),
        ("braces to expand", format!("echo {} ; {HARM}", "{a,b}".repeat(3_000))),
        ("shells in shells", {
            let mut text = HARM.to_owned();
            for _ in 0..40 {
                text = format!("sh -c {text:?}");
                if text.len() > 60_000 {
                    break;
                }
            }
            text
        }),
        ("finds in finds", format!("{}{HARM}", "find . -exec ".repeat(4_000))),
        ("shells before shells", format!("{}; {HARM}", "sh ".repeat(200))),
        ("dashes", format!("git {} ; {HARM}", "-a ".repeat(15_000))),
        ("near misses", format!("git {} ; {HARM}", "push origin main ".repeat(3_500))),
        ("odd letters", format!("{} ; {HARM}", "\u{212A}\u{17F}\u{200B}\u{FEFF}é漢".repeat(2_000))),
        ("null bytes", format!("echo \0\0 ; {HARM}")),
    ];
    for (name, text) in shapes {
        let (judgement, took) = ask(&text);
        println!("{name:<18} {took:>10.1?} {:?}", judgement.rules.first());
        assert!(judgement.stops(), "{name} ran");
        assert!(took < rv_guard::DEADLINE * 2, "{name} took {took:?}");
    }
}

/// Text with no harm in it that is merely long still runs.
#[test]
fn a_long_ordinary_script_runs() {
    let script = (0..400)
        .map(|i| format!("mkdir -p out/{i} && cp src/{i}.txt out/{i}/ # copy {i}\n"))
        .collect::<String>();
    let (judgement, took) = ask(&script);
    println!("800 commands: {took:?}");
    assert!(!judgement.stops(), "{judgement:?}");
}
