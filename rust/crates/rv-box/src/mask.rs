//! Keys in a project's own files: where they stand in the text.
//!
//! Read here: `.env` and its variants, sign-in files (`.npmrc`, `.yarnrc.yml`,
//! `.netrc`, `.pypirc`), settings that are known to hold keys
//! (`terraform.tfvars`, `secrets.toml`, `.docker/config.json`), and passwords
//! inside addresses (`postgres://user:pw@host/db`), also in `.git/config`. In a
//! file that Git does not track, rv looks closer: see [`untracked`].

mod data;
mod der;
mod looks;
mod loose;
mod names;
mod notes;
mod parts;
mod passwords;
mod settings;
mod unnamed;

use std::path::Path;

use looks::{is_example as is_example_word, is_mixed, starts_like_a_key};
pub(crate) use looks::{is_like_a_key, is_random};
use names::{in_words, is_key_name, is_open, words};
pub(crate) use parts::{mean_the_same, parts};

/// How to read a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    Dotenv,
    Npmrc,
    /// `.yarnrc.yml`
    Yarnrc,
    Netrc,
    Pypirc,
    /// Names and values, however they are written.
    Settings,
    /// Passwords inside addresses, and Git's `extraheader`.
    Addresses,
    /// Settings by their looks. What is no key for sure stays.
    Guessed,
    /// `.htpasswd` and `.pgpass`: a password at the end of each line.
    Passwords,
    /// A file that is called like a key, and may be nothing else.
    OneKey,
    /// What a person wrote down for themselves.
    Notes,
    /// Any other text, where only what is clearly a key counts.
    Loose,
    /// Code: a random word counts when it is in quotes or in a note.
    Code,
    /// A test, an example or a handbook, where passwords are made up.
    Shown,
}

impl Kind {
    /// Whether rv only came upon a key in a file, which may hold none at all.
    pub(crate) fn is_by_chance(self) -> bool {
        matches!(
            self,
            Self::Guessed | Self::OneKey | Self::Notes | Self::Loose | Self::Code | Self::Shown
        )
    }
}

/// How a file's keys are written, when it is one that holds keys.
pub(crate) fn kind(path: &Path) -> Option<Kind> {
    let name = path.file_name()?.to_string_lossy().to_lowercase();
    // `.env.local`, `.env-local`, `.envrc`, and Cloudflare's own.
    if [".env", ".dev.vars"].iter().any(|start| name.starts_with(start))
        || [".env", ".flaskenv"].iter().any(|end| name.ends_with(end))
    {
        // A template holds examples.
        let examples = [".example", ".sample", ".template", ".dist", ".schema"];
        return (!examples.iter().any(|end| name.ends_with(end))).then_some(Kind::Dotenv);
    }
    match name.as_str() {
        ".npmrc" | ".yarnrc" => Some(Kind::Npmrc),
        ".yarnrc.yml" => Some(Kind::Yarnrc),
        ".netrc" | "_netrc" => Some(Kind::Netrc),
        ".pypirc" => Some(Kind::Pypirc),
        ".git-credentials" => Some(Kind::Addresses),
        ".htpasswd" => Some(Kind::Passwords),
        "config" | "config.worktree" if path.iter().any(|part| part == ".git") => {
            Some(Kind::Addresses)
        }
        _ => {
            let folder = path.parent().and_then(Path::file_name).unwrap_or_default();
            let folder = folder.to_string_lossy().to_lowercase();
            holds_settings_with_keys(&name, &folder).then_some(Kind::Settings)
        }
    }
}

/// How to look for keys in a file that [`kind`] does not know, when Git does
/// not track it. In one that Git tracks, a key is in the history as well, and
/// the box could not commit what it changes there.
pub(crate) fn untracked(path: &Path) -> Kind {
    const ENDS: [&str; 10] =
        ["toml", "yml", "yaml", "json", "ini", "properties", "cfg", "conf", "cnf", "sentryclirc"];
    const FOLDERS: [&str; 6] =
        ["config", "conf", "secrets", "credentials", "group_vars", "host_vars"];
    const BEGINNINGS: [&str; 11] = [
        "config",
        "settings",
        "local.settings",
        "application",
        "appsettings",
        "bootstrap",
        "database",
        "docker-compose",
        "compose",
        "values",
        "sentry",
    ];
    const WORDS: [&str; 5] = ["secret", "credential", "oauth", "token", "my.cnf"];
    let lower = |name: Option<&std::ffi::OsStr>| {
        name.map(|name| name.to_string_lossy().to_lowercase()).unwrap_or_default()
    };
    let name = lower(path.file_name());
    let folder = lower(path.parent().and_then(Path::file_name));
    let (_, end) = name.rsplit_once('.').unwrap_or(("", ""));
    let is_called = BEGINNINGS.iter().any(|start| name.starts_with(start))
        || WORDS.iter().any(|word| name.contains(word))
        || FOLDERS.contains(&&*folder)
        || end == "sentryclirc";
    let is_for_show = is_for_show(path, &name);
    if is_for_show || is_example(&name) || is_made_by_tools(path, &name) {
        Kind::Shown
    } else if ENDS.contains(&end) && is_called {
        Kind::Guessed
    } else if is_one_key(&name) {
        Kind::OneKey
    } else if ["txt", "md", "markdown", "org", "text"].contains(&end) {
        Kind::Notes
    } else if CODE.contains(&end) {
        Kind::Code
    } else {
        Kind::Loose
    }
}

/// How files of code end.
const CODE: [&str; 40] = [
    "c", "cc", "cjs", "cpp", "cs", "cts", "cxx", "dart", "erl", "ex", "exs", "fs", "go", "groovy",
    "h", "hpp", "hs", "java", "jl", "js", "jsx", "kt", "kts", "lua", "m", "mjs", "ml", "mm", "mts",
    "php", "py", "rb", "rs", "scala", "sol", "svelte", "swift", "ts", "tsx", "vue",
];

/// `.vault_pass`, `api-key.txt`
fn is_one_key(name: &str) -> bool {
    let (stem, end) = name.trim_start_matches('.').rsplit_once('.').unwrap_or((name, ""));
    ["", "txt", "key", "token", "pass", "secret"].contains(&end) && names::is_key_name(stem)
}

/// Lists of sums, and the code of others, which are full of random words. A
/// key there still counts when it is one for sure.
fn is_made_by_tools(path: &Path, name: &str) -> bool {
    const FOLDERS: [&str; 7] =
        ["node_modules", "vendor", "Pods", "third_party", "site-packages", ".venv", "venv"];
    const ENDS: [&str; 11] = [
        ".lock",
        "-lock.json",
        "-lock.yaml",
        ".lockb",
        "go.sum",
        ".resolved",
        ".map",
        ".min.js",
        ".snap",
        ".tsbuildinfo",
        ".svg",
    ];
    ENDS.iter().any(|end| name.ends_with(end))
        || path.iter().any(|part| FOLDERS.iter().any(|folder| part == *folder))
}

/// Tests, examples and handbooks.
fn is_for_show(path: &Path, name: &str) -> bool {
    const FOLDERS: [&str; 18] = [
        "test",
        "tests",
        "testing",
        "testdata",
        "spec",
        "specs",
        "__tests__",
        "fixture",
        "fixtures",
        "mock",
        "mocks",
        "__mocks__",
        "example",
        "examples",
        "sample",
        "samples",
        "doc",
        "docs",
    ];
    let is_one = |folder: &str| FOLDERS.contains(&folder) || folder.ends_with("tests");
    // Real requests, that a test recorded once.
    let is_recorded = |folder: &str| {
        ["cassettes", "vcr_cassettes", "recordings", "__recordings__"].contains(&folder)
    };
    let stem = name.split('.').next().unwrap_or("");
    let folders = path.parent().into_iter().flatten();
    let mut folders = folders.map(|folder| folder.to_string_lossy().to_lowercase());
    if folders.clone().any(|folder| is_recorded(&folder)) {
        return false;
    }
    ["readme", "changelog", "test_"].iter().any(|start| name.starts_with(start))
        || [".test.", ".spec."].iter().any(|part| name.contains(part))
        || ["_test", "_spec", "tests"].iter().any(|end| stem.ends_with(end))
        || folders.any(|folder| is_one(&folder))
}

fn is_example(name: &str) -> bool {
    [".example", ".sample", ".template", ".dist"].iter().any(|word| name.contains(word))
}

/// Whether there is a key in a text.
pub(crate) fn has_keys(text: &str, kind: Kind) -> bool {
    let mut has = false;
    rewrite(text, kind, &mut |_, _| {
        has = true;
        None
    });
    has
}

/// Whether a piece of a database makes a table or a column for keys. Every
/// table has a `PRIMARY KEY`.
pub(crate) fn makes_a_place_for_keys(sql: &str) -> bool {
    let mut names = sql.split(|c: char| !(c.is_alphanumeric() || "_-".contains(c)));
    sql.contains("CREATE TABLE")
        && names.any(|name| {
            let is_bare = ["key", "keys"].iter().any(|key| name.eq_ignore_ascii_case(key));
            !is_bare && names::is_name_of_keys(name)
        })
}

/// Whether a piece of data has the key of a known service in it, and whether
/// it has a word that chance made.
pub(crate) fn random_in_data(text: &str) -> (bool, bool) {
    let (mut is_known, mut is_random, mut at) = (false, false, 0);
    for piece in text.split_inclusive(ends_word) {
        let word = piece.trim_end_matches(ends_word);
        is_known |= looks::is_known_key(word);
        is_random |= looks::is_mixed(word)
            && !looks::is_example(word)
            && unnamed::is_a_key(text, &(at..at + word.len()), "", "");
        at += piece.len();
    }
    (is_known || !rv_known::keys(text).is_empty(), is_random)
}

/// Settings that people keep keys in.
fn holds_settings_with_keys(name: &str, folder: &str) -> bool {
    const ENDS: [&str; 5] = ["toml", "yml", "yaml", "json", "ini"];
    let (stem, end) = name.rsplit_once('.').unwrap_or((name, ""));
    let stem = stem.trim_start_matches('.');
    let is_called = |names: &[&str]| names.contains(&stem);
    !is_example(name)
        && (matches!(
            (folder, name),
            (_, ".secrets" | "credentials" | "kubeconfig" | ".mcp.json" | "mcp.json")
                | (".aws" | ".kube", "config")
                | (".docker", "config.json")
                | (".claude", "settings.json" | "settings.local.json")
        ) || [".tfvars", ".tfvars.json", ".tfstate", ".tfstate.backup"]
            .iter()
            .any(|end| name.ends_with(end))
            || (ENDS.contains(&end)
                && is_called(&["secret", "secrets", "credential", "credentials"]))
            || (end == "properties" && is_called(&["local", "key", "keystore", "secrets"]))
            || (end == "json"
                && (stem.starts_with("client_secret")
                    || ["firebase-adminsdk", "service-account", "service_account"]
                        .iter()
                        .any(|word| stem.contains(word)))))
}

/// Goes through the keys in a text and gives the text back with some of them
/// replaced. `replace` gets each key's name and value; `None` keeps it.
pub(crate) fn rewrite(
    text: &str,
    kind: Kind,
    replace: &mut dyn FnMut(&str, &str) -> Option<String>,
) -> String {
    let look = loose::Look {
        for_show: kind == Kind::Shown,
        is_code: kind == Kind::Code,
        unnamed: match kind {
            Kind::Shown => 0,
            Kind::OneKey => usize::MAX,
            _ => loose::MANY,
        },
    };
    match kind {
        Kind::Settings | Kind::Guessed | Kind::Yarnrc | Kind::Pypirc => {
            let mut keys = settings::keys(text, kind == Kind::Guessed);
            let others = loose::keys(text, look).into_iter();
            keys.extend(others.map(|(name, place)| (name.to_owned(), place)));
            return loose::rewrite(text, keys, replace);
        }
        Kind::Netrc => return settings::netrc(text, replace),
        Kind::Passwords => return loose::rewrite(text, data::after_colons(text), replace),
        Kind::Notes => {
            let mut keys = loose::keys(text, look);
            keys.extend(notes::passwords(text, false));
            if keys.iter().any(|(name, _)| names::is_password_name(name)) {
                keys.extend(notes::passwords(text, true));
            }
            return loose::rewrite(text, keys, replace);
        }
        Kind::OneKey | Kind::Loose | Kind::Code | Kind::Shown => {
            let word = data::only_word(text).filter(|_| kind == Kind::OneKey);
            let keys = match word {
                Some(place) => vec![("KEY", place)],
                None => loose::keys(text, look),
            };
            return loose::rewrite(text, keys, replace);
        }
        Kind::Dotenv | Kind::Npmrc | Kind::Addresses => {}
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while !rest.is_empty() {
        let (line, after) = match kind {
            Kind::Dotenv => entry(rest),
            _ => rest.split_at(rest.find('\n').map_or(rest.len(), |at| at + 1)),
        };
        let found = match kind {
            Kind::Dotenv => in_dotenv(line),
            Kind::Npmrc => after_word(line, &["_authToken", "_password", "_auth"]),
            _ => in_extra_header(line),
        };
        let new = found.and_then(|found| {
            let new = replace(found.name, found.value)?;
            let start = found.value.as_ptr() as usize - line.as_ptr() as usize;
            let (before, from) = line.split_at_checked(start)?;
            Some(format!("{before}{new}{}", from.get(found.value.len()..)?))
        });
        let line = new.as_deref().unwrap_or(line);
        out.push_str(&match kind {
            // A key can stand in a command there.
            Kind::Addresses if new.is_none() => settings::between(line, replace),
            _ => in_addresses(line, replace),
        });
        rest = after;
    }
    out
}

struct Found<'a> {
    name: &'a str,
    /// A part of the line it was found in.
    value: &'a str,
}

/// One entry of a `.env` file, which can go over several lines when its value
/// stands in quotes.
fn entry(text: &str) -> (&str, &str) {
    let end = text.find('\n').map_or(text.len(), |at| at + 1);
    let whole = || {
        let line = text.get(..end)?;
        let (_, value) = assigned(line)?;
        let quote = value.chars().next().filter(|c| "\"'`".contains(*c))?;
        let start = value.as_ptr() as usize - text.as_ptr() as usize + 1;
        let close = start + closing(text.get(start..)?, quote)?;
        Some(close + text.get(close..)?.find('\n').map_or(text.len() - close, |at| at + 1))
    };
    text.split_at(whole().unwrap_or(end))
}

/// The name, and what follows the `=`, or the `:` that some readers take too.
fn assigned(line: &str) -> Option<(&str, &str)> {
    let (name, value) = line.trim_start_matches('\u{feff}').split_once(['=', ':'])?;
    let mut words = name.split_whitespace();
    let name = match (words.next(), words.next(), words.next()) {
        (Some("export"), Some(name), None) | (Some(name), None, _) => name,
        _ => return None,
    };
    let is_name = name.chars().all(|c| c.is_alphanumeric() || "_.-".contains(c));
    is_name.then(|| (name, value.trim_start_matches([' ', '\t'])))
}

/// Where a quoted text ends.
fn closing(text: &str, quote: char) -> Option<usize> {
    let mut skip = false;
    text.char_indices().find_map(|(at, c)| {
        if std::mem::take(&mut skip) {
            return None;
        }
        skip = c == '\\' && quote == '"';
        (c == quote).then_some(at)
    })
}

fn in_dotenv(entry: &str) -> Option<Found<'_>> {
    let Some(note) = entry.trim_start().strip_prefix('#') else {
        return in_assignment(entry).or_else(|| by_its_beginning(entry));
    };
    // A key that is switched off is still one, and a sentence is none.
    let off = in_assignment(note.trim_start_matches(['#', ' ', '\t']));
    off.filter(|found| !found.value.contains(char::is_whitespace))
        .or_else(|| by_its_beginning(note))
}

/// The first word that starts as the keys of a known service do.
fn by_its_beginning(text: &str) -> Option<Found<'_>> {
    let mut name = "";
    text.split(ends_word).filter(|word| !word.is_empty()).find_map(|value| {
        let found = starts_like_a_key(value).then_some(Found { name, value });
        name = value;
        found
    })
}

fn ends_word(c: char) -> bool {
    let is_sign = matches!(c, '"' | '\'' | '`' | '=' | ':' | ',' | ';' | '&' | '?' | '#');
    is_sign || matches!(c, '<' | '>' | '(' | ')' | '[' | ']' | '{' | '}') || c.is_whitespace()
}

fn in_assignment(entry: &str) -> Option<Found<'_>> {
    let (name, rest) = assigned(entry)?;
    let quote = rest.chars().next().filter(|c| "\"'`".contains(*c));
    let quoted = quote.and_then(|quote| {
        let inside = rest.get(1..)?;
        inside.get(..closing(inside, quote)?)
    });
    let value = quoted.unwrap_or_else(|| {
        let ends = [rest.find('\n'), rest.find(" #"), rest.find("\t#")];
        let end = ends.into_iter().flatten().min().unwrap_or(rest.len());
        rest.get(..end).unwrap_or(rest).trim_end()
    });
    if let Some(value) = key_in_address(name, value) {
        return Some(Found { name, value });
    }
    // `${OTHER}` names a key and is none.
    let is_key = !value.is_empty() && !value.starts_with("${");
    // An address is no key, and may hold one: see `in_addresses`.
    let is_address = value.contains("://") && (password_in(value).is_some() || !is_key_name(name));
    let is_secret = is_key_name(name)
        || passwords::is_a_pin(name, value)
        || starts_like_a_key(value)
        || ((is_random(value) || (is_mixed(value) && !is_example_word(value)))
            && !is_open(&words(&in_words(name))));
    (is_key && !is_address && is_secret).then_some(Found { name, value })
}

/// `word = value` or `word: value`.
fn after_word<'a>(line: &'a str, words: &[&'static str]) -> Option<Found<'a>> {
    let line = line.trim_end();
    words.iter().find_map(|word| {
        let (_, rest) = line.split_once(word)?;
        let rest = rest.trim_start().strip_prefix(['=', ':'])?.trim_start();
        let value = match rest.chars().next().filter(|c| "\"'".contains(*c)) {
            Some(quote) => rest.get(1..)?.split(quote).next()?,
            None => rest.split([' ', '\t']).next()?,
        };
        (!value.is_empty() && !value.starts_with("${")).then_some(Found { name: word, value })
    })
}

/// The key that Git sends along: `extraheader = AUTHORIZATION: basic …`.
fn in_extra_header(line: &str) -> Option<Found<'_>> {
    let (name, value) = line.split_once('=')?;
    let is_one = name.trim().eq_ignore_ascii_case("extraheader");
    let value = value.trim().trim_matches('"').rsplit([' ', ':']).next()?;
    (is_one && !value.is_empty()).then_some(Found { name: "extraheader", value })
}

/// The part of an address that lets in whoever has it: the end of a webhook's,
/// or `?token=…`.
fn key_in_address<'a>(name: &str, address: &'a str) -> Option<&'a str> {
    const WEBHOOKS: [&str; 5] = [
        "hooks.slack.com/",
        "hooks.zapier.com/",
        "discord.com/api/webhooks/",
        "discordapp.com/api/webhooks/",
        "api.telegram.org/bot",
    ];
    let (_, rest) = address.split_once("://")?;
    let (place, query) = rest.split_once('?').unwrap_or((rest, ""));
    let in_query = query.split(['&', '#']).find_map(|pair| {
        let (name, value) = pair.split_once('=')?;
        let is_key = is_key_name(name) || ["sig", "signature"].contains(&name);
        (is_key && value.len() >= 8 && !value.contains(['{', '$'])).then_some(value)
    });
    let is_webhook = WEBHOOKS.iter().any(|start| place.starts_with(start))
        || words(&in_words(name)).contains(&"WEBHOOK");
    let is_long = |part: &&str| part.len() >= 20 && part.contains(|c: char| c.is_ascii_digit());
    in_query.or_else(|| place.split('/').skip(1).filter(is_long).last().filter(|_| is_webhook))
}

/// Replaces the password of every `scheme://user:password@host`, and a key
/// that stands there alone: `https://ghp_…@github.com`.
fn in_addresses(text: &str, replace: &mut dyn FnMut(&str, &str) -> Option<String>) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find("://") {
        let (before, after) = rest.split_at(at + 3);
        out.push_str(before);
        rest = after;
        let Some((user, password)) = sign_in(rest) else { continue };
        let tail = rest.get(user.len() + password.len()..).unwrap_or("");
        let host = tail.split(ENDS_HOST).next().unwrap_or("");
        out.push_str(user);
        match replace(&format!("{}{host}", user.trim_end_matches(':')), password) {
            Some(new) => out.push_str(&new),
            None => out.push_str(password),
        }
        rest = tail;
    }
    out + rest
}

const ENDS_HOST: [char; 9] = ['/', '?', '#', ' ', '\t', '"', '\'', '\n', '`'];

/// `user:` and the password at the start of `user:password@host`.
fn sign_in(text: &str) -> Option<(&str, &str)> {
    // A password can hold a `/` or a `#` that nobody escaped, but never the
    // end of the line.
    let line = text.split([' ', '\t', '"', '\'', '\n', '`']).next()?;
    let host = line.split(ENDS_HOST).next()?;
    let place = if host.contains('@') { host } else { line };
    let (sign_in, _) = place.rsplit_once('@')?;
    let Some(colon) = sign_in.find(':') else {
        let is_key = starts_like_a_key(sign_in) || is_random(sign_in);
        return (is_key && !sign_in.contains('/')).then_some(("", sign_in));
    };
    let (user, password) = sign_in.split_at_checked(colon + 1)?;
    (!password.is_empty() && !user.contains('/')).then_some((user, password))
}

fn password_in(address: &str) -> Option<&str> {
    sign_in(address.split_once("://")?.1).map(|(_, password)| password)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hidden(text: &str, kind: Kind) -> (String, Vec<(String, String)>) {
        let mut found = Vec::new();
        let new = rewrite(text, kind, &mut |name, value| {
            found.push((name.to_owned(), value.to_owned()));
            Some("X".to_owned())
        });
        (new, found)
    }

    #[test]
    fn a_dotenv_file_keeps_everything_but_its_keys() {
        let text = "# STRIPE_KEY=not this\nPORT=3000\nexport STRIPE_SECRET_KEY=sk_live_1 # live\n\
                    A_TOKEN = \"two\\\"x\"\nPRIVATE_KEY='-----BEGIN\nabc\n-----END'\nNAME=ann\r\n\
                    API_KEY=k1\r\nODD=ghp_0123456789012345678901\nKEY_FILE=/etc/x\nPUBLIC_KEY=p\n\
                    DATABASE_URL=postgres://ann:pw@db.test:5432/x?a=b\nEMPTY_KEY=\nLINK_KEY=${API_KEY}\n\
                    LAST_SECRET=z";
        let (new, found) = hidden(text, Kind::Dotenv);
        let expected = "# STRIPE_KEY=not this\nPORT=3000\nexport STRIPE_SECRET_KEY=X # live\n\
                    A_TOKEN = \"X\"\nPRIVATE_KEY='X'\nNAME=ann\r\n\
                    API_KEY=X\r\nODD=X\nKEY_FILE=/etc/x\nPUBLIC_KEY=p\n\
                    DATABASE_URL=postgres://ann:X@db.test:5432/x?a=b\nEMPTY_KEY=\nLINK_KEY=${API_KEY}\n\
                    LAST_SECRET=X";
        assert_eq!(new, expected);
        let found: Vec<_> = found.iter().map(|(n, v)| (n.as_str(), v.as_str())).collect();
        assert_eq!(found[1], ("A_TOKEN", "two\\\"x"));
        assert_eq!(found[2], ("PRIVATE_KEY", "-----BEGIN\nabc\n-----END"));
        assert_eq!(found[5], ("ann@db.test:5432", "pw"));
        assert_eq!(rewrite(text, Kind::Dotenv, &mut |_, _| None), text);
    }

    #[test]
    fn a_key_with_a_name_of_its_own_is_found() {
        for (line, is_key) in [
            ("JWT=some-words-of-mine", true),
            ("STRIPE_APIKEY=abc", true),
            ("accessToken=abc", true),
            ("THING=9f86d081884c7d659a2feaa0c55ad015", true),
            ("THING=team:Zm9vYmFyMTIzNDU2Nzg5MA==", true),
            ("APP_NAME=my-shop-2026-production-eu", false),
            ("DB_HOST=db-1.eu-west-1.example.com", false),
            ("CACHE=/var/cache/0123456789abcdefghij", false),
            ("BUILD_ID=9f86d081884c7d659a2feaa0c55ad015", false),
            ("NODE_ENV=production", false),
            ("JWT_ALGORITHM=HS256", false),
            ("AUTH_NAME=9f86d081884c7d659a2feaa0c55ad015", true),
        ] {
            assert_eq!(hidden(line, Kind::Dotenv).1.len() == 1, is_key, "{line}");
        }
    }

    #[test]
    fn a_key_is_found_however_its_line_is_written() {
        let key = "sk_live_51H8abcdefGHIJKLmnop";
        for line in [
            "STRIPE_KEY: %",
            "export\tSTRIPE_KEY=%",
            "\u{feff}STRIPE_KEY=%",
            "#STRIPE_KEY=%",
            "# old: STRIPE_KEY=% # until May",
            "setenv STRIPE_KEY %",
            "API=https://api.test/v1?key=%&x=1",
            "%",
        ] {
            let (new, _) = hidden(&line.replace('%', key), Kind::Dotenv);
            assert!(!new.contains("51H8"), "{new}");
        }
        assert_eq!(hidden("#DB_PASSWORD=hunter2\n", Kind::Dotenv).0, "#DB_PASSWORD=X\n");
        // A note does not swallow the lines below it.
        let (new, _) = hidden("# NOTE=\"odd\nA_KEY=\"abc\"\n", Kind::Dotenv);
        assert_eq!(new, "# NOTE=\"odd\nA_KEY=\"X\"\n");
    }

    #[test]
    fn an_address_that_lets_anybody_in_holds_a_key() {
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2";
        for (line, expected) in [
            ("SLACK_URL=https://hooks.slack.com/services/T01/B02/%", true),
            ("DISCORD=https://discord.com/api/webhooks/123456789012345678/%", true),
            ("DEPLOY_WEBHOOK_URL=\"https://ci.test/hook/%\" # x", true),
            ("BLOB_URL=https://x.test/a?sv=1&sig=%&se=2", true),
            ("API_URL=https://api.test/v1?access_token=%", true),
            ("DOC_URL=https://docs.test/d/%", false),
            ("API_URL=https://api.test/v1?page=%", false),
        ] {
            let (new, found) = hidden(&line.replace('%', long), Kind::Dotenv);
            assert_eq!(new, line.replace('%', if expected { "X" } else { long }));
            assert_eq!(found.len(), usize::from(expected));
        }
    }

    #[test]
    fn a_quote_that_never_ends_hides_its_line() {
        let (new, _) = hidden("A_KEY=\"abc\nB_KEY=def\n", Kind::Dotenv);
        assert_eq!(new, "A_KEY=X\nB_KEY=X\n");
    }

    #[test]
    fn other_files_with_keys_are_read() {
        for (kind, text, expected) in [
            (
                Kind::Npmrc,
                "//registry.npmjs.org/:_authToken=npm_abc\nregistry=https://r.test/\n",
                "//registry.npmjs.org/:_authToken=X\nregistry=https://r.test/\n",
            ),
            (Kind::Npmrc, "_authToken=${NPM_TOKEN}\n", "_authToken=${NPM_TOKEN}\n"),
            (Kind::Yarnrc, "npmAuthToken: \"abc\"\n", "npmAuthToken: \"X\"\n"),
            (
                Kind::Netrc,
                "machine h login me password s3 # x\n",
                "machine h login me password X # x\n",
            ),
            (Kind::Pypirc, "[pypi]\npassword = pypi-abc\n", "[pypi]\npassword = X\n"),
            (
                Kind::Addresses,
                "url = https://ann:tok@github.com/a/b.git\nurl = git@github.com:a/b\n",
                "url = https://ann:X@github.com/a/b.git\nurl = git@github.com:a/b\n",
            ),
            (Kind::Addresses, "https://ann:a/b#c@h.test\n", "https://ann:X@h.test\n"),
            (
                Kind::Addresses,
                "[http \"https://github.com/\"]\n\textraheader = AUTHORIZATION: basic eDp0b2s=\n",
                "[http \"https://github.com/\"]\n\textraheader = AUTHORIZATION: basic X\n",
            ),
            (
                Kind::Addresses,
                "url = https://ghp_0123456789012345678901@github.com/a/b\nurl = ssh://git@h.test/a\n",
                "url = https://X@github.com/a/b\nurl = ssh://git@h.test/a\n",
            ),
        ] {
            assert_eq!(hidden(text, kind).0, expected);
        }
    }

    #[test]
    fn templates_hold_examples_and_no_keys() {
        let is = |path: &str| kind(Path::new(path));
        assert_eq!(is("app/.env"), Some(Kind::Dotenv));
        assert_eq!(is(".ENV.local"), Some(Kind::Dotenv));
        assert_eq!(is("prod.env"), Some(Kind::Dotenv));
        assert_eq!(is(".envrc"), Some(Kind::Dotenv));
        assert_eq!(is(".env-local"), Some(Kind::Dotenv));
        assert_eq!(is(".dev.vars"), Some(Kind::Dotenv));
        assert_eq!(is("bin/setenv"), None);
        assert_eq!(is(".env.example"), None);
        assert_eq!(is(".git/config"), Some(Kind::Addresses));
        assert_eq!(is("src/config"), None);
        assert_eq!(is(".npmrc"), Some(Kind::Npmrc));
    }
}
