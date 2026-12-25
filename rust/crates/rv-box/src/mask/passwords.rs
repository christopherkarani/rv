//! Passwords in code, notes and settings of any syntax.
//!
//! A person made them up, so they do not look like keys. What counts is the
//! name before them, or that they follow the rules of a sign-up form, as
//! `MapleStone59#` does.

use std::ops::Range;

use super::looks::{is_example, is_hash};
use super::names::{in_words, is_password_name, words};
use super::{closing, ends_word};

/// The passwords in a text, each with its name. Where a text is `for_show`, as
/// a test is, only those count that follow the rules.
pub(super) fn passwords(text: &str, for_show: bool) -> Vec<(&str, Range<usize>)> {
    let is_one = |value: &Range<usize>| {
        let value = text.get(value.clone()).unwrap_or("");
        is_hash(value) || (is_password(value) && (!for_show || is_by_the_rules(value)))
    };
    let mut found = Vec::new();
    let (mut start, mut last) = (0, "");
    // `- name: DB_PASSWORD`, with `value: …` below it, and Terraform's
    // `variable "db_password"` with its `default`.
    let mut label = ("", 0);
    for line in text.split_inclusive('\n') {
        let mut at = start;
        for piece in line.split_inclusive(ends_word) {
            let word = piece.trim_end_matches(ends_word);
            let place = at..at + word.len();
            at += piece.len();
            if word.is_empty() {
                continue;
            }
            if is_password_name(word) {
                if ["name", "key", "Name", "Key", "variable"].contains(&last) {
                    label = (word, place.end);
                }
                let value = after_a_name(text, &place).filter(is_one);
                found.extend(value.map(|value| (word, value)));
            } else if ["value", "default"].contains(&word)
                && !label.0.is_empty()
                && place.start - label.1 <= NEAR
            {
                let value = after_a_name(text, &place).filter(is_one);
                found.extend(value.map(|value| (label.0, value)));
                label = ("", 0);
            } else if word == "auth"
                && let Some(value) = after_a_user(text, &place).filter(is_one)
            {
                found.push((word, value));
            } else if let Some(value) = in_quotes(text, place.start)
                && text.get(value.clone()).is_some_and(is_by_the_rules)
            {
                found.push((word, value));
            }
            last = word;
        }
        found.extend(in_a_command(line, start));
        found.extend(in_a_note(line, start));
        start += line.len();
    }
    found
}

/// How far a name may be from its value.
const NEAR: usize = 200;

/// What follows on the same line, as far as it can matter. A line can hold a
/// whole program.
fn on_line(text: &str) -> &str {
    let near = text.get(..text.floor_char_boundary(2 * NEAR)).unwrap_or("");
    near.split('\n').next().unwrap_or("")
}

/// The value that a name gets, in whatever syntax.
fn after_a_name(text: &str, name: &Range<usize>) -> Option<Range<usize>> {
    let rest = text.get(name.end..)?;
    let place = |value: &str| {
        let start = value.as_ptr() as usize - text.as_ptr() as usize;
        (!value.is_empty()).then_some(start..start + value.len())
    };
    // `<password>…</password>` and `<key>Password</key> <string>…</string>`
    let tag = rest.strip_prefix('>').or_else(|| {
        rest.strip_prefix("</key>").and_then(|after| after.trim_start().strip_prefix("<string>"))
    });
    if let Some(inside) = tag {
        return place(inside.get(..on_line(inside).find('<')?)?);
    }
    let line = on_line(rest);
    let after = line.trim_start_matches(['"', '\'', '`', ']', ')']);
    let was_in_quotes = after.len() < line.len();
    let after = after.trim_start_matches([' ', '\t']);
    let is_flag = text.get(name.clone())?.starts_with('-');
    // `key="Password" value="…"`
    let after = after.strip_prefix("value").filter(|_| was_in_quotes).unwrap_or(after);
    if let Some(below) = in_a_block(text, name.end, after) {
        return Some(below);
    }
    if let Some(value) = after.strip_prefix('(').filter(|_| is_a_setter(text, name)) {
        let quote = value.chars().next().filter(|c| "\"'".contains(*c))?;
        let inside = value.get(1..)?;
        return place(inside.get(..closing(inside, quote)?)?);
    }
    let marks = [":=", "=>", "===", "==", "=", "<-", "::", ":", ","];
    let mark = marks.iter().find(|mark| after.starts_with(**mark)).copied().unwrap_or("");
    // A comparison, or `Password::new`.
    if ["===", "==", "::"].contains(&mark) {
        return None;
    }
    let value = after.get(mark.len()..)?;
    let is_close = !value.starts_with([' ', '\t']) && !line.starts_with([' ', '\t']);
    let value = value.trim_start_matches([' ', '\t']);
    // `password: String = "…"`
    let value = match value.split_once('=') {
        Some((kind, value)) if mark == ":" && is_a_type(kind) => value.trim_start(),
        _ => value,
    };
    // `b"…"`, `@"…"`, `\"…\"`
    let value = value
        .strip_prefix(['b', 'r', 'f', 'u', '@', 'L', '\\'])
        .filter(|value| value.starts_with(['"', '\'']))
        .unwrap_or(value);
    // `storePassword '…'` needs no mark.
    if let Some(quote) = value.chars().next().filter(|c| "\"'`".contains(*c)) {
        let inside = value.get(1..)?;
        return place(inside.get(..closing(inside, quote)?)?.trim_end_matches('\\'));
    }
    if mark == "," || (mark.is_empty() && !is_flag) {
        return None;
    }
    let ends = |c: char| c.is_whitespace() || ";,\"'&<".contains(c);
    let (value, after) = value.split_at(value.find(ends).unwrap_or(value.len()));
    let is_close = is_close && mark == "=";
    place(value).filter(|_| is_flag || is_a_plain_value(value, after, is_close, mark == ":"))
}

/// `setPassword("…")` and `.password("…")`, and not `findPassword("db-2")`.
fn is_a_setter(text: &str, name: &Range<usize>) -> bool {
    let name = in_words(text.get(name.clone()).unwrap_or("").rsplit('.').next().unwrap_or(""));
    let words = words(&name);
    words.len() == 1 || words.first().is_some_and(|word| ["SET", "WITH"].contains(word))
}

/// `password: >-` in YAML, with the value on the next line.
fn in_a_block(text: &str, from: usize, after: &str) -> Option<Range<usize>> {
    let mark = after.strip_prefix(':')?.trim();
    let is_one = [">", "|"]
        .iter()
        .any(|start| mark.strip_prefix(start).is_some_and(|rest| ["", "-", "+"].contains(&rest)));
    let start = from + text.get(from..)?.find('\n').filter(|_| is_one)? + 1;
    let line = on_line(text.get(start..)?);
    let value = line.trim();
    let start = start + (line.len() - line.trim_start().len());
    (!value.is_empty() && line.starts_with([' ', '\t'])).then_some(start..start + value.len())
}

/// `auth=("app", "…")`, as Python's libraries take a sign-in.
fn after_a_user(text: &str, name: &Range<usize>) -> Option<Range<usize>> {
    let line = on_line(text.get(name.end..)?);
    let pair = line.trim_start().strip_prefix('=')?.trim_start().strip_prefix('(')?;
    let (_, value) = pair.split_once(')')?.0.split_once(',')?;
    let value = value.trim();
    let quote = value.chars().next().filter(|c| "\"'".contains(*c))?;
    let value = value.strip_prefix(quote)?.strip_suffix(quote)?;
    let start = value.as_ptr() as usize - text.as_ptr() as usize;
    Some(start..start + value.len())
}

/// Whether what stands after a name without quotes is a value, as in a shell
/// or a list of settings, and not another name, as in code. `after` is the rest
/// of its line.
fn is_a_plain_value(value: &str, after: &str, is_close: bool, is_listed: bool) -> bool {
    let is_a_name = value.chars().all(|c| c.is_alphanumeric() || "_.".contains(c));
    // `keypair[:32]`, `hash2(x`, `vec![0`
    let is_a_call = value.trim_start_matches(|c: char| c.is_alphanumeric() || "_.".contains(c));
    let is_a_call = is_a_call.trim_start_matches('!').starts_with(['(', '[', '{'])
        || value.ends_with([')', ']']);
    let is_last = after.trim_start().is_empty() || after.trim_start().starts_with('#');
    // `Password=…;Timeout=30`
    let goes_on = after
        .strip_prefix(';')
        .is_some_and(|next| !next.trim_end().is_empty() && !next.starts_with(' '));
    let is_at_the_end = if is_close {
        is_last || goes_on || after.starts_with([' ', '\t', '"', '\''])
    } else {
        is_last && is_listed
    };
    !is_a_call && !after.starts_with(',') && (is_at_the_end || (!is_a_name && !value.contains(':')))
}

fn is_a_type(text: &str) -> bool {
    let is_part = |c: char| c.is_alphanumeric() || "&'<>?!. _".contains(c);
    text.len() <= 40 && text.ends_with(' ') && text.chars().all(is_part)
}

/// The whole text in quotes that starts here.
fn in_quotes(text: &str, start: usize) -> Option<Range<usize>> {
    let quote = text.get(..start)?.chars().next_back().filter(|c| "\"'`".contains(*c))?;
    let line = on_line(text.get(start..)?);
    Some(start..start + closing(line, quote)?)
}

/// `curl -u ann:…`, `sshpass -p …`, `mysql -p…`, `IDENTIFIED BY '…'`
fn in_a_command(line: &str, start: usize) -> Option<(&str, Range<usize>)> {
    let ends = |c: char| c.is_whitespace() || "\"'`".contains(c);
    let is_sign_in = line.contains("sshpass ") || line.contains(" login ");
    let is_sql = line.contains("mysql") || line.contains("mariadb");
    let (mut before, mut before_that) = ("", "");
    line.split(ends).filter(|word| !word.is_empty()).find_map(|word| {
        let value = match before {
            // And not `ncat -u ff02::12`.
            "-u" | "--user" => {
                word.split_once(':').map(|(_, password)| password).filter(|p| !p.starts_with(':'))
            }
            "-p" if is_sign_in => Some(word),
            "-a" if line.contains("redis-cli") => Some(word),
            "by" | "BY" if before_that.eq_ignore_ascii_case("identified") => Some(word),
            _ => word.strip_prefix("-p").filter(|_| is_sql),
        };
        (before_that, before) = (before, word);
        let value =
            value.map(|value| value.trim_end_matches(';')).filter(|value| is_password(value))?;
        let at = start + (value.as_ptr() as usize - line.as_ptr() as usize);
        Some(("password", at..at + value.len()))
    })
}

/// `the login for staging: admin / …`
fn in_a_note(line: &str, start: usize) -> Option<(&str, Range<usize>)> {
    const SIGNS: [&str; 8] =
        ["login", "log in", "sign in", "sign-in", "password", "user", "admin", "credential"];
    let words = line.split(|c: char| c.is_whitespace() || "\"'`()|/".contains(c));
    let word =
        words.map(|word| word.trim_end_matches(['.', ','])).find(|word| is_by_the_rules(word))?;
    let lower = line.to_lowercase();
    let at = start + (word.as_ptr() as usize - line.as_ptr() as usize);
    SIGNS.iter().any(|sign| lower.contains(sign)).then_some(("password", at..at + word.len()))
}

/// Whether what a password's name was given can be one. A word without a digit
/// is mostly a text for people, and what is made of words such as `test` and
/// `secret` is an example.
pub(super) fn is_password(value: &str) -> bool {
    let is_variable = value
        .strip_prefix('$')
        .is_some_and(|name| name.chars().all(|c| c.is_alphanumeric() || c == '_'))
        || (value.starts_with('%') && value.ends_with('%'));
    // `DB_PASSWORD_2`
    let is_constant = value.contains('_')
        && value.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_');
    let is_place = ["/", "./", "../", "~/"].iter().any(|start| value.starts_with(start));
    let is_pattern = ["\\", "^", ".*", "[0-9", "[a-z", "[A-Z", "(?", "%s", "%d", "://", "::", "->"]
        .iter()
        .any(|part| value.contains(part));
    (6..=128).contains(&value.len())
        && value.contains(|c: char| c.is_ascii_digit())
        && value.contains(char::is_alphabetic)
        && !value.contains(|c: char| c.is_whitespace() || c.is_control())
        && !(is_variable || is_constant || is_place || is_pattern)
        && !has_a_slot(value)
        && !is_example(value)
        && !is_made_of_examples(value)
}

/// `{password1}`, `<your-password-1>`, `hash2(x)`
fn has_a_slot(value: &str) -> bool {
    ["{}", "<>", "[]", "()"].iter().any(|pair| {
        let inside = value
            .split_once(pair.get(..1).unwrap_or(""))
            .and_then(|(_, rest)| Some(rest.split_once(pair.get(1..)?)?.0));
        inside
            .is_some_and(|inside| inside.chars().all(|c| c.is_alphanumeric() || "_-. ".contains(c)))
    })
}

/// `Capital2024!`: small and large letters and digits, and a sign at the end
/// or before the digits, as most people answer the rules of a form.
fn is_by_the_rules(value: &str) -> bool {
    const SIGNS: &[char] = &['!', '@', '#', '$', '%', '^', '&', '*', '+', '?', '~'];
    let word = value.trim_end_matches(SIGNS);
    let signs = value.len() - word.len();
    let plain = match word.split_once(['@', '#', '!', '$']) {
        Some((name, digits)) if digits.len() >= 3 && digits.bytes().all(|b| b.is_ascii_digit()) => {
            name
        }
        Some(_) => return false,
        None if signs == 0 => return false,
        None => word,
    };
    let has = |is: fn(&u8) -> bool| word.bytes().any(|b| is(&b));
    let digits = word.bytes().filter(u8::is_ascii_digit).count();
    (9..=40).contains(&value.len())
        && signs <= 2
        && digits >= 2
        && plain.bytes().all(|b| b.is_ascii_alphanumeric())
        && has(u8::is_ascii_lowercase)
        && has(u8::is_ascii_uppercase)
        && !is_example(value)
        && !is_made_of_examples(value)
}

/// Whether nothing is left without words that people put where a password will
/// be, or that name a way to keep one.
pub(super) fn is_made_of_examples(value: &str) -> bool {
    const WORDS: [&str; 91] = [
        "password",
        "passwort",
        "passwd",
        "passwrd",
        "pssword",
        "psswrd",
        "pssw",
        "pass",
        "pwd",
        "pw",
        "secret",
        "scret",
        "scrt",
        "token",
        "key",
        "api",
        "auth",
        "login",
        "username",
        "user",
        "name",
        "testing",
        "test",
        "example",
        "sample",
        "demo",
        "dummy",
        "fake",
        "mock",
        "foo",
        "bar",
        "baz",
        "qux",
        "my",
        "your",
        "the",
        "new",
        "old",
        "change",
        "me",
        "this",
        "here",
        "hunter",
        "qwertyuiop",
        "qwerty",
        "qwertz",
        "abcdefgh",
        "abcdef",
        "abcd",
        "abc",
        "xyz",
        "xxx",
        "string",
        "value",
        "hashed",
        "hash",
        "salted",
        "salt",
        "invalid",
        "valid",
        "wrong",
        "bad",
        "good",
        "some",
        "random",
        "super",
        "strong",
        "weak",
        "default",
        "encrypted",
        "plain",
        "text",
        "letmein",
        "sha",
        "md",
        "bcrypt",
        "scrypt",
        "argonid",
        "argoni",
        "argond",
        "argon",
        "pbkdf",
        "hmac",
        "aes",
        "gcm",
        "cbc",
        "rsa",
        "oauth",
        "oidc",
        "basic",
        "v",
    ];
    let mut rest: String = value.chars().filter(|c| c.is_alphabetic()).collect();
    rest.make_ascii_lowercase();
    let mut rest = &*rest;
    while let Some(after) = WORDS.iter().find_map(|word| rest.strip_prefix(word)) {
        rest = after;
    }
    rest.is_empty()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hidden(text: &str, for_show: bool) -> String {
        let found = passwords(text, for_show);
        super::super::loose::rewrite(text, found, &mut |_, _| Some("X".to_owned()))
    }

    #[test]
    fn a_password_is_found_in_every_way_to_write_it() {
        for line in [
            "EMAIL_HOST_PASSWORD = '%'",
            "DATABASES = {'default': {'PASSWORD': '%'}}",
            "\"password\": \"%\",",
            "$dbpass = \"%\";",
            "$config['db_password'] = '%';",
            "define('DB_PASSWORD', '%');",
            "val password: String = \"%\"",
            "let dbPwd: &str = \"%\";",
            "password := \"%\"",
            "static NSString *kPassword = @\"%\";",
            "signing.password=%",
            "password: %",
            "DB_PASSWORD=% npm start",
            "<password>%</password>",
            "<key>AdminPassword</key> <string>%</string>",
            "<add key=\"ClearTextPassword\" value=\"%\" />",
            "connectionString=\"Server=db;User Id=sa;Password=%;Timeout=30\"",
            "tool --password % --user ann",
            "storePassword '%'",
            "pwd <- \"%\"",
            "ALTER USER ann WITH PASSWORD '%';",
            "CREATE USER 'ann'@'%h' IDENTIFIED BY '%';",
            "docker login -u me -p % ghcr.io",
            "{\"name\": \"DB_PASS\", \"value\": \"%\"}",
            "- name: DB_PASSWORD\n  value: %",
            "curl -u ann:% https://api.test",
            "sshpass -p % ssh ann@host",
            "mysqldump -uroot -p% shop",
            "redis-cli -h db -a % ping",
            "ds.setPassword(\"%\");",
            "Db.builder().password('%').build()",
            "variable \"db_password\" {\n  type = string\n  default = \"%\"\n}",
            "get(url, auth=('app', '%'))",
            "db:\n  password: >-\n    %\n  user: ann",
        ] {
            let line = line.replace("%h", "h");
            assert_eq!(hidden(&line.replace('%', "river77lamp"), false), line.replace('%', "X"));
        }
        for line in
            ["connect('db', 'app', \"%\")", "- the login for staging: admin / %", "pass: '%'"]
        {
            let shown = line.replace('%', "MapleStone59#");
            assert_eq!(hidden(&shown, true), line.replace('%', "X"));
        }
    }

    #[test]
    fn what_is_no_password_stays() {
        for line in [
            "labels = { password: 'Password', confirm: 'Repeat it' }",
            "password: 'password123'",
            "password = 'hunter2'",
            "password = \"your-password-1\"",
            "password: \"{{ vault_password_2 }}\"",
            "password = os.environ['DB_PASSWORD_2']",
            "password = user2.password",
            "password = sha256(password1)",
            "connect(password=password2, user=user1)",
            "password: Base64String2,",
            "passwordHash: 'argon2id'",
            "password = \"$DB_PASSWORD_2\"",
            "const bypass = 'ipv6only1'",
            "if password == other2:",
            "pattern = \"SHA256RsaPss\"",
            "link = \"#FFaa00\", \"a=1&B=2\", \"%Y-%m-%dT%H:%M:%SZ\"",
            "docker run -p8080:80 image1",
            "MovedAttribute(\"HTTPPasswordMgr\", \"urllib2\")",
            "secret = keypair[:32]",
            "let mut shared_secret: Vec<u8> = vec![0u8; 32];",
            "## Fixup pass: T9cutover and more",
            "rv run --secret E2E_API_KEY -- python3 x.py",
            "let s = StaticSecret::from([7; 32]);",
        ] {
            assert_eq!(hidden(line, false), line);
        }
        // Made up for the test.
        let line = "login('ann', password='river77lamp')";
        assert_eq!(hidden(line, true), line);
    }
}
