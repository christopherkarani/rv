//! Passwords in code, notes and settings of any syntax.
//!
//! A person made them up, so they do not look like keys. What counts is the
//! name before them, or that they follow the rules of a sign-up form, as
//! `MapleStone59#` does.

use std::ops::Range;

use super::looks::{is_example, is_hash};
use super::names::{has, in_words, is_key_name, is_password_name, words};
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
            } else if takes_a_sign_in(word)
                && let Some(value) = last_in_a_call(text, &place)
                && text.get(value.clone()).is_some_and(|value| is_one_in_a_call(value, for_show))
            {
                found.push(("password", value));
            } else if !for_show
                && has(word, "pin")
                && let Some(value) = after_a_name(text, &place)
                && text.get(value.clone()).is_some_and(|value| is_a_pin(word, value))
            {
                found.push((word, value));
            } else if is_name_of_a_salt(word)
                && let Some(value) = after_a_name(text, &place)
                && text.get(value.clone()).is_some_and(is_a_salt)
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
    // `helm … --set auth.password=…,auth.user=app`
    let is_set = is_close && mark == "=" && {
        let before = text.get(..name.start).unwrap_or("");
        before.rsplit('\n').next().is_some_and(|line| line.contains("--set"))
    };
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
    // `spring.mail.password=abcd efgh ijkl mnop`
    let app = value.get(..APP_PASSWORD).filter(|value| is_an_app_password(value));
    if let Some(app) =
        app.filter(|app| value.get(app.len()..).is_none_or(|rest| rest.trim().is_empty()))
    {
        return place(app);
    }
    let ends = |c: char| c.is_whitespace() || ";,\"'&<".contains(c);
    let (value, after) = value.split_at(value.find(ends).unwrap_or(value.len()));
    let is_close = is_close && mark == "=";
    let after = if is_set { "" } else { after };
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

/// `c.SetBasicAuth("app", "…")`, `DriverManager.getConnection(…)`
fn takes_a_sign_in(word: &str) -> bool {
    const ENDS: [&str; 8] = [
        "basicauth",
        "basic_auth",
        "getconnection",
        "login",
        "signin",
        "sign_in",
        "authenticate",
        "mysqli_connect",
    ];
    let ends = |end: &&str| {
        let at = word.len().checked_sub(end.len());
        at.and_then(|at| word.get(at..)).is_some_and(|last| last.eq_ignore_ascii_case(end))
    };
    // Every word of a text is asked about.
    matches!(word.as_bytes().last(), Some(b'h' | b'n' | b'e' | b't' | b'H' | b'N' | b'E' | b'T'))
        && ENDS.iter().any(ends)
}

/// The last text in quotes that a call gets, after another one.
fn last_in_a_call(text: &str, name: &Range<usize>) -> Option<Range<usize>> {
    let inside = on_line(text.get(name.end..)?).strip_prefix('(')?;
    let inside = inside.get(..closing(inside, ')')?)?;
    let value = inside.rsplit_once(',')?.1.trim();
    let quote = value.chars().next().filter(|c| "\"'".contains(*c))?;
    let value = value.strip_prefix(quote)?.strip_suffix(quote)?;
    let start = value.as_ptr() as usize - text.as_ptr() as usize;
    Some(start..start + value.len())
}

/// No name says that this is one, so it has large and small letters and digits.
fn is_one_in_a_call(value: &str, for_show: bool) -> bool {
    let has = |is: fn(&u8) -> bool| value.bytes().any(|b| is(&b));
    let is_mixed =
        has(u8::is_ascii_digit) && has(u8::is_ascii_uppercase) && has(u8::is_ascii_lowercase);
    if for_show {
        return is_by_the_rules(value);
    }
    value.len() >= 8 && ((is_password(value) && is_mixed) || is_loosely_shuffled(value))
}

/// `ADMIN_PIN=…`: digits, and more of them than a chip has pins.
pub(super) fn is_a_pin(name: &str, value: &str) -> bool {
    let is_one = words(&in_words(name))
        .last()
        .is_some_and(|word| ["PIN", "PINCODE", "PASSCODE"].contains(word));
    is_one
        && (6..=12).contains(&value.len())
        && value.bytes().all(|b| b.is_ascii_digit())
        && !["123456", "654321", "000000", "111111"].iter().any(|part| value.contains(part))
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
        is_last || goes_on || after.starts_with([' ', '\t', '"', '\'']) || after.starts_with("</")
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
    let ends = |c: char| matches!(c, '"' | '\'' | '`') || c.is_whitespace();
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
            "-P" if line.contains("zip ") => Some(word),
            "-k" | "-pass" if line.contains("openssl ") => Some(word.trim_start_matches("pass:")),
            "by" | "BY" if before_that.eq_ignore_ascii_case("identified") => Some(word),
            _ => word.strip_prefix("-p").filter(|_| is_sql),
        };
        (before_that, before) = (before, word);
        let value =
            value.map(|value| value.trim_end_matches(';')).filter(|value| is_given(value))?;
        let at = start + (value.as_ptr() as usize - line.as_ptr() as usize);
        Some(("password", at..at + value.len()))
    })
}

/// A password that a command gets. Nothing else stands there, so large and small
/// letters are enough, and so is any mix with signs.
fn is_given(value: &str) -> bool {
    let has = |is: fn(&u8) -> bool| usize::from(value.bytes().any(|b| is(&b)));
    let letters = has(u8::is_ascii_lowercase) + has(u8::is_ascii_uppercase);
    let kinds = letters + has(u8::is_ascii_digit) + has(u8::is_ascii_punctuation);
    let is_filled =
        value.starts_with(['$', '%', '<']) || value.contains("${") || value.contains("$(");
    is_password(value)
        || (value.len() >= 8
            && (kinds >= 3 || (letters == 2 && kinds == 2))
            && !is_filled
            && !has_a_slot(value)
            && !is_example(value)
            && !is_made_of_examples(value))
}

/// How long an app password is.
const APP_PASSWORD: usize = 19;

/// `abcd-efgh-ijkl-mnop` from Apple and `abcd efgh ijkl mnop` from Google, for
/// programs that cannot sign in as a person does.
fn is_an_app_password(value: &str) -> bool {
    let between = value.as_bytes().get(4).copied().filter(|b| b"- ".contains(b));
    value.len() == APP_PASSWORD
        && value.bytes().enumerate().all(|(at, byte)| match at % 5 {
            4 => Some(byte) == between,
            _ => byte.is_ascii_lowercase(),
        })
}

/// The same in a sentence, where four words of four letters are nothing much.
fn app_password_in(line: &str) -> Option<&str> {
    let ends = |c: Option<char>| c.is_none_or(|c| !c.is_alphanumeric());
    let ends_a_part = |(at, byte): (usize, u8)| b"- ".contains(&byte).then_some(at);
    line.bytes().enumerate().filter_map(ends_a_part).find_map(|end| {
        let at = end.checked_sub(4)?;
        let word = line.get(at..at + APP_PASSWORD).filter(|word| is_an_app_password(word))?;
        let is_whole = ends(line.get(..at)?.chars().next_back())
            && ends(line.get(at + APP_PASSWORD..)?.chars().next());
        let is_a_word = |part: &str| part.contains(['a', 'e', 'i', 'o', 'u', 'y']);
        (is_whole && !word.split(['-', ' ']).all(is_a_word)).then_some(word)
    })
}

/// `the login for staging: admin / …`
fn in_a_note(line: &str, start: usize) -> Option<(&str, Range<usize>)> {
    const SIGNS: [&str; 8] =
        ["login", "log in", "sign in", "sign-in", "password", "user", "admin", "credential"];
    let ends = |c: char| matches!(c, '"' | '\'' | '`' | '(' | ')' | '|' | '/') || c.is_whitespace();
    let words = line.split(ends);
    let word = words
        .map(|word| word.trim_end_matches(['.', ',']))
        .find(|word| is_by_the_rules(word))
        .or_else(|| app_password_in(line))?;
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
    let is_pattern =
        ["\\", "[^", ".*", "[0-9", "[a-z", "[A-Z", "(?", "%s", "%d", "://", "::", "->"]
            .iter()
            .any(|part| value.contains(part));
    let is_pattern = is_pattern || value.starts_with('^');
    if is_an_app_password(value) {
        return true;
    }
    (6..=128).contains(&value.len())
        && (value.contains(|c: char| c.is_ascii_digit()) || is_shuffled(value) || is_no_word(value))
        && value.contains(char::is_alphabetic)
        && !value.contains(|c: char| c.is_whitespace() || c.is_control())
        && !(is_variable || is_constant || is_place || is_pattern || is_a_number(value))
        && !has_a_slot(value)
        && !is_example(value)
        && !is_made_of_examples(value)
}

/// `-2147212282i32`
fn is_a_number(value: &str) -> bool {
    let end = value.trim_start_matches('-').trim_start_matches(|c: char| c.is_ascii_digit());
    end.len() + 1 < value.len()
        && ["i32", "u32", "i64", "u64", "L", "UL", "ULL", "ms", "px"].contains(&end)
}

/// Large and small letters as chance puts them, for a password that has no digit.
pub(super) fn is_shuffled(value: &str) -> bool {
    value.len() >= 10 && changes(value) * 100 / value.len() >= 38 && has_no_word(value, 5)
}

/// Small letters by chance, as in an app password that Google shows without
/// its spaces. In a word of most languages, every second pair of letters is one
/// of the usual pairs.
fn is_no_word(value: &str) -> bool {
    const USUAL: &str = " th he in er an re nd at on nt ha es st en ed to it ou ea hi is or ti as \
        te et ng of al de se le sa si ar ve ra ld ur ro ri io li la el me ne ta co di ic ma om \
        us na ch ll be ce ec ca lo il ho ns pe tr em ni ac no ot ss rs ct ge un wa ck ey ";
    let is_usual = |pair: &[u8]| {
        USUAL.as_bytes().windows(4).any(|it| it.starts_with(b" ") && it.get(1..3) == Some(pair))
    };
    value.len() >= 14
        && value.bytes().all(|b| b.is_ascii_lowercase())
        && value.as_bytes().windows(2).filter(|pair| is_usual(pair)).count() * 3 < value.len()
}

/// The same in a line about a sign-in, where chance may have changed less.
pub(super) fn is_loosely_shuffled(value: &str) -> bool {
    value.len() >= 10 && changes(value) >= 4 && large_pairs(value) >= 1 && has_no_word(value, 8)
}

/// How often a large letter follows another. In a name such as
/// `getUserByIdAndName` none does.
fn large_pairs(value: &str) -> usize {
    let next = value.bytes().skip(1);
    let both = value.bytes().zip(next);
    both.filter(|(one, next)| one.is_ascii_uppercase() && next.is_ascii_uppercase()).count()
}

/// How often large letters follow small ones, and small ones large ones.
fn changes(value: &str) -> usize {
    let next = value.bytes().skip(1);
    let both = value.bytes().zip(next);
    both.filter(|(one, next)| one.is_ascii_uppercase() != next.is_ascii_uppercase()).count()
}

/// Whether a value is all letters, with no more than so many small ones in a row.
fn has_no_word(value: &str, most: usize) -> bool {
    let longest = value.split(|c: char| !c.is_ascii_lowercase()).map(str::len).max();
    value.bytes().all(|b| b.is_ascii_alphabetic()) && longest.is_some_and(|longest| longest <= most)
}

/// The same in a key, where it is longer: `hvs.` and 24 such letters.
pub(super) fn has_shuffled(key: &str) -> bool {
    key.split(['.', '-', '_']).any(|part| {
        part.len() >= 20
            && large_pairs(part) >= 2
            && changes(part) * 100 / part.len() >= 33
            && has_no_word(part, 8)
    })
}

/// `AUTH_KEY`, `NONCE_SALT`
fn is_name_of_a_salt(name: &str) -> bool {
    if !has(name, "salt") && !has(name, "key") {
        return false;
    }
    let upper = in_words(name);
    let is_one = words(&upper).last().is_some_and(|word| ["KEY", "SALT"].contains(word));
    is_one && is_key_name(name)
}

/// What a site mixes into its passwords and cookies: `X}4;%dQ|…`. Long, with
/// digits and signs all through it.
fn is_a_salt(value: &str) -> bool {
    let kind = |b: u8| match b {
        b'0'..=b'9' => 0,
        b'A'..=b'Z' => 1,
        b'a'..=b'z' => 2,
        _ => 3,
    };
    let count = |wanted: u8| value.bytes().filter(|b| kind(*b) == wanted).count();
    let changes =
        value.bytes().zip(value.bytes().skip(1)).filter(|(one, next)| kind(*one) != kind(*next));
    (32..=128).contains(&value.len())
        && value.bytes().all(|b| b.is_ascii_graphic() || b == b' ')
        && count(0) >= 3
        && count(2) >= 3
        && count(3) >= 3
        && value.matches(' ').count() * 8 <= value.len()
        && changes.count() * 100 / value.len() >= 50
        && !is_example(value)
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
            "zip -P % x.zip d.sql",
            "openssl enc -aes-256-cbc -k % -in d.sql",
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
    fn a_password_without_a_digit_is_found() {
        for (line, value) in [
            ("APPLE_APP_SPECIFIC_PASSWORD = \"%\"", "wjtk-vqrk-wvlj-dxle"),
            ("spring.mail.password=%\nx=1", "wjtk vqrk wvlj dxle"),
            ("the app password for mail is %, for now", "wjtk vqrk wvlj dxle"),
            ("db_password: '%'", "KtZwRqoPmXbVLs"),
            ("EMAIL_HOST_PASSWORD = '%'", "wjtkvqrkwvljdxle"),
            ("c.SetBasicAuth(\"app\", \"%\")", "River77Lamp"),
            ("c.SetBasicAuth(\"app\", \"%\")", "mzLcPiObVqSUEI"),
            ("SMTP_PASSWORD = \"%\"", "a+aZ0zD^bTCNczB"),
            ("c = DriverManager.getConnection(\"jdbc:x\", \"root\", \"%\");", "River77Lamp"),
            ("helm upgrade x . --set auth.password=%,auth.user=app", "river77lamp"),
            ("<jdbc-url>jdbc:x://db/shop?user=a&amp;password=%</jdbc-url>", "river77lamp"),
            ("#define ADMIN_PIN \"1\"\nADMIN_PIN=%", "57489068"),
            ("mysqldump -uroot -p% shop", "ifNvyauDrwetvvbg"),
            ("sshpass -p '%' ssh ann@host", "hwS2^*hT?0-z-2"),
            ("sshpass -p '%' ssh ann@host", "PB=_LtadLnZ&BA"),
            ("define('NONCE_SALT', '%');", "Bx+yx&VS36EB0v y9Ku*ypkP=Ve-6aJ#G_HP0Hs?k%I&q@YV"),
            ("SECRET_KEY = \"%\"", "django-k3$w&9x@q!7m^z2=p#5v+u8*t(r4)e6-j1_y0hbn"),
        ] {
            assert_eq!(hidden(&line.replace('%', value), false), line.replace('%', "X"));
        }
        for line in [
            "password: 'this-word is not one'",
            "the password must have four more letters than that",
            "password: 'DisplayString'",
            "password: 'regenbogenfarben'",
            "password: 'correcthorsebattery'",
            "password: 'contrasenasegura'",
            "login(\"Ann\", \"start-page-2\")",
            "f(password=pw1,user=ann)",
            "LED_PIN = 13",
            "pub const E_NO_PASSWORD: i32 = -2147212282i32;",
            "pin: 123456",
            "opening = 57489068",
            "sshpass -p \"${PW_One-x}\" ssh ann@host",
            "mysql -uroot -p\"$(cat ~/.Pw-1)\" shop",
            "curl -u ann:$Api_Key1 https://a.test",
            "ROUTE_KEY = '/api/v1/orders/{id}/items/{item}?expand=1&page=2'",
        ] {
            assert_eq!(hidden(line, false), line);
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
