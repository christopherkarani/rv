//! Passwords in the notes that a person keeps for themselves.
//!
//! Nothing is made up there for others to see, and nothing is a name in code.
//! So `password: sommerregen` counts without a digit, and beside one password
//! `Hetzner: Maple-lantern42` is another.

use std::ops::Range;

use super::looks::is_example;
use super::names::is_password_name;
use super::passwords::{is_loosely_shuffled, is_made_of_examples, is_password};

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
        // `WLAN key: …`, on the back of a router
        let is_network = ["wlan", "wifi", "wi-fi", "wpa", "wpa2", "network"]
            .iter()
            .any(|word| label.to_lowercase().split(char::is_whitespace).any(|own| own == *word))
            && name.eq_ignore_ascii_case("key");
        let is_one = if is_password_name(name) {
            is_password(value) || is_a_word(value)
        } else if is_network {
            (8..=63).contains(&value.len())
        } else {
            is_private && label.len() <= 60 && is_password(value) && is_mixed(value)
        };
        is_one.then(|| (name, place(value)))
    });
    pairs
        .chain(text.lines().filter_map(after_a_sign_in).map(|value| ("password", place(value))))
        .collect()
}

/// `hetzner root …`, `wifi office  …`: a short line about a sign-in, and at
/// its end a word with three of the four things that a keyboard has.
fn after_a_sign_in(line: &str) -> Option<&str> {
    const SIGNS: [&str; 18] = [
        "account", "admin", "db", "ftp", "login", "mysql", "password", "pin", "postgres", "pw",
        "pwd", "root", "ssh", "user", "vpn", "wifi", "wi-fi", "wlan",
    ];
    const FACTORS: [&str; 5] = ["2fa", "mfa", "otp", "totp", "authenticator"];
    let value = line.split_whitespace().next_back()?.trim_matches(['"', '\'', '`']);
    let words = line.split(|c: char| c.is_whitespace() || ",:/|()".contains(c));
    let has_sign = words.clone().any(|word| SIGNS.contains(&&*word.to_lowercase()));
    let has = |is: fn(&u8) -> bool| usize::from(value.bytes().any(|b| is(&b)));
    let kinds = has(u8::is_ascii_digit)
        + has(u8::is_ascii_uppercase)
        + has(u8::is_ascii_lowercase)
        + usize::from(value.contains(['!', '$', '#', '?', '%', '&', '*', '^']));
    let is_short = words.clone().filter(|word| !word.is_empty()).count() <= 8;
    let is_one =
        (kinds >= 3 && is_password(value) && is_mixed(value)) || is_loosely_shuffled(value);
    // `github 2fa  …`, what a phone makes its codes from.
    let is_base32 = |b: u8| b.is_ascii_uppercase() || (b'2'..=b'7').contains(&b);
    let is_factor = value.len() >= 16
        && value.bytes().all(is_base32)
        && value.contains(|c: char| c.is_ascii_digit());
    if is_factor && is_short && words.clone().any(|word| FACTORS.contains(&&*word.to_lowercase())) {
        return Some(value);
    }
    (is_short && has_sign && is_one).then_some(value)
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
        let text = "hetzner root xC5v%v9zii\nmysql on db1: root / KtZwRqoPmXbVLs\nwifi office  Lantern-19PvMOCZ\n\
                    root cause in the parser\nssh to 10.0.0.2\nadmin since 2026-12-25\n\
                    github 2fa  UHTJR2QHBAXLDUKCCBQPBS67VFMLWFXJ\ndb root eztDZTaqgQwolbjB\n\
                    a user calls getUserByIdAndName\nWLAN key: 9165865549501346\nSort key: 12345678\n";
        let expected = "9165865549501346 xC5v%v9zii KtZwRqoPmXbVLs Lantern-19PvMOCZ UHTJR2QHBAXLDUKCCBQPBS67VFMLWFXJ \
                        eztDZTaqgQwolbjB";
        assert_eq!(found(text, false), expected);
        for line in ["password: required", "password: see below", "password: <yours>", "pw: test"] {
            assert_eq!(found(line, true), "", "{line}");
        }
    }
}
