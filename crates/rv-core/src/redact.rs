//! Hides credentials in text that rv logs or shows.
//!
//! The rules are those of the Swift rv's `CommandLineRedaction`: the forms in
//! which a credential travels on a command line, the shapes of known keys,
//! and long random strings. Spacing and quotes stay, so the shape of the
//! command is still readable. A missed credential is worse than a hidden
//! word, but ordinary words should still read.

mod keys;
mod names;
#[cfg(test)]
mod tests;

use names::{is_secret_flag, is_secret_name, mentions_secret};

/// What a hidden value reads as.
pub const PLACEHOLDER: &str = "[redacted]";

/// Whether the value of a variable, a header or a setting is a credential,
/// by its name or by its looks.
#[must_use]
pub fn is_secret(name: &str, value: &str) -> bool {
    mentions_secret(name, value) || command(value) != value
}

/// The command with every credential replaced by [`PLACEHOLDER`].
#[must_use]
pub fn command(text: &str) -> String {
    if text.contains("PRIVATE KEY") || text.contains("BEGIN OPENSSH") {
        return PLACEHOLDER.to_owned();
    }
    // Values that can span words go first, on the quotes as they are written.
    let text = json(&forms(&urls(text)));
    let mut scan = Scan::default();
    let text = each_word(&text, |word| scan.next(word));
    let text = each_word(&text, assignment);
    keys::random(&keys::known(&text))
}

/// Applies `change` to each word and keeps the space between them. `None`
/// keeps the word.
fn each_word(text: &str, mut change: impl FnMut(&str) -> Option<String>) -> String {
    let mut out = String::with_capacity(text.len());
    for piece in text.split_inclusive(char::is_whitespace) {
        let word = piece.trim_end_matches(char::is_whitespace);
        if !word.is_empty() {
            out.push_str(change(word).as_deref().unwrap_or(word));
        }
        out.push_str(piece.get(word.len()..).unwrap_or(""));
    }
    out
}

/// `KEY=value`, `--password=value`.
fn assignment(word: &str) -> Option<String> {
    let (name, value) = word.split_once('=')?;
    mentions_secret(name, value).then(|| format!("{name}={PLACEHOLDER}"))
}

/// `scheme://user:password@host`. The password ends at the last `@` before
/// the path, so it may hold one itself.
fn urls(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find("://") {
        let (scheme, after) = rest.split_at(at + 3);
        out.push_str(scheme);
        let ends = |c: char| c.is_whitespace() || matches!(c, '/' | '?' | '#' | '\'' | '"');
        let authority = after.split(ends).next().unwrap_or("");
        rest = after;
        if let Some((user, _)) = authority.rsplit_once('@')
            && let Some((name, _)) = user.split_once(':')
        {
            out.push_str(name);
            out.push(':');
            out.push_str(PLACEHOLDER);
            rest = after.get(user.len()..).unwrap_or("");
        }
    }
    out + rest
}

/// `?access_token=x`, `-d 'user=bob&password=x'`, `;AccountKey=x`.
fn forms(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find(['?', '&', ';']) {
        let (before, after) = rest.split_at(at + 1);
        out.push_str(before);
        rest = after;
        let is_name = |c: char| c.is_ascii_alphanumeric() || "_.-[]".contains(c);
        let name = after.split(|c| !is_name(c)).next().unwrap_or("");
        let Some(value) = after.get(name.len()..).and_then(|v| v.strip_prefix('=')) else {
            continue;
        };
        if !is_secret_name(name) {
            continue;
        }
        let ends = |c: char| c.is_whitespace() || "&;'\"#\\".contains(c);
        let length = value.find(ends).unwrap_or(value.len());
        out.push_str(name);
        out.push('=');
        if length > 0 {
            out.push_str(PLACEHOLDER);
        }
        rest = value.get(length..).unwrap_or("");
    }
    out + rest
}

/// `{"token":"x"}`, and `{\"token\":\"x\"}` inside a quoted script. A value
/// that never ends, because the text was cut, is hidden to the end.
fn json(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find('"') {
        // `\"` opens a name as `"` does, and then `\"` ends it.
        let quote = if rest.get(..at).is_some_and(|t| t.ends_with('\\')) { "\\\"" } else { "\"" };
        let (before, after) = rest.split_at(at + 1);
        out.push_str(before);
        rest = after;
        let Some((name, value)) = json_pair(after, quote) else { continue };
        if !is_secret_name(name) {
            continue;
        }
        out.push_str(after.get(..after.len() - value.len()).unwrap_or(""));
        out.push_str(PLACEHOLDER);
        rest = value.get(json_end(value, quote)..).unwrap_or("");
    }
    out + rest
}

/// The name that starts here, and the text after the quote that opens its
/// value.
fn json_pair<'a>(text: &'a str, quote: &str) -> Option<(&'a str, &'a str)> {
    let is_name = |c: char| c.is_ascii_alphanumeric() || "_.-".contains(c);
    let name = text.split(|c| !is_name(c)).next().filter(|name| !name.is_empty())?;
    let after = text.get(name.len()..)?.strip_prefix(quote)?;
    let value = after.trim_start_matches(' ').strip_prefix(':')?.trim_start_matches(' ');
    Some((name, value.strip_prefix(quote)?))
}

fn json_end(value: &str, quote: &str) -> usize {
    let mut at = 0;
    while let Some(rest) = value.get(at..).filter(|rest| !rest.is_empty()) {
        if rest.starts_with(quote) {
            return at;
        }
        // In plain JSON, `\"` is part of the value.
        let skip = if quote == "\"" && rest.starts_with('\\') { 2 } else { 1 };
        at += rest.chars().take(skip).map(char::len_utf8).sum::<usize>();
    }
    value.len()
}

/// What the next word is.
enum Pending {
    /// A secret: `--password hunter2`.
    Value,
    /// `name:password`, after `-u`.
    NameAndPassword,
    /// The start of a header, after `-H`.
    Header,
    /// Part of a secret that a quote opened, until the word that closes it;
    /// without a quote, this one word.
    Rest(Option<char>),
}

/// Reads a command word by word.
#[derive(Default)]
struct Scan {
    pending: Option<Pending>,
    /// Which of [`TELLING`] this command holds so far, so that `-p` is read by
    /// the program it belongs to: `docker exec db mysql -pX`, `sh -c "mysql
    /// -pX"`.
    words: Vec<&'static str>,
    /// The word before this one, when it is one of [`SCHEMES`]. `Bearer`
    /// makes the next one a secret.
    previous: Option<&'static str>,
    /// For how many more words `basic`, `token` and `digest` do the same.
    schemes: u8,
}

const SCHEMES: [&str; 4] = ["bearer", "basic", "token", "digest"];
const AUTHORIZATION: &str = "authorization:";
const SEPARATORS: [&str; 5] = ["&&", "||", ";", "|", "&"];
const USER_FLAGS: [&str; 4] = ["-u", "--user", "-U", "--proxy-user"];
/// Words that change how a later one is read, with those of [`MYSQL`].
const TELLING: [&str; 6] = ["configure", "docker", "login", "podman", "redis-cli", "sshpass"];
const MYSQL: [&str; 9] = [
    "mysql",
    "mysqldump",
    "mysqladmin",
    "mysqlimport",
    "mysqlshow",
    "mysqlcheck",
    "mariadb",
    "mariadb-dump",
    "mariadb-admin",
];

impl Scan {
    fn next(&mut self, word: &str) -> Option<String> {
        let quoted = Quoted::of(word);
        let after_scheme = match self.previous {
            Some("bearer") => true,
            Some(_) => self.schemes > 0,
            None => false,
        };
        self.schemes = self.schemes.saturating_sub(1);
        let mut name = quoted.body;
        if name.contains(':')
            && let Some(at) = name.to_ascii_lowercase().rfind(AUTHORIZATION)
        {
            name = name.get(at + AUTHORIZATION.len()..).unwrap_or("");
            self.schemes = 2;
        }
        self.previous = SCHEMES.into_iter().find(|scheme| scheme.eq_ignore_ascii_case(name));
        let is_flag = quoted.is_flag();
        let is_separator = SEPARATORS.contains(&quoted.body);
        match self.pending.take() {
            // A flag where a value should be: the one before took none.
            Some(Pending::Value | Pending::NameAndPassword) if is_flag || is_separator => {}
            Some(Pending::Value) => return Some(self.hide(&quoted)),
            Some(Pending::NameAndPassword) => {
                self.follow(&quoted);
                return Some(quoted.hidden_after_colon());
            }
            Some(Pending::Header) => return Some(self.header(&quoted)),
            Some(Pending::Rest(closing)) => {
                if closing.is_some_and(|quote| !quoted.trailing.contains(quote)) {
                    self.pending = Some(Pending::Rest(closing));
                }
                return (self.previous != Some("bearer")).then(|| quoted.hidden());
            }
            None => {}
        }
        if is_separator {
            self.words.clear();
            return None;
        }
        if after_scheme && !is_flag {
            return Some(self.hide(&quoted));
        }
        if let Some(shown) = self.quoted_assignment(&quoted) {
            return Some(shown);
        }
        if is_flag {
            return Some(self.flag(&quoted));
        }
        // `aws configure set aws_secret_access_key VALUE`
        if self.has(&["configure"]) && is_secret_name(quoted.body) {
            self.pending = Some(Pending::Value);
        }
        let name = quoted.body.rsplit('/').next().unwrap_or("");
        let telling = TELLING.iter().chain(&MYSQL).find(|word| **word == name);
        self.words.extend(telling.filter(|word| !self.has(&[**word])));
        if word.ends_with([';', '|']) || word.ends_with("&&") {
            self.words.clear();
        }
        None
    }

    fn has(&self, any: &[&str]) -> bool {
        self.words.iter().any(|word| any.contains(word))
    }

    fn hide(&mut self, quoted: &Quoted<'_>) -> String {
        self.follow(quoted);
        quoted.hidden()
    }

    /// `-p 'my secret'`: a value that opens a quote goes on until it closes.
    fn follow(&mut self, quoted: &Quoted<'_>) {
        if let Some(quote) = quoted.leading.chars().last()
            && quoted.trailing.is_empty()
        {
            self.pending = Some(Pending::Rest(Some(quote)));
        }
    }

    /// `KEY="a b"`, `--password="a b"`: the first word of the value.
    fn quoted_assignment(&mut self, quoted: &Quoted<'_>) -> Option<String> {
        let (name, value) = quoted.unopened().split_once('=')?;
        let value = Quoted::of(value);
        let quote = value.leading.chars().last().filter(|q| !value.trailing.contains(*q))?;
        // `"token="`: this quote closes the word's own.
        let closes = value.body.is_empty() && quoted.leading.contains(quote);
        if closes || !(is_secret_flag(name) || is_secret_name(name.trim_start_matches('-'))) {
            return None;
        }
        self.pending = Some(Pending::Rest(Some(quote)));
        Some(format!("{}{name}={}{PLACEHOLDER}", quoted.leading, value.leading))
    }

    fn flag(&mut self, quoted: &Quoted<'_>) -> String {
        let (word, body, leading) = (quoted.text, quoted.body, quoted.leading);
        if matches!(body, "-H" | "--header") {
            self.pending = Some(Pending::Header);
            return word.to_owned();
        }
        if let Some(value) = quoted.unopened().strip_prefix("--header=") {
            return format!("{leading}--header={}", self.header(&Quoted::of(value)));
        }
        if USER_FLAGS.contains(&body)
            || names::fold(body.trim_start_matches('-')) == "oauth2_bearer"
        {
            self.schemes = 2;
        }
        if USER_FLAGS.contains(&body) {
            self.pending = Some(Pending::NameAndPassword);
            return word.to_owned();
        }
        if let Some((name, value)) = quoted.unopened().split_once('=')
            && USER_FLAGS.contains(&name)
        {
            let value = Quoted::of(value);
            if let Some(quote) = value.leading.chars().last()
                && !value.trailing.contains(quote)
                && value.body.contains(':')
            {
                self.pending = Some(Pending::Rest(Some(quote)));
            }
            return format!("{leading}{name}={}", value.hidden_after_colon());
        }
        // `-ubob:pw`, as curl takes it.
        if let Some(value) = body.strip_prefix("-u").filter(|v| !v.is_empty()) {
            return format!(
                "{leading}-u{}{}",
                Quoted::of(value).hidden_after_colon(),
                quoted.trailing
            );
        }
        if let Some((short, takes_next)) = self.password_flag()
            && let Some(value) = body.strip_prefix(short)
            && !body.starts_with("--")
        {
            if !value.is_empty() {
                return format!("{leading}{short}{PLACEHOLDER}{}", quoted.trailing);
            }
            if takes_next {
                self.pending = Some(Pending::Value);
            }
            return word.to_owned();
        }
        if !body.contains('=') && is_secret_flag(body) {
            self.pending = Some(Pending::Value);
        }
        word.to_owned()
    }

    /// The short flag that carries a password for a program in this command,
    /// and whether the password may be the next word. A lone `-p` makes MySQL
    /// ask, and its next word is a database.
    fn password_flag(&self) -> Option<(&'static str, bool)> {
        let login = self.has(&["login"]) && self.has(&["docker", "podman"]);
        if self.has(&["sshpass"]) || login {
            Some(("-p", true))
        } else if self.has(&MYSQL) {
            Some(("-p", self.has(&["login"])))
        } else {
            self.has(&["redis-cli"]).then_some(("-a", true))
        }
    }

    /// The word after `-H`: `Name:value`, or `Name:` before its value.
    fn header(&mut self, quoted: &Quoted<'_>) -> String {
        let Some((name, value)) = quoted.body.split_once(':') else {
            return quoted.text.to_owned();
        };
        if !is_secret_name(name) {
            return quoted.text.to_owned();
        }
        if !quoted.leading.is_empty() {
            self.follow(quoted);
        } else if value.is_empty() {
            self.pending = Some(Pending::Rest(None));
        }
        if value.is_empty() {
            return quoted.text.to_owned();
        }
        format!("{}{name}:{PLACEHOLDER}{}", quoted.leading, quoted.trailing)
    }
}

/// A word, its quotes and what is between them. `\"`, as in
/// `bash -c "echo \"x\""`, is a quote too.
struct Quoted<'a> {
    text: &'a str,
    leading: &'a str,
    body: &'a str,
    trailing: &'a str,
}

impl<'a> Quoted<'a> {
    fn of(text: &'a str) -> Self {
        let quotes = ['\'', '"', '\\'];
        let (leading, rest) = text.split_at(text.len() - text.trim_start_matches(quotes).len());
        let (body, trailing) = rest.split_at(rest.trim_end_matches(quotes).len());
        Self { text, leading, body, trailing }
    }

    /// The word without the quotes in front.
    fn unopened(&self) -> &'a str {
        self.text.get(self.leading.len()..).unwrap_or("")
    }

    fn is_flag(&self) -> bool {
        self.body.len() > 1 && self.body.starts_with('-')
    }

    fn hidden(&self) -> String {
        format!("{}{PLACEHOLDER}{}", self.leading, self.trailing)
    }

    /// `name:password` keeps the name.
    fn hidden_after_colon(&self) -> String {
        match self.body.split_once(':') {
            Some((name, _)) => format!("{}{name}:{PLACEHOLDER}{}", self.leading, self.trailing),
            None => self.text.to_owned(),
        }
    }
}
