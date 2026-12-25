//! What rv says to a command line that it does not understand.

use std::ffi::OsString;
use std::process::ExitCode;

use clap::Parser as _;
use clap::error::{ContextKind, ContextValue, ErrorKind};

use crate::args::{Command, Rv};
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
    let error = match parse(words) {
        Ok(rv) => return Ok(rv.command),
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
    let message = match of {
        Some(first) if first != wrong => format!("{} has no {}.", typed(&format!("rv {first}")), {
            look::cut(&plain(&wrong), 40)
        }),
        _ => no_command(&wrong),
    };
    let right = text(ContextKind::SuggestedSubcommand).and_then(|right| {
        let words: Vec<OsString> = words
            .iter()
            .map(|word| if *word == *wrong { OsString::from(&right) } else { word.clone() })
            .collect();
        Some((parse(&words).ok()?, right, line(&words)?))
    });
    let Some((rv, right, line)) = right else {
        look::unknown("unknown_command", &message, None);
        return Err(ExitCode::from(USAGE));
    };
    if !look::is_for_a_person() || !person::is_here() {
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
            ("undo --lsit", "rv2 undo has no option --lsit."),
            ("undo a b", "rv2 undo has no use for b."),
            ("test", "rv2 test needs a command, in quotes."),
            ("run", "rv2 run needs a program to run."),
            ("keys add", "rv2 keys needs the name of a key."),
            ("log -n lots", "-n can't be lots."),
            ("log -n", "Something is missing after -n."),
            ("--lsit", "rv2 has no option --lsit."),
        ] {
            assert_eq!(mistake(line), said, "{line}");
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
