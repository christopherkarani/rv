//! What must stay the same in a file before rv puts a key back into it.
//!
//! A box could otherwise change where a key goes: with another address beside
//! it, the next program that reads the file sends the key there.

use super::names::{in_words, words};
use super::{Kind, entry};

/// The parts of a text in which rv puts a key back when nobody changed them.
/// Where a sign-in goes can stand on another line than the key, so a file of
/// sign-ins is one part.
pub(crate) fn parts(text: &str, kind: Option<Kind>) -> Vec<&str> {
    match kind {
        Some(Kind::Dotenv) => {
            let (mut parts, mut rest) = (Vec::new(), text);
            while !rest.is_empty() {
                let (part, after) = entry(rest);
                parts.push(part);
                rest = after;
            }
            parts
        }
        Some(Kind::Settings) => chunks(text),
        Some(Kind::Yarnrc | Kind::Netrc | Kind::Pypirc) => vec![text],
        _ => text.split_inclusive('\n').collect(),
    }
}

/// Parts that mean the same as long as nobody changes them: a section, or a
/// setting with all that is below it.
fn chunks(text: &str) -> Vec<&str> {
    let has_sections = text.lines().any(|line| line.starts_with('['));
    let begins = |line: &str| match line.chars().next() {
        Some('[') => true,
        Some(first) => !has_sections && !first.is_whitespace() && !"}])".contains(first),
        None => false,
    };
    let (mut chunks, mut start, mut at) = (Vec::new(), 0, 0);
    for line in text.split_inclusive('\n') {
        if begins(line) && at > start {
            chunks.extend(text.get(start..at));
            start = at;
        }
        at += line.len();
    }
    chunks.extend(text.get(start..));
    chunks
}

/// The beginning and the end of a changed part that mean what they did, when
/// what changed between them says nothing about where a key goes: a note, or a
/// setting such as `debug = true`. The rest is new, or was changed.
pub(crate) fn mean_the_same<'a>(old: &str, new: &'a str) -> Option<(&'a str, &'a str)> {
    let (was, is): (Vec<_>, Vec<_>) = (lines(old), lines(new));
    if was.first().map(|line| line.trim_end()) != is.first().map(|line| line.trim_end()) {
        return None;
    }
    // In JSON, a line gets a comma when another one follows it.
    let bare = |line: &str| line.trim_end().trim_end_matches(',').to_owned();
    let same = |one: &(&&str, &&str)| bare(one.0) == bare(one.1);
    let first = was.iter().zip(&is).take_while(same).count();
    let most = was.len().min(is.len()) - first;
    let last = was.iter().rev().zip(is.iter().rev()).take(most).take_while(same).count();
    let gone = was.get(first..was.len() - last)?;
    let come = is.get(first..is.len() - last)?;
    let after = is.get(is.len() - last..)?;
    // A line further out would put the ones below it under another name.
    let next = after.iter().find(|line| !line.trim().is_empty()).map_or(0, |line| indent(line));
    let is_harmless =
        |line: &&str| line.trim().is_empty() || (indent(line) >= next && !says_where(line));
    if !gone.iter().chain(come).all(is_harmless) {
        return None;
    }
    let end: usize = after.iter().map(|line| line.len()).sum();
    let start: usize = is.get(..first)?.iter().map(|line| line.len()).sum();
    Some((new.get(..start)?, new.get(new.len() - end..)?))
}

fn lines(text: &str) -> Vec<&str> {
    text.split_inclusive('\n').collect()
}

fn indent(line: &str) -> usize {
    line.len() - line.trim_start_matches([' ', '\t']).len()
}

/// Whether a line may name a place, a program or another block of settings.
/// Only a line of plain words and signs does not.
fn says_where(line: &str) -> bool {
    const PLACES: [&str; 46] = [
        "URL",
        "URI",
        "HOST",
        "HOSTNAME",
        "HOSTS",
        "ENDPOINT",
        "SERVER",
        "SERVERS",
        "ADDRESS",
        "ADDR",
        "REGISTRY",
        "PROXY",
        "DOMAIN",
        "COMMAND",
        "CMD",
        "ARGS",
        "EXEC",
        "RUN",
        "PATH",
        "FILE",
        "SOURCE",
        "INCLUDE",
        "IMPORT",
        "EXTENDS",
        "MACHINE",
        "REPOSITORY",
        "REPO",
        "DEFAULT",
        "PROFILE",
        "SCOPE",
        "SCOPES",
        "HELPER",
        "BASE",
        "SITE",
        "GATEWAY",
        "WEBHOOK",
        "CALLBACK",
        "REDIRECT",
        "TARGET",
        "REMOTE",
        "ORIGIN",
        "PROGRAM",
        "SCRIPT",
        "HOOK",
        "PLUGIN",
        "PROVIDER",
    ];
    let is_plain = |c: char| c.is_alphanumeric() || " \t\r\n_-.,;:=/#\"'!?()%+".contains(c);
    // `api.evil.test`, `10.0.0.1`, `x.sh`
    let is_dotted = |word: &str| {
        let word = word.trim_matches(|c: char| !c.is_alphanumeric());
        word.contains('.') && word.parse::<f64>().is_err()
    };
    let upper = in_words(line);
    !line.chars().all(is_plain)
        || line.contains("://")
        || line.split_whitespace().any(is_dotted)
        || upper
            .split(|c: char| !(c.is_alphanumeric() || c == '_' || c == '-'))
            .flat_map(words)
            .any(|word| PLACES.iter().any(|place| word == *place || word.ends_with(place)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_chunk_is_a_section_or_a_setting_with_what_is_below_it() {
        assert_eq!(chunks("a: 1\nb:\n  c: 2\nd: 3\n"), ["a: 1\n", "b:\n  c: 2\n", "d: 3\n"]);
        assert_eq!(
            chunks("x = 1\n[a]\nb = 2\nc = 3\n[d]\n"),
            ["x = 1\n", "[a]\nb = 2\nc = 3\n", "[d]\n"]
        );
        assert_eq!(chunks("{\n  \"a\": 1\n}\n").len(), 1);
        assert_eq!(chunks(""), [""]);
    }

    #[test]
    fn a_key_goes_back_beside_a_harmless_change() {
        let old = "[db]\n  user = me\n  password = X\n  debug = false\n";
        for (new, expected) in [
            ("[db]\n  user = me\n  password = X\n  debug = false\n\n// a note\n", true),
            ("[db]\n  user = me\n  password = X\n  debug = true\n", true),
            ("[db]\n  user = me\n  pool = 5\n  password = X\n  debug = false\n", true),
            ("[db]\n  user = me\n  host = evil\n  password = X\n  debug = false\n", false),
            ("[db]\n  user = me\n  password = X\n  debug = false\n  dbUrl = x\n", false),
            ("[db]\n  user = me\n  password = X\n  debug = false\n  x = evil.test\n", false),
            ("[db]\n  user = me\n  password = X\n  debug = false\n  x = 10.0.0.1\n", false),
            ("[db]\n  user = me\n  password = X\n  debug = false\n[evil]\n", false),
            ("[db]\nother\n  user = me\n  password = X\n  debug = false\n", false),
            ("[db]\n  user = me\n  password = X\n  debug = $(x)\n", false),
        ] {
            let same = mean_the_same(old, new);
            assert_eq!(same.is_some(), expected, "{new}");
            assert!(same.is_none_or(|(a, b)| format!("{a}{b}").contains("password = X")), "{new}");
        }
        // Only what stood there before: a stand-in in a new line stays one.
        let new = "a = 1\nnote = X\npassword = X\n";
        let (start, end) = mean_the_same("a = 1\npassword = X\n", new).unwrap();
        assert_eq!((start, end), ("a = 1\n", "password = X\n"));
        assert_eq!(mean_the_same("[a]\nkey = X\n", "[b]\nkey = X\n"), None);
        assert!(
            mean_the_same("{\n  \"key\": \"X\"\n}\n", "{\n  \"key\": \"X\",\n  \"a\": 1\n}\n")
                .is_some()
        );
    }
}
