//! How rv says that something went wrong: to a person in words, to an agent
//! or a script as JSON with what to do next.

use rv_core::{Error, redact};
use serde_json::{Value, json};

use super::{Mark, Surface, bold, grey, note, note_data, paint, plain, typed, way};

/// An error on standard error, with the way out when there is one.
pub(crate) fn error(error: &Error) {
    if is_for_a_person() {
        for line in as_words(error) {
            note(&line);
        }
    } else {
        note_data(&format!("{:#}", as_json(error)));
    }
}

/// Whether a person reads standard error.
pub(crate) fn is_for_a_person() -> bool {
    paint::surface(&std::io::stderr()) != Surface::Pipe && crate::person::marked().is_none()
}

fn as_words(error: &Error) -> Vec<String> {
    let text = error.to_string();
    let (first, more) = text.split_once('\n').unwrap_or((&text, ""));
    let mut lines = vec![format!("{} {}", Mark::Stopped, bold(&plain(first)))];
    if let Error::NeedsPerson { by, .. } = error {
        let why = match by {
            Some(agent) => format!("{agent} started this. Run it yourself, in another terminal."),
            None => "Run it yourself, in a terminal.".to_owned(),
        };
        lines.push(format!("  {}", grey(&why)));
    }
    let more = more.lines().flat_map(|line| super::wrapped_beside(&plain(line), 2));
    lines.extend(more.map(|line| format!("  {}", grey(&line))));
    if let Some(command) = try_this(error) {
        lines.extend([String::new(), way(say(command), command)]);
    }
    lines
}

fn as_json(error: &Error) -> Value {
    let reason = match error {
        Error::File { .. } => "file",
        Error::Damaged { .. } => "damaged",
        Error::NotFound { .. } => "not_found",
        Error::Usage { .. } => "usage",
        Error::Program { .. } => "program",
        Error::NeedsPerson { .. } => "needs_a_person",
        _ => "not_here",
    };
    let next = match error {
        Error::NeedsPerson { .. } => Some(json!({
            "say": "Ask your user to run this in their own terminal",
            "command": this_command(),
            "needs_you": true,
        })),
        _ => try_this(error).map(|command| {
            json!({
                "say": say(command),
                "command": typed(command),
                "needs_you": needs_you(command),
            })
        }),
    };
    let message = plain(&error.to_string().replace('\n', " "));
    let next: Vec<Value> = next.into_iter().collect();
    match error {
        Error::NeedsPerson { by: Some(agent), .. } => json!({
            "status": "error",
            "reason": reason,
            "message": message,
            "started_by": agent,
            "next": next,
        }),
        _ => json!({ "status": "error", "reason": reason, "message": message, "next": next }),
    }
}

const fn try_this(error: &Error) -> Option<&'static str> {
    match error {
        Error::NotFound { try_this, .. } | Error::Usage { try_this, .. } => *try_this,
        _ => None,
    }
}

/// Whether rv refuses this command to an agent, which then has to ask its
/// user.
fn needs_you(command: &str) -> bool {
    let words: Vec<&str> = command.split_whitespace().skip(1).collect();
    match words.as_slice() {
        [.., "--help"] => false,
        ["claude" | "codex" | "opencode" | "pi" | "agy" | "uninstall" | "browser", ..]
        | ["keys", "add" | "swap" | "copy" | "remove", ..]
        | ["mcp", "add" | "remove" | "fix", ..]
        | ["analytics", "on"] => true,
        ["protect", rest @ ..] => rest.iter().any(|word| ["off", "--off"].contains(word)),
        ["mcp", _, rest @ ..] => rest.iter().any(|word| ["on", "off"].contains(word)),
        _ => false,
    }
}

/// What a command is good for, in the words of the screens.
fn say(command: &str) -> &'static str {
    let command = command.strip_prefix("rv2").or_else(|| command.strip_prefix("rv"));
    match command.unwrap_or_default().trim() {
        "protect" => "See what each one stops",
        "log" => "See what agents did",
        "undo --list" => "See what can come back",
        "keys" => "See your keys",
        "--help" => "Every command",
        "setup" => "Set rv up",
        "doctor" => "See what is wrong",
        _ => "For example",
    }
}

/// The command line that was typed, for somebody else to type.
fn this_command() -> String {
    let words = std::env::args().skip(1);
    let line = words
        .map(|word| super::quoted(&word))
        .fold("rv".to_owned(), |line, word| format!("{line} {word}"));
    plain(&redact::command(&typed(&line)))
}

/// What a person sees first of an error: `✕ There is no command called x.`
pub(crate) fn wrong(message: &str) {
    note(&format!("{} {}", Mark::Stopped, bold(&plain(message))));
}

/// The same with a second sentence, which is not in bold.
pub(crate) fn wrong_but(message: &str, more: &str) {
    note(&format!("{} {} {}", Mark::Stopped, bold(&plain(message)), plain(more)));
}

/// A command line that rv does not understand, and what to type instead:
/// some words and the command.
pub(crate) fn unknown(reason: &str, message: &str, way_out: Option<(&str, &str)>) {
    let (say, command) = way_out.unwrap_or(("Every command", "rv --help"));
    if is_for_a_person() {
        wrong(message);
        note("");
        note(&way(say, command));
        return;
    }
    let needs_you = needs_you(command);
    let next = json!([{ "say": say, "command": typed(command), "needs_you": needs_you }]);
    let message = plain(message);
    let all = json!({"status": "error", "reason": reason, "message": message, "next": next});
    note_data(&format!("{all:#}"));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_agent_gets_the_way_out_as_data() {
        let error = Error::NotFound {
            what: "rv has no rules for vercel.\nIt knows docker and aws.".to_owned(),
            try_this: Some("rv protect"),
        };
        assert_eq!(
            as_json(&error),
            json!({
                "status": "error",
                "reason": "not_found",
                "message": "rv has no rules for vercel. It knows docker and aws.",
                "next": [{
                    "say": "See what each one stops",
                    "command": "rv2 protect",
                    "needs_you": false,
                }],
            })
        );
        let words: Vec<String> =
            as_words(&error).iter().map(|l| console::strip_ansi_codes(l).into_owned()).collect();
        assert_eq!(
            words,
            [
                "✕ rv has no rules for vercel.",
                "  It knows docker and aws.",
                "",
                "> See what each one stops: rv2 protect"
            ]
        );
    }

    #[test]
    fn an_agent_is_not_sent_where_rv_refuses_it() {
        for (command, needs) in [
            ("rv keys add STRIPE_SECRET_KEY", true),
            ("rv protect terraform off", true),
            ("rv mcp linear off", true),
            ("rv mcp linear", false),
            ("rv keys", false),
            ("rv undo --list", false),
        ] {
            assert_eq!(needs_you(command), needs, "{command}");
        }
    }

    #[test]
    fn what_only_a_person_can_do_is_passed_on_to_them() {
        let error =
            Error::NeedsPerson { deed: "add a key".to_owned(), by: Some("claude".to_owned()) };
        let said = as_json(&error);
        assert_eq!(said["reason"], "needs_a_person");
        assert_eq!(said["message"], "Only a person can add a key.");
        assert_eq!(
            (&said["started_by"], &said["next"][0]["needs_you"]),
            (&"claude".into(), &true.into())
        );
    }
}
