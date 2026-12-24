//! Random changes to the corpus commands.
//!
//! Two promises. Whatever the text, the guard answers, and in time. And a
//! command that stops still stops when only its spelling changes: more
//! spaces, quotes around a word, a line break.
//!
//! The changes are the same in every run. `RV_FUZZ=40` makes forty times as
//! many, which is worth a try after work on the reader.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::path::PathBuf;
use std::time::{Duration, Instant};

use rv_core::{CallKind, Config, Host, Judgement, ToolCall};
use rv_guard::{Around, judge, packs};
use rv_testkit::Expected;

/// A debug build is some twenty times slower.
const LIMIT: Duration = Duration::from_millis(if cfg!(debug_assertions) { 2_000 } else { 100 });

/// Marsaglia's xorshift: small, and the same on every computer.
struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: usize) -> usize {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        usize::try_from(self.0 % sides.max(1) as u64).unwrap()
    }

    fn pick<'a, T>(&mut self, from: &'a [T]) -> &'a T {
        &from[self.roll(from.len())]
    }
}

fn rounds() -> usize {
    std::env::var("RV_FUZZ").ok().and_then(|n| n.parse().ok()).unwrap_or(1)
}

fn ask(command: &str) -> Judgement {
    let around = Around {
        config: Config { packs: packs::all().iter().map(|p| p.id.to_owned()).collect() },
        home: PathBuf::from("/Users/ann"),
        rv_root: PathBuf::from("/Users/ann/.rv2"),
        project: Some(PathBuf::from("/Users/ann/work/app")),
    };
    let call = ToolCall {
        host: Host::Claude,
        session: None,
        cwd: around.project.clone(),
        kind: CallKind::Shell(command.to_owned()),
    };
    judge(&call, &around)
}

fn commands() -> Vec<(Expected, String)> {
    let rows = rv_testkit::corpora().into_iter().flat_map(|corpus| corpus.rows);
    rows.filter_map(|row| Some((row.expected?, row.command?))).collect()
}

/// Pieces that open something, close something or mean something elsewhere.
const AWKWARD: [&str; 40] = [
    "$(",
    ")",
    "`",
    "(",
    "((",
    "))",
    "{",
    "}",
    "${",
    "$((",
    "<(",
    "<<E\n",
    "<<'E'\n",
    "\nE\n",
    "<<<",
    "'",
    "\"",
    "$'",
    "\\",
    "\\\n",
    "\n",
    "\r\n",
    "|",
    "||",
    "&",
    "&&",
    ";",
    ";;",
    "[[ ",
    " ]]",
    "!(",
    "if ",
    "then ",
    "case x in ",
    "for x in ",
    "done",
    " #",
    "\0",
    "\u{FEFF}",
    "漢",
];

#[test]
fn any_text_gets_an_answer_in_time() {
    let commands = commands();
    let mut dice = Dice(0x5EED_0001);
    let _ = ask("true");
    let mut slowest = (Duration::ZERO, String::new());
    for _ in 0..rounds() {
        for (_, command) in &commands {
            let text = mangled(command, &commands, &mut dice);
            // The computer may be busy with something else: the best of
            // three is what the guard needs.
            let took = (0..3)
                .map(|_| {
                    let start = Instant::now();
                    let _ = ask(&text);
                    start.elapsed()
                })
                .find_or_least(LIMIT);
            assert!(took < LIMIT, "{took:?} for {text:?}");
            if took > slowest.0 {
                slowest = (took, text);
            }
        }
    }
    println!("slowest: {:?} {:?}", slowest.0, slowest.1.chars().take(200).collect::<String>());
}

trait Least {
    /// The first below the limit, or the least of them all.
    fn find_or_least(self, limit: Duration) -> Duration;
}

impl<I: Iterator<Item = Duration>> Least for I {
    fn find_or_least(self, limit: Duration) -> Duration {
        let mut least = Duration::MAX;
        for one in self {
            least = least.min(one);
            if least < limit {
                break;
            }
        }
        least
    }
}

/// One to six random changes.
fn mangled(command: &str, others: &[(Expected, String)], dice: &mut Dice) -> String {
    let mut text: Vec<char> = command.chars().collect();
    for _ in 0..=dice.roll(6) {
        let at = dice.roll(text.len() + 1);
        match dice.roll(8) {
            0 => {
                text.truncate(at);
            }
            1 => {
                let to = (at + dice.roll(8)).min(text.len());
                text.drain(at..to);
            }
            2 => {
                let to = (at + dice.roll(24)).min(text.len());
                let part = text[at..to].to_vec();
                for _ in 0..dice.roll(60) {
                    text.splice(at..at, part.iter().copied());
                }
            }
            3 => {
                let other: Vec<char> = dice.pick(others).1.chars().collect();
                text.splice(at..at, other);
            }
            4 => {
                let piece = dice.pick(&AWKWARD).repeat(1 + dice.roll(80));
                text.splice(at..at, piece.chars());
            }
            _ => {
                text.splice(at..at, dice.pick(&AWKWARD).chars());
            }
        }
    }
    text.into_iter().collect()
}

#[test]
fn spelling_never_turns_a_stop_into_a_run() {
    let mut dice = Dice(0x5EED_0002);
    let mut ran = Vec::new();
    let mut count = 0;
    for (expected, command) in commands() {
        // What rv says about its own commands depends on their spelling: a
        // hidden one runs, and rvd asks the person.
        // Text that is no shell command, such as SQL on its own, has no words
        // to quote.
        let reading = rv_shell::read(&command, &rv_shell::Limits::default());
        let unreadable = reading.unread.contains(&rv_shell::Unread::BadSyntax);
        if expected == Expected::SelfProtection || unreadable || !ask(&command).stops() {
            continue;
        }
        for _ in 0..rounds() * 4 {
            let Some(text) = respelled(&command, &mut dice) else { break };
            count += 1;
            if !ask(&text).stops() {
                ran.push(format!("{command:?}\n    {text:?}"));
            }
        }
    }
    println!("{count} respelled commands");
    assert!(ran.is_empty(), "{} of {count} run now:\n{}", ran.len(), ran.join("\n"));
}

/// The command with one to three changes that mean nothing to a shell.
fn respelled(command: &str, dice: &mut Dice) -> Option<String> {
    let mut text = command.to_owned();
    for _ in 0..=dice.roll(3) {
        let (spaces, words) = plain_parts(&text);
        match dice.roll(3) {
            0 if !words.is_empty() => {
                let (from, to) = *dice.pick(&words);
                let word = &text[from..to];
                let middle = 1.min(word.len() - 1);
                let quoted = match dice.roll(5) {
                    0 => format!("'{word}'"),
                    1 => format!("\"{word}\""),
                    2 => format!("\\{word}"),
                    3 => format!("{}''{}", &word[..middle], &word[middle..]),
                    _ => format!("{}\\\n{}", &word[..middle], &word[middle..]),
                };
                text.replace_range(from..to, &quoted);
            }
            1 if !spaces.is_empty() => {
                let at = *dice.pick(&spaces);
                text.replace_range(at..=at, dice.pick(&["  ", "\t", " \\\n", " \\\n  "]));
            }
            _ => {
                if text.contains("<<") {
                    text.insert_str(0, dice.pick(&["\n", " ", "\t\n"]));
                } else {
                    text = format!(
                        "{}{text}{}",
                        dice.pick(&["\n", " ", ""]),
                        dice.pick(&["\n", " ", "\n\n"])
                    );
                }
            }
        }
    }
    (text != command).then_some(text)
}

/// Where the shell sees a space between words, and where a word of plain
/// letters stands. Both outside quotes, before any here-document.
fn plain_parts(text: &str) -> (Vec<usize>, Vec<(usize, usize)>) {
    let (mut spaces, mut words) = (Vec::new(), Vec::new());
    // Quoting an alias, or the `-p` of `time -p`, does change what it means.
    let quotable = !text.contains("alias") && !text.contains("time ");
    let end = text.find("<<").unwrap_or(text.len());
    let bytes = &text.as_bytes()[..end];
    let mut quote = None;
    let mut escaped = false;
    let mut start = None;
    for at in 0..=bytes.len() {
        let byte = bytes.get(at).copied().unwrap_or(b' ');
        if quote.is_none() && !escaped && byte == b' ' {
            if let Some(from) = start.take()
                && at < bytes.len()
                && quotable
                && is_plain(&text[from..at])
            {
                words.push((from, at));
            }
            if at < bytes.len() {
                spaces.push(at);
            }
            start = Some(at + 1);
            continue;
        }
        match (quote, byte) {
            _ if escaped => escaped = false,
            (None | Some(b'"'), b'\\') => escaped = true,
            (None, b'\'' | b'"' | b'`') => quote = Some(byte),
            // Nothing after a comment, or after a bracket, which may hold
            // anything.
            (None, b'#' | b'(' | b'{' | b'[' | b'\n') => break,
            (Some(open), byte) if open == byte => quote = None,
            _ => {}
        }
    }
    (spaces, words)
}

fn is_plain(word: &str) -> bool {
    const RESERVED: [&str; 18] = [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
        "esac", "select", "function", "time", "coproc", "select",
    ];
    let letters = |c: char| c.is_ascii_alphanumeric() || "-_./".contains(c);
    word.len() > 1 && word.chars().all(letters) && !RESERVED.contains(&word)
}
