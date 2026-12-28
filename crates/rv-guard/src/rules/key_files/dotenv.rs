//! What a `.env` file calls its keys, for the stop card. An agent that knows
//! the names can mostly go on without the values.
//!
//! A value must never pass for a name. A key that was pasted into the file on
//! a line of its own can end in `=` and then looks like one. So the names are
//! given only when every line of the file reads as rv expects, and otherwise
//! none.

use std::fs::File;
use std::io::Read as _;
use std::path::Path;

/// More than any file of this kind holds.
const MOST_BYTES: u64 = 256 * 1024;
const MOST_NAMES: usize = 100;

/// The names in the file at `place`, in its order. None when there is no such
/// file, or when rv does not understand all of it.
pub(super) fn names(place: &Path) -> Vec<String> {
    read(place).and_then(|text| names_in(&text)).unwrap_or_default()
}

/// Whether a command that shows each line up to its `=` shows no key: every
/// line is a remark or one name with its whole value. A key of several lines
/// has lines without a `=`. A file that is not there yet shows nothing.
pub(super) fn is_plain(place: &Path) -> bool {
    let is_one =
        place.to_str().is_some_and(|place| !place.contains(['*', '?', '[', '{', '$', '…']));
    let is_line = |line: &str| names_in(line).is_some();
    is_one && (!place.exists() || read(place).is_some_and(|text| text.lines().all(is_line)))
}

fn read(place: &Path) -> Option<String> {
    // Asked before it is opened: opening a pipe would wait for its writer.
    if !place.metadata().is_ok_and(|it| it.is_file() && it.len() <= MOST_BYTES) {
        return None;
    }
    let mut text = String::new();
    File::open(place).ok()?.take(MOST_BYTES).read_to_string(&mut text).ok()?;
    Some(text)
}

fn names_in(text: &str) -> Option<Vec<String>> {
    let mut names: Vec<String> = Vec::new();
    // The quote that a value of several lines still waits for.
    let mut open: Option<char> = None;
    for line in text.trim_start_matches('\u{feff}').lines() {
        if let Some(quote) = open {
            if let Some(rest) = after_quote(line, quote) {
                is_end(rest).then_some(())?;
                open = None;
            }
            continue;
        }
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let line = line.strip_prefix("export ").map_or(line, str::trim_start);
        let (name, value) = line.split_once('=')?;
        let (name, value) = (name.trim_end(), value.trim_start());
        // `ABCD=` and `ABCD==` can be the end of a key.
        let is_end_of_key = value.starts_with('=') || value.is_empty() && !name.contains('_');
        if !is_name(name) || is_end_of_key {
            return None;
        }
        if let Some(quote) = value.chars().next().filter(|c| matches!(c, '"' | '\'' | '`')) {
            match after_quote(value.get(1..)?, quote) {
                Some(rest) => is_end(rest).then_some(())?,
                None => open = Some(quote),
            }
        }
        if !names.iter().any(|known| known == name) {
            names.push(name.to_owned());
        }
    }
    (open.is_none() && names.len() <= MOST_NAMES).then_some(names)
}

/// What follows the closing quote, or `None` when the line has none.
fn after_quote(line: &str, quote: char) -> Option<&str> {
    let mut escaped = false;
    for (at, c) in line.char_indices() {
        if escaped {
            escaped = false;
        } else if c == '\\' && quote == '"' {
            escaped = true;
        } else if c == quote {
            return line.get(at + c.len_utf8()..);
        }
    }
    None
}

/// Whether nothing but a remark follows a value.
fn is_end(rest: &str) -> bool {
    let rest = rest.trim();
    rest.is_empty() || rest.starts_with('#')
}

/// `STRIPE_SECRET_KEY`, `next_public_url`: words that a person wrote. Keys
/// mix cases, or have digits all over, or no words.
fn is_name(text: &str) -> bool {
    let has = |is: fn(&u8) -> bool| text.bytes().any(|b| is(&b));
    text.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
        && text.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        && !(has(u8::is_ascii_uppercase) && has(u8::is_ascii_lowercase))
        && text.len() <= 64
        && text.split('_').all(|word| word.len() <= 16 && numbers(word) <= 1)
}

/// `OAUTH2` has one, and `AB12CD34` two.
fn numbers(word: &str) -> usize {
    word.split(|c: char| !c.is_ascii_digit()).filter(|digits| !digits.is_empty()).count()
}

#[cfg(test)]
mod tests {
    use super::names_in;

    fn names(text: &str) -> Vec<String> {
        names_in(text).unwrap_or_default()
    }

    #[test]
    fn a_plain_file_gives_its_names() {
        let text = "# Payments\nSTRIPE_SECRET_KEY=abc\nexport PORT=3000 # local\n\n\
                    S3_BUCKET = 'x' # where\nNOT_YET=\nPORT=4000\nnext_public_url=\"http://a\"\n";
        let wanted = ["STRIPE_SECRET_KEY", "PORT", "S3_BUCKET", "NOT_YET", "next_public_url"];
        assert_eq!(names(text), wanted);
    }

    #[test]
    fn a_value_of_several_lines_gives_only_its_name() {
        let text = "KEY=\"-----BEGIN\nTOPSECRET=\nINNER_VALUE=abc\n-----END\"\nPORT=1\n";
        assert_eq!(names(text), ["KEY", "PORT"]);
        // A quote inside the other kind, and one that is escaped.
        assert_eq!(names("A='say \"'\nB=\"a \\\" b\"\nC=1"), ["A", "B", "C"]);
    }

    #[test]
    fn a_file_with_anything_else_in_it_gives_nothing() {
        for odd in [
            // Keys of several lines without quotes.
            "KEY=-----BEGIN\nMIIEabc\nQWERTY==\nPORT=1",
            "KEY=\nQWERTY==",
            "QWERTYQWERTYQWERTY=",
            "AB12CD34EF=x",
            "JBSWYDPEHPK=",
            "aGVsbG8=",
            // A quote that never ends hides what is a value.
            "A=\"abc\nB=1",
            "A=\"abc\" def\nB=1",
            "just text",
            "a-b=1",
            "=1",
        ] {
            assert_eq!(names_in(odd).unwrap_or_default(), [""; 0], "{odd}");
        }
    }
}
