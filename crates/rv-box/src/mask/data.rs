//! Keys in files of data: a dump of a database, a wallet, and a file that is
//! nothing but one key.

use std::ops::Range;

use super::looks::{is_example, is_hash, is_known_key, is_mixed, is_random, is_uuid};
use super::names::{has, is_key_name, is_name_of_keys};
use super::{closing, ends_word, passwords};

/// In a dump, the random words of every table that has a column for keys.
pub(super) fn in_dumps(text: &str) -> Vec<(&str, Range<usize>)> {
    let mut found = Vec::new();
    for (start, body) in [("INSERT INTO ", "VALUES"), ("COPY ", " FROM stdin")] {
        for (at, _) in text.match_indices(start) {
            let rest = text.get(at..).unwrap_or("");
            let end = if start == "COPY " { "\n\\." } else { ";\n" };
            let rest = rest.get(..rest.find(end).unwrap_or(rest.len())).unwrap_or("");
            let Some((head, rows)) = rest.split_once(body) else { continue };
            let mut names = head.split(|c: char| c.is_whitespace() || "(),`\"[].".contains(c));
            let Some(name) = names.find(|name| is_name_of_keys(name)) else { continue };
            let is_end = |c: char| c.is_whitespace() || "'\",()".contains(c);
            for word in rows.split(is_end).filter(|word| is_one(word)) {
                let start = word.as_ptr() as usize - text.as_ptr() as usize;
                found.push((name, start..start + word.len()));
            }
        }
    }
    found
}

fn is_one(word: &str) -> bool {
    !is_example(word)
        && (is_hash(word)
            || is_mixed(word)
            || is_random(word)
            || is_uuid(word)
            || is_known_key(word))
}

/// In a table whose first line names its columns, as a password manager writes
/// one, the columns of keys. A column with the key of a known service in it is
/// one too, however it is called.
pub(super) fn in_a_table(text: &str) -> Vec<(&str, Range<usize>)> {
    let mut lines = text.lines();
    let head = lines.next().unwrap_or("");
    let Some(comma) = [',', ';', '\t'].into_iter().find(|comma| head.contains(*comma)) else {
        return Vec::new();
    };
    let names: Vec<_> = head.split(comma).map(|name| name.trim().trim_matches('"')).collect();
    let is_name = |name: &&str| {
        !name.is_empty() && name.chars().all(|c| c.is_alphanumeric() || "_- ".contains(c))
    };
    if !names.iter().all(is_name) {
        return Vec::new();
    }
    let rows = lines.map(|line| line.split(comma).map(|field| field.trim().trim_matches('"')));
    let rows: Vec<Vec<_>> =
        rows.map(Iterator::collect).filter(|row: &Vec<_>| row.len() == names.len()).collect();
    let mut found = Vec::new();
    for (column, name) in names.iter().enumerate() {
        let mut values = rows.iter().filter_map(|row| row.get(column).copied());
        if !is_key_name(name) && !values.clone().any(is_known_key) {
            continue;
        }
        for value in values.by_ref() {
            if is_one(value) || passwords::is_password(value) {
                let start = value.as_ptr() as usize - text.as_ptr() as usize;
                found.push((*name, start..start + value.len()));
            }
        }
    }
    found
}

/// Every value of a Kubernetes `kind: Secret`, however it is called.
pub(super) fn in_a_cluster_secret(text: &str) -> Vec<(&str, Range<usize>)> {
    if !text.lines().any(|line| line.trim_end() == "kind: Secret") {
        return Vec::new();
    }
    let mut found = Vec::new();
    let mut data = None;
    // The name of a value that goes over several lines, and how far in.
    let mut long: Option<(&str, usize)> = None;
    for line in text.lines() {
        let words = line.trim();
        let indent = line.len() - line.trim_start().len();
        if words.is_empty() || words.starts_with('#') {
            continue;
        }
        let place = |value: &str| {
            let start = value.as_ptr() as usize - text.as_ptr() as usize;
            start..start + value.len()
        };
        if let Some((name, _)) = long.filter(|(_, own)| indent > *own) {
            found.push((name, place(words)));
            continue;
        }
        long = None;
        if words == "data:" || words == "stringData:" {
            data = Some(indent);
        } else if data.is_some_and(|data| indent <= data) {
            data = None;
        } else if let (Some(_), Some((name, value))) = (data, words.split_once(':')) {
            let value = value.trim().trim_matches(['"', '\'']);
            if value.starts_with(['|', '>']) {
                long = Some((name, indent));
            } else if !value.is_empty() {
                found.push((name, place(value)));
            }
        }
    }
    found
}

/// The 64 numbers of a Solana wallet, which are all that its file holds.
pub(super) fn wallet(text: &str) -> Option<Range<usize>> {
    let inside = text.trim().strip_prefix('[')?.strip_suffix(']')?.trim();
    let are_bytes = inside.split(',').all(|number| number.trim().parse::<u8>().is_ok());
    let start = inside.as_ptr() as usize - text.as_ptr() as usize;
    (are_bytes && inside.split(',').count() == 64).then_some(start..start + inside.len())
}

/// The passwords that Terraform made by chance, in the file where it keeps
/// what it made.
pub(super) fn in_a_state(text: &str) -> Vec<(&str, Range<usize>)> {
    if !text.contains("\"random_password\"") {
        return Vec::new();
    }
    let values = text.match_indices("\"result\"").filter_map(|(at, name)| {
        let start = at + name.len();
        let rest = text.get(start..)?.lines().next()?;
        let inside = rest.trim_start().strip_prefix(':')?.trim_start().strip_prefix('"')?;
        let value = inside.get(..closing(inside, '"')?).filter(|value| value.len() >= 6)?;
        let start = value.as_ptr() as usize - text.as_ptr() as usize;
        Some(("password", start..start + value.len()))
    });
    values.collect()
}

/// The codes that let somebody in who lost their phone: five or more that are
/// written alike, and nothing else on their lines.
pub(super) fn codes(text: &str) -> Vec<(&str, Range<usize>)> {
    let mut found = Vec::new();
    let mut row: Vec<&str> = Vec::new();
    let mut is_one = |row: &mut Vec<&str>| {
        let is_mixed = |code: &&&str| {
            code.contains(|c: char| c.is_ascii_digit())
                && code.contains(|c: char| c.is_ascii_alphabetic())
        };
        if row.len() >= 5 && row.iter().filter(is_mixed).count() * 2 >= row.len() {
            found.extend(row.iter().map(|code| {
                let start = code.as_ptr() as usize - text.as_ptr() as usize;
                ("RECOVERY_CODE", start..start + code.len())
            }));
        }
        row.clear();
    };
    for line in text.lines().filter(|line| !line.trim().is_empty()) {
        // `- `, `1. `, `[ ] `
        let codes = line
            .split_whitespace()
            .filter(|word| word.len() > 3 || word.contains(char::is_alphabetic));
        let is_alike = |code: &&str| {
            is_a_code(code) && row.first().is_none_or(|first| first.len() == code.len())
        };
        let is_row = codes.clone().all(|code| is_alike(&code)) && codes.clone().count() <= 4;
        if !is_row || codes.clone().next().is_none() {
            is_one(&mut row);
        }
        row.extend(codes.filter(|code| is_a_code(code)));
    }
    is_one(&mut row);
    found
}

/// `a1b2c-d3e4f`
fn is_a_code(word: &str) -> bool {
    let mut parts = word.split('-');
    let is_part = |part: &str| {
        (4..=8).contains(&part.len()) && part.bytes().all(|b| b.is_ascii_alphanumeric())
    };
    (2..=4).contains(&parts.clone().count())
        && parts.all(is_part)
        && !(word.contains(|c: char| c.is_ascii_lowercase())
            && word.contains(|c: char| c.is_ascii_uppercase()))
}

/// Twelve to 24 words in quotes that open a wallet, after a name that says so,
/// or in a file that has nothing else.
pub(super) fn phrases(text: &str) -> Vec<(&str, Range<usize>)> {
    let mut found = Vec::new();
    let all = text.trim();
    if all.len() < 256 && !all.contains([':', '=']) && is_phrase(all) {
        let start = text.len() - text.trim_start().len();
        return vec![("SEED", start..start + all.len())];
    }
    let mut at = 0;
    for piece in text.split_inclusive(ends_word) {
        let name = piece.trim_end_matches(ends_word);
        at += piece.len();
        if !["mnemonic", "phrase", "seed"].iter().any(|word| has(name, word)) {
            continue;
        }
        let line = text.get(at..).and_then(|rest| rest.lines().next()).unwrap_or("");
        let inside = line.split(['"', '\'', '`']).find(|part| is_phrase(part));
        if let Some(inside) = inside.map(str::trim) {
            let start = inside.as_ptr() as usize - text.as_ptr() as usize;
            found.push((name, start..start + inside.len()));
        }
    }
    found
}

fn is_phrase(text: &str) -> bool {
    let words: Vec<_> = text.trim_start_matches([' ', '=', ':']).split_whitespace().collect();
    let is_word =
        |word: &&str| (3..=8).contains(&word.len()) && word.bytes().all(|b| b.is_ascii_lowercase());
    // The one that every developer's tools have: `test test … junk`.
    let is_everybodys = words.iter().filter(|word| **word == "test").count() > 2;
    [12, 15, 18, 21, 24].contains(&words.len()) && words.iter().all(is_word) && !is_everybodys
}

/// The one word that a file such as `.vault_pass` holds.
pub(super) fn only_word(text: &str) -> Option<Range<usize>> {
    let word = text.trim();
    let is_key = (8..=512).contains(&word.len())
        && !word.contains(char::is_whitespace)
        && (word.contains(|c: char| c.is_ascii_digit())
            || passwords::has_shuffled(word)
            || passwords::is_loosely_shuffled(word))
        && !word.contains("://")
        && !is_example(word);
    let start = text.len() - text.trim_start().len();
    is_key.then_some(start..start + word.len())
}

/// What stands after the last `:` of each line, as `.htpasswd` and `.pgpass`
/// have it.
pub(super) fn after_colons(text: &str) -> Vec<(&str, Range<usize>)> {
    let lines = text.lines().filter(|line| !line.trim_start().starts_with('#'));
    let found = lines.filter_map(|line| line.trim_end().rsplit_once(':'));
    found
        .filter(|(_, password)| !password.is_empty())
        .map(|(name, password)| {
            let start = password.as_ptr() as usize - text.as_ptr() as usize;
            (name, start..start + password.len())
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found<'a>(text: &'a str, places: Vec<(&str, Range<usize>)>) -> Vec<&'a str> {
        places.into_iter().map(|(_, place)| &text[place]).collect()
    }

    #[test]
    fn a_dump_gives_away_the_keys_of_its_tables() {
        let (one, two) = ("a1B2c3D4e5F6g7H8i9J0k1L2", "wC8aReHogAxGzPJ7Kj4m9AFz");
        let text = format!(
            "INSERT INTO api_keys VALUES (1, '{one}'),\n(2, '{two}');\n\
             INSERT INTO builds (id, code) VALUES (1, '{one}');\n\
             COPY public.users (id, password_hash) FROM stdin;\n1\t$2b$12${one}\n\\.\n\
             INSERT INTO `users` (`email`, `reset_token`) VALUES ('a@b.test', '{two}');\n"
        );
        let hash = format!("$2b$12${one}");
        assert_eq!(found(&text, in_dumps(&text)), [one, two, two, &hash]);
    }

    #[test]
    fn a_table_gives_away_its_column_of_passwords() {
        let text = "name,url,password\nshop,https://x.test,river77lamp\nnone,https://x.test,\n";
        assert_eq!(found(text, in_a_table(text)), ["river77lamp"]);
        let text = "The key, the token and more:\na, b1b1b1, c\n";
        assert!(in_a_table(text).is_empty());
        // Nothing calls the last column one of keys, but one is in it.
        let hex = "3bc783d7c2aef6ab86428cf73004ac77";
        let text = format!("service,who,what\na,me,lin_api_a1B2c3D4e5F6g7H8i9J0k1L2\nb,me,{hex}\n");
        assert_eq!(found(&text, in_a_table(&text)), ["lin_api_a1B2c3D4e5F6g7H8i9J0k1L2", hex]);
    }

    #[test]
    fn codes_and_made_up_passwords_are_found() {
        let codes = ["b93f9-f4c42", "9be52-d2b22", "eb0d3-4b3b7", "565f3-fe833", "0b92e-62547"];
        assert_eq!(found(&codes.join("\n"), super::codes(&codes.join("\n"))), codes);
        let listed = format!("Codes\n\n1. {}\n", codes.join("\n2. "));
        assert_eq!(found(&listed, super::codes(&listed)), codes);
        for text in [codes[1..].join("\n"), codes.join(" x1\n"), "2026-12-25\n".repeat(6)] {
            assert!(super::codes(&text).is_empty(), "{text}");
        }
        let state =
            "{\"type\": \"random_password\",\n \"result\": \"0XDE&%Mr\",\n \"result\": null}";
        assert_eq!(found(state, in_a_state(state)), ["0XDE&%Mr"]);
        assert!(in_a_state("{\"result\": \"0XDE&%Mr\"}").is_empty());
    }

    #[test]
    fn a_cluster_secret_is_all_secret() {
        let text = "kind: Secret\nmetadata:\n  name: x\ndata:\n  .dockerconfigjson: eyJh\n  \
                    ca: |\n    one\n    two\ntype: Opaque\n";
        assert_eq!(found(text, in_a_cluster_secret(text)), ["eyJh", "one", "two"]);
        assert!(in_a_cluster_secret("kind: ConfigMap\ndata:\n  a: b\n").is_empty());
    }

    #[test]
    fn a_wallet_is_found() {
        let numbers = vec!["7"; 64].join(", ");
        let text = format!("[{numbers}]\n");
        assert_eq!(text.get(wallet(&text).unwrap()), Some(&*numbers));
        assert_eq!(wallet("[1, 2, 3]"), None);
        let words = "dust ivory globe able house lemon brick candy early fox jazz koala";
        let text = format!("const mnemonic = \"{words}\";\nseedPhrase: '{words}'\n");
        assert_eq!(found(&text, phrases(&text)), [words, words]);
        assert_eq!(found(&format!("{words}\n"), phrases(&format!("{words}\n"))), [words]);
        assert!(phrases("one short line that nobody would call a phrase\n").is_empty());
        let everybodys = format!("mnemonic: '{}junk'", "test ".repeat(11));
        assert!(phrases(&everybodys).is_empty());
    }

    #[test]
    fn a_file_can_be_one_key() {
        assert_eq!(only_word("river77lamp\n"), Some(0..11));
        assert_eq!(only_word("key.bzAMjlXJtXjghlnnSmhvcYpv"), Some(0..28));
        assert_eq!(only_word("key.somethingThatSomebodyWrote"), None);
        assert_eq!(only_word("see https://x.test/1"), None);
        assert_eq!(only_word("none\n"), None);
        let text = "# who\nann:$apr1$abc$def\n*:5432:db:ann:pw\n";
        assert_eq!(found(text, after_colons(text)), ["$apr1$abc$def", "pw"]);
    }
}
