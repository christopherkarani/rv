//! Passwords in the notes that a person keeps for themselves.
//!
//! Nothing is made up there for others to see, and nothing is a name in code.
//! So `password: sommerregen` counts without a digit, and beside one password
//! `Hetzner: Maple-lantern42` is another.

use std::ops::Range;

use super::looks::is_example;
use super::names::is_password_name;
use super::passwords::{is_made_of_examples, is_password};

/// The values of the lines that are a label and one word. `is_private` when
/// the file is called like one with passwords, or has one in it.
pub(super) fn passwords(text: &str, is_private: bool) -> Vec<(&str, Range<usize>)> {
    let place = |value: &str| {
        let start = value.as_ptr() as usize - text.as_ptr() as usize;
        start..start + value.len()
    };
    let pairs = text.lines().filter_map(|line| {
        let (label, value) = [": ", " = ", " - ", "=", ":\t"].iter().find_map(|mark| {
            let (label, value) = line.split_once(mark)?;
            let value = value.trim().trim_matches(['"', '\'', '`']);
            let is_one = !value.is_empty() && !value.contains(char::is_whitespace);
            is_one.then_some((label.trim(), value))
        })?;
        let name = label.rsplit(char::is_whitespace).next()?;
        let is_one = if is_password_name(name) {
            is_password(value) || is_a_word(value)
        } else {
            is_private && label.len() <= 60 && is_password(value) && is_mixed(value)
        };
        is_one.then(|| (name, place(value)))
    });
    pairs.collect()
}

/// A word that somebody may use as a password, and not what they say of one.
fn is_a_word(value: &str) -> bool {
    const SAID: [&str; 24] = [
        "anything",
        "bitwarden",
        "disabled",
        "encrypted",
        "expired",
        "forgotten",
        "generated",
        "incorrect",
        "keychain",
        "lastpass",
        "missing",
        "nothing",
        "onepassword",
        "optional",
        "protected",
        "randomly",
        "redacted",
        "required",
        "somewhere",
        "undefined",
        "unchanged",
        "unknown",
        "unsupported",
        "whatever",
    ];
    (8..=64).contains(&value.len())
        && value.chars().all(|c| c.is_alphabetic() || "-_.!?".contains(c))
        && !SAID.contains(&&*value.to_lowercase())
        && !is_example(value)
        && !is_made_of_examples(value)
}

/// Not `2026-12-25T10` or `v2.3.1`.
fn is_mixed(value: &str) -> bool {
    let has = |is: fn(&u8) -> bool| value.bytes().any(|b| is(&b));
    value.len() >= 8
        && value.bytes().filter(u8::is_ascii_alphabetic).count() >= 5
        && (has(u8::is_ascii_uppercase) && has(u8::is_ascii_lowercase)
            || value.contains(['!', '$', '#', '?', '%', '&', '*']))
        && !value.contains(['/', '@', ','])
        && !value.ends_with(')')
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notes_have_passwords_without_a_name() {
        let found = |text: &str, is_private| {
            let all = passwords(text, is_private);
            all.into_iter().filter_map(|(_, at)| text.get(at)).collect::<Vec<_>>().join(" ")
        };
        let text = "root password: sommerregen\npwd = Regenbogen\nHetzner: Maple-lantern42\n\
                    Room: B-204\nServer: https://a.test\nSince: 2026-12-25T10:00\n";
        assert_eq!(found(text, false), "sommerregen Regenbogen");
        assert_eq!(found(text, true), "sommerregen Regenbogen Maple-lantern42");
        for line in ["password: required", "password: see below", "password: <yours>", "pw: test"] {
            assert_eq!(found(line, true), "", "{line}");
        }
    }
}
