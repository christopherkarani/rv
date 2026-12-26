//! What rv says to a command line that it does not understand.

use std::ffi::OsString;
use std::process::ExitCode;

use clap::Parser as _;
use clap::error::{ContextKind, ContextValue, ErrorKind};

use crate::args::{Command, Keys, Mcp, Rv};
use crate::look::{self, Question, blue, plain, typed};
use crate::{help, person};

/// As `sysexits.h` calls a wrong command line.
const USAGE: u8 = 64;

/// The command to run, or how it ended without one.
pub(crate) fn read(words: &[OsString]) -> Result<Option<Command>, ExitCode> {
    let first = words.first().map(|word| word.to_string_lossy());
    // `rv help undo`
    if first.as_deref() == Some("help") {
        return Err(page(words.get(1)));
    }
    // `rv version` and `rv status` are what other tools say.
    if words.len() == 1 && first.as_deref() == Some("version") {
        help::version();
        return Err(ExitCode::SUCCESS);
    }
    let is_status = first.as_deref() == Some("status") && words.get(1).is_none_or(is_option);
    let words = if is_status { words.get(1..).unwrap_or(&[]) } else { words };
    let error = match parse(words) {
        Ok(rv) => match not_a_key(rv.command.as_ref()) {
            Some(wrong) => return Err(no_word_for_keys(words, wrong)),
            None => return Ok(rv.command),
        },
        Err(error) => error,
    };
    match error.kind() {
        ErrorKind::DisplayHelp => Err(page(words.first().filter(|word| !is_option(word)))),
        ErrorKind::DisplayVersion => {
            help::version();
            Err(ExitCode::SUCCESS)
        }
        ErrorKind::InvalidSubcommand => meant(words, &error),
        _ => {
            look::unknown(
                "usage",
                &says(words, &error),
                Some(("See how it goes", &help_for(words))),
            );
            Err(ExitCode::from(USAGE))
        }
    }
}

fn parse(words: &[OsString]) -> Result<Rv, clap::Error> {
    Rv::try_parse_from(std::iter::once(OsString::from("rv")).chain(words.iter().cloned()))
}

/// Behind `rv keys` stands one key, or a word of rv's. This is neither.
fn not_a_key(command: Option<&Command>) -> Option<&str> {
    let Some(Command::Keys { action: Some(Keys::One(words)), .. }) = command else { return None };
    let first = words.first()?;
    let is_json = matches!(&**words, [_, option] if option == "--json");
    ((words.len() > 1 && !is_json) || KEYS.iter().any(|word| slips(first, word) == 1))
        .then_some(first)
}

/// What can stand behind `rv keys` besides a key.
const KEYS: [&str; 5] = ["add", "swap", "copy", "remove", "list"];

/// Vercel's word for them, and the others that people try.
const LIKE_KEYS: [&str; 5] = ["env", "envs", "secret", "secrets", "key"];

fn no_word_for_keys(words: &[OsString], wrong: &str) -> ExitCode {
    let message = format!("{} has no {}.", typed("rv keys"), look::cut(&plain(wrong), 40));
    let right = KEYS.iter().find(|word| slips(wrong, word) <= 2);
    let right = right.and_then(|right| {
        let meant = |word: &OsString| if word == wrong { right.into() } else { word.clone() };
        let line = line(&words.iter().map(meant).collect::<Vec<_>>())?;
        Some((format!("Did you mean {right}?"), line))
    });
    let right = right.as_ref().map(|(say, line)| (&**say, &**line));
    look::unknown(
        "unknown_command",
        &message,
        Some(right.unwrap_or(("See how it goes", "rv keys --help"))),
    );
    ExitCode::from(USAGE)
}

fn is_option(word: &OsString) -> bool {
    word.to_string_lossy().starts_with('-')
}

fn page(word: Option<&OsString>) -> ExitCode {
    let word = word.map(|word| word.to_string_lossy());
    if help::show(word.as_deref()) {
        return ExitCode::SUCCESS;
    }
    look::unknown("unknown_command", &no_command(&word.unwrap_or_default()), None);
    ExitCode::from(USAGE)
}

fn no_command(word: &str) -> String {
    format!("There is no command called {}.", look::cut(&plain(word), 40))
}

/// The page that explains what was typed.
fn help_for(words: &[OsString]) -> String {
    let word = words.first().filter(|word| !is_option(word));
    let word = word.map(|word| format!(" {}", plain(&word.to_string_lossy()))).unwrap_or_default();
    format!("rv{word} --help")
}

/// A word that is nearly one of rv's. A person is asked, and then it runs.
fn meant(words: &[OsString], error: &clap::Error) -> Result<Option<Command>, ExitCode> {
    let text = |kind| match error.get(kind) {
        Some(ContextValue::String(one)) => Some(one.clone()),
        Some(ContextValue::Strings(all)) => all.first().cloned(),
        _ => None,
    };
    let wrong = text(ContextKind::InvalidSubcommand).unwrap_or_default();
    let of = words.first().map(|word| word.to_string_lossy());
    let message = match &of {
        Some(first) if *first != wrong => {
            format!("{} has no {}.", typed(&format!("rv {first}")), {
                look::cut(&plain(&wrong), 40)
            })
        }
        _ => no_command(&wrong),
    };
    // These two are words of rv's that clap does not know.
    for (word, way) in
        [("status", ("See how rv is", "rv")), ("help", ("Every command", "rv --help"))]
    {
        if words.len() == 1 && slips(&wrong, word) == 1 {
            look::unknown("unknown_command", &message, Some(way));
            return Err(ExitCode::from(USAGE));
        }
    }
    if words.len() == 1 && LIKE_KEYS.contains(&&*wrong) {
        return keys_are_meant(&message);
    }
    let near = match error.get(ContextKind::SuggestedSubcommand) {
        Some(ContextValue::String(one)) => Some(one.clone()),
        Some(ContextValue::Strings(all)) => {
            all.iter().min_by_key(|one| slips(&wrong, one)).cloned()
        }
        _ => None,
    };
    let near = near.filter(|right| slips(&wrong, right) <= 2);
    let right = near.and_then(|right| {
        let words: Vec<OsString> = words
            .iter()
            .map(|word| if *word == *wrong { OsString::from(&right) } else { word.clone() })
            .collect();
        Some((parse(&words).ok()?, right, line(&words)?))
    });
    let Some((rv, right, line)) = right else {
        let is_first = of.as_deref() == Some(&*wrong);
        let now = is_first.then(|| called_now(&wrong)).flatten();
        look::unknown("unknown_command", &message, now);
        return Err(ExitCode::from(USAGE));
    };
    let is_offered = slips(&wrong, &right) == 1 && rv.command.as_ref().is_none_or(only_shows);
    if !is_offered || !look::is_for_a_person() || !person::is_here() {
        let say = format!("Did you mean {right}?");
        look::unknown("unknown_command", &message, Some((&say, &line)));
        return Err(ExitCode::from(USAGE));
    }
    look::wrong(&message);
    if Question::yes(&format!("Run {}?", blue(&typed(&line)))).put() == 0 {
        look::blank();
        return Ok(rv.command);
    }
    look::next("Every command", "rv --help");
    Err(ExitCode::from(USAGE))
}

/// `rv env`, as in other tools. What follows it there has other names here,
/// so only the word alone is taken for `rv keys`.
fn keys_are_meant(message: &str) -> Result<Option<Command>, ExitCode> {
    const THEY_ARE: &str = "rv calls them keys.";
    let rv = parse(&["keys".into()]).ok().filter(|_| look::is_for_a_person() && person::is_here());
    let Some(rv) = rv else {
        look::unknown(
            "unknown_command",
            &format!("{message} {THEY_ARE}"),
            Some(("See the keys", "rv keys")),
        );
        return Err(ExitCode::from(USAGE));
    };
    look::wrong_but(message, THEY_ARE);
    if Question::yes(&format!("Run {}?", blue(&typed("rv keys")))).put() == 0 {
        look::blank();
        return Ok(rv.command);
    }
    look::next("Every command", "rv --help");
    Err(ExitCode::from(USAGE))
}

/// What the Swift rv called something, and where that is now.
fn called_now(word: &str) -> Option<(&'static str, &'static str)> {
    Some(match word {
        "box" | "boxes" => ("Start Claude in a box", "rv claude"),
        "pack" | "packs" | "rules" => ("Choose what else rv stops", "rv protect"),
        "env" | "envs" | "key" | "secret" | "secrets" => {
            ("Keys your agents use and never see", "rv keys")
        }
        "explain" => ("See why a command was stopped", "rv why"),
        "history" | "audit" | "watch" => ("See what agents did", "rv log"),
        _ => return None,
    })
}

/// Whether a command only shows something. Then it can run on one Enter,
/// although it was not what was typed.
const fn only_shows(command: &Command) -> bool {
    match command {
        Command::Why { .. }
        | Command::Log { .. }
        | Command::Held { .. }
        | Command::Doctor { .. }
        | Command::Test { .. }
        | Command::Keys { action: None | Some(Keys::List { .. } | Keys::One(_)), .. }
        | Command::Mcp { action: None | Some(Mcp::List { .. }), .. }
        | Command::Analytics { turn: None } => true,
        Command::Undo { list, .. } => *list,
        Command::Protect { packs, .. } => packs.is_empty(),
        _ => false,
    }
}

/// How many letters are wrong, missing, too many or swapped.
pub(crate) fn slips(typed: &str, meant: &str) -> usize {
    let (a, b): (Vec<char>, Vec<char>) = (typed.chars().collect(), meant.chars().collect());
    let mut before: Vec<usize> = Vec::new();
    let mut row: Vec<usize> = (0..=b.len()).collect();
    for (i, x) in a.iter().enumerate() {
        let mut next = vec![i + 1];
        for (j, y) in b.iter().enumerate() {
            let at = |row: &[usize], at: usize| row.get(at).copied().unwrap_or(usize::MAX - 1);
            let mut least = at(&row, j) + usize::from(x != y);
            least = least.min(at(&row, j + 1) + 1).min(at(&next, j) + 1);
            let is_swapped = i > 0 && j > 0 && a.get(i - 1) == Some(y) && b.get(j - 1) == Some(x);
            if is_swapped {
                least = least.min(at(&before, j - 1) + 1);
            }
            next.push(least);
        }
        before = std::mem::replace(&mut row, next);
    }
    row.last().copied().unwrap_or(0)
}

/// The command line to type, when it can be shown as it is.
fn line(words: &[OsString]) -> Option<String> {
    let words: Option<Vec<String>> =
        words.iter().map(|word| Some(look::quoted(word.to_str()?))).collect();
    let line = plain(&format!("rv {}", words?.join(" ")));
    (line == rv_core::redact::command(&line)).then_some(line)
}

/// The other mistakes, in rv's words.
fn says(words: &[OsString], error: &clap::Error) -> String {
    let command = words.first().filter(|word| !is_option(word));
    let command = command.map(|word| format!("rv {}", plain(&word.to_string_lossy())));
    let command = typed(command.as_deref().unwrap_or("rv"));
    let text = |kind| match error.get(kind) {
        Some(ContextValue::String(one)) => plain(&rv_core::redact::command(one)),
        Some(ContextValue::Strings(all)) => plain(&all.join(" and ")),
        _ => String::new(),
    };
    let argument = text(ContextKind::InvalidArg);
    match error.kind() {
        ErrorKind::UnknownArgument if argument.starts_with('-') => {
            format!("{command} has no option {}.", look::cut(&argument, 40))
        }
        ErrorKind::UnknownArgument => {
            format!("{command} has no use for {}.", look::cut(&argument, 40))
        }
        ErrorKind::MissingRequiredArgument => format!("{command} needs {}.", missing(&argument)),
        ErrorKind::InvalidValue | ErrorKind::ValueValidation | ErrorKind::WrongNumberOfValues => {
            let value = text(ContextKind::InvalidValue);
            if value.is_empty() {
                format!("Something is missing after {}.", option(&argument))
            } else {
                format!("{} can't be {}.", option(&argument), look::cut(&value, 40))
            }
        }
        _ => format!("rv does not understand this {command} line."),
    }
}

/// `--for <SITE>` is `--for` to a person.
fn option(argument: &str) -> &str {
    argument.split_whitespace().next().unwrap_or(argument)
}

fn missing(argument: &str) -> String {
    let word = argument.trim_matches(|c: char| !c.is_ascii_alphanumeric()).to_lowercase();
    match word.as_str() {
        "command" => "a command, in quotes".to_owned(),
        "name" => "the name of a key".to_owned(),
        "program" => "a program to run".to_owned(),
        _ => "something more".to_owned(),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    fn mistake(line: &str) -> String {
        let words: Vec<OsString> = line.split_whitespace().map(OsString::from).collect();
        says(&words, &parse(&words).unwrap_err())
    }

    #[test]
    fn mistakes_are_said_in_rvs_words() {
        for (line, said) in [
            ("undo --lsit", "rv undo has no option --lsit."),
            ("undo a b", "rv undo has no use for b."),
            ("test", "rv test needs a command, in quotes."),
            ("run", "rv run needs a program to run."),
            ("keys swap", "rv keys needs the name of a key."),
            ("log -n lots", "-n can't be lots."),
            ("log -n", "Something is missing after -n."),
            ("--lsit", "rv has no option --lsit."),
        ] {
            assert_eq!(mistake(line), typed(said), "{line}");
        }
    }

    #[test]
    fn a_guess_runs_only_when_it_is_near_and_changes_nothing() {
        for (typed, meant, many) in [
            ("logs", "log", 1),
            ("lgo", "log", 1),
            ("udno", "undo", 1),
            ("status", "setup", 3),
            ("observe", "browser", 5),
            ("unlock", "undo", 3),
            ("", "log", 3),
        ] {
            assert_eq!(slips(typed, meant), many, "{typed} {meant}");
        }
        let shows = |line: &str| {
            let words: Vec<OsString> = line.split_whitespace().map(OsString::from).collect();
            only_shows(&parse(&words).unwrap().command.unwrap())
        };
        for line in
            ["log", "why", "undo --list", "keys", "keys list", "mcp ls", "doctor", "protect"]
        {
            assert!(shows(line), "{line}");
        }
        for line in ["undo", "setup", "uninstall", "keys add X", "protect aws", "claude", "run x"] {
            assert!(!shows(line), "{line}");
        }
    }

    #[test]
    fn a_line_is_shown_only_as_it_can_be_typed() {
        let words = |all: &[&str]| all.iter().map(OsString::from).collect::<Vec<_>>();
        assert_eq!(line(&words(&["test", "rm -rf x"])).unwrap(), "rv test 'rm -rf x'");
        let key = concat!("sk_live_", "51H8abcdefGHIJKLmnop");
        assert_eq!(line(&words(&["keys", "add", key])), None);
    }
}
