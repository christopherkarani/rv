//! Keys in a project's own files: where they stand in the text.
//!
//! Read here: `.env` and its variants, `.npmrc` and `.yarnrc.yml` sign-in
//! lines, `.netrc` and `.pypirc` passwords, and passwords inside addresses
//! (`postgres://user:pw@host/db`), also in `.git/config`.

use std::path::Path;

/// How to read a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    Dotenv,
    Npmrc,
    Netrc,
    Pypirc,
    /// Only passwords inside addresses.
    Addresses,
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
        ".npmrc" | ".yarnrc" | ".yarnrc.yml" => Some(Kind::Npmrc),
        ".netrc" | "_netrc" => Some(Kind::Netrc),
        ".pypirc" => Some(Kind::Pypirc),
        ".git-credentials" => Some(Kind::Addresses),
        "config" if path.iter().any(|part| part == ".git") => Some(Kind::Addresses),
        _ => None,
    }
}

/// Goes through the keys in a text and gives the text back with some of them
/// replaced. `replace` gets each key's name and value; `None` keeps it.
pub(crate) fn rewrite(
    text: &str,
    kind: Kind,
    replace: &mut dyn FnMut(&str, &str) -> Option<String>,
) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while !rest.is_empty() {
        let (line, after) = match kind {
            Kind::Dotenv => entry(rest),
            _ => rest.split_at(rest.find('\n').map_or(rest.len(), |at| at + 1)),
        };
        let found = match kind {
            Kind::Dotenv => in_dotenv(line),
            Kind::Npmrc => after_word(
                line,
                &["_authToken", "npmAuthToken", "npmAuthIdent", "_password", "_auth"],
            ),
            Kind::Pypirc => after_word(line, &["password"]),
            Kind::Netrc => in_netrc(line),
            Kind::Addresses => None,
        };
        let new = found.and_then(|found| {
            let new = replace(found.name, found.value)?;
            let start = found.value.as_ptr() as usize - line.as_ptr() as usize;
            let (before, from) = line.split_at_checked(start)?;
            Some(format!("{before}{new}{}", from.get(found.value.len()..)?))
        });
        out.push_str(&in_addresses(new.as_deref().unwrap_or(line), replace));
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
    let ends = |c: char| c.is_whitespace() || "\"'`=:,;&?#<>()".contains(c);
    let mut name = "";
    text.split(ends).filter(|word| !word.is_empty()).find_map(|value| {
        let found = starts_like_a_key(value).then_some(Found { name, value });
        name = value;
        found
    })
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
    // `${OTHER}` names a key and is none.
    let is_key = !value.is_empty() && !value.starts_with("${");
    // An address is no key, and may hold one: see `in_addresses`.
    let is_address = value.contains("://") && (password_in(value).is_some() || !is_key_name(name));
    let is_secret = is_key_name(name)
        || starts_like_a_key(value)
        || (is_random(value) && !is_open(&words(&name.to_uppercase())));
    (is_key && !is_address && is_secret).then_some(Found { name, value })
}

/// Words in a name that say its value is a key.
fn is_key_name(name: &str) -> bool {
    const SECRET: [&str; 24] = [
        "KEY",
        "TOKEN",
        "SECRET",
        "PASSWORD",
        "PASSWD",
        "PASS",
        "PWD",
        "CREDENTIAL",
        "CREDENTIALS",
        "AUTH",
        "PRIVATE",
        "DSN",
        "COOKIE",
        "SESSION",
        "SALT",
        "SIGNING",
        "WEBHOOK",
        "PAT",
        "JWT",
        "PW",
        "SK",
        "PASSPHRASE",
        "SEED",
        "MNEMONIC",
    ];
    /// `APIKEY`, `accessToken`
    const ENDS: [&str; 4] = ["KEY", "TOKEN", "SECRET", "PASSWORD"];
    let upper = name.to_uppercase();
    let words = words(&upper);
    let is_secret =
        |word: &&str| SECRET.contains(word) || ENDS.iter().any(|end| word.ends_with(end));
    // An AWS key's id signs requests together with its secret.
    upper == "AWS_ACCESS_KEY_ID" || (!is_open(&words) && words.iter().any(is_secret))
}

fn words(name: &str) -> Vec<&str> {
    name.split(['_', '-', '.']).collect()
}

/// Words in a name that say its value is none.
fn is_open(words: &[&str]) -> bool {
    words.contains(&"PUBLIC")
        || words.last().is_some_and(|last| ["PATH", "FILE", "URL", "ID"].contains(last))
}

/// How keys of known services start.
const BEGINNINGS: [&str; 23] = [
    "eyJ",
    "sk-",
    "sk_live_",
    "sk_test_",
    "rk_live_",
    "rk_test_",
    "whsec_",
    "glpat-",
    "xoxb-",
    "xoxp-",
    "xoxa-",
    "xapp-",
    "ghp_",
    "gho_",
    "ghu_",
    "ghs_",
    "ghr_",
    "github_pat_",
    "npm_",
    "pypi-",
    "hf_",
    "AKIA",
    "AIza",
];

fn starts_like_a_key(value: &str) -> bool {
    value.len() >= 20 && BEGINNINGS.iter().any(|start| value.starts_with(start))
}

/// Letters and digits mixed as nobody writes them by hand.
fn is_random(value: &str) -> bool {
    let is_code = |c: char| c.is_ascii_alphanumeric() || "+/=".contains(c);
    !value.starts_with('/')
        && value.split(|c| !is_code(c)).any(|part| {
            let digits = part.chars().filter(char::is_ascii_digit).count();
            part.len() >= 20 && digits >= 3 && part.len() - digits >= 3
        })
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

/// `machine host login me password secret`
fn in_netrc(line: &str) -> Option<Found<'_>> {
    let mut words = line.split_whitespace();
    words.find(|word| *word == "password")?;
    words.next().map(|value| Found { name: "password", value })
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
            (Kind::Npmrc, "npmAuthToken: \"abc\"\n", "npmAuthToken: \"X\"\n"),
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
