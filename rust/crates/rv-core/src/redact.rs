//! Hides credentials in text that rv logs or shows.
//!
//! This first version covers the common shapes: `KEY=value` with a secret
//! name, `--password value`, `Bearer value`, `https://user:password@host` and
//! keys that start with a known prefix. The Swift rv's
//! `Sources/RVDomain/CommandLineRedaction.swift` covers more, and its tests
//! are the acceptance list for the log lane (LANES.md, lane D).

/// What a hidden value reads as.
pub const PLACEHOLDER: &str = "[redacted]";

const SECRET_WORDS: [&str; 16] = [
    "password",
    "passwd",
    "pass",
    "pwd",
    "pw",
    "passphrase",
    "secret",
    "token",
    "auth",
    "authorization",
    "credential",
    "credentials",
    "cookie",
    "bearer",
    "apikey",
    "pgpassword",
];

const KEY_BEFORE_KEY: [&str; 7] =
    ["api", "access", "private", "secret", "signing", "encryption", "account"];

/// A known issuer's prefix and the fewest characters that follow it in a
/// real key, so that words such as `sk-worker` stay readable.
const TOKEN_PREFIXES: [(&str, usize); 14] = [
    ("ghp_", 30),
    ("gho_", 30),
    ("ghs_", 30),
    ("github_pat_", 30),
    ("sk_live_", 16),
    ("sk_test_", 16),
    ("sk-", 20),
    ("xoxb-", 10),
    ("xoxp-", 10),
    ("glpat-", 20),
    ("AKIA", 16),
    ("ASIA", 16),
    ("AIza", 30),
    ("npm_", 30),
];

/// The command with every credential replaced by [`PLACEHOLDER`]. Spacing and
/// quotes stay, so the shape of the command is still readable.
#[must_use]
pub fn command(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut hide_next = false;
    for piece in text.split_inclusive(char::is_whitespace) {
        let word = piece.trim_end_matches(char::is_whitespace);
        let space = piece.get(word.len()..).unwrap_or("");
        if word.is_empty() {
            out.push_str(piece);
            continue;
        }
        let bare = word.trim_matches(['\'', '"']);
        if hide_next && is_scheme(bare) {
            out.push_str(word);
        } else if hide_next && !bare.starts_with('-') {
            hide_next = false;
            out.push_str(&word.replacen(bare, PLACEHOLDER, 1));
        } else {
            hide_next = takes_secret(bare);
            out.push_str(&one_word(word));
        }
        out.push_str(space);
    }
    out
}

/// Whether the word after this one is a secret.
fn takes_secret(bare: &str) -> bool {
    let is_flag = bare.starts_with("--") && !bare.contains('=') && names_a_secret(bare);
    let is_header = bare.strip_suffix(':').is_some_and(names_a_secret);
    is_flag || is_header || bare.eq_ignore_ascii_case("bearer")
}

/// The word between `Authorization:` and the credential itself.
fn is_scheme(bare: &str) -> bool {
    ["bearer", "basic", "token", "digest"].iter().any(|s| bare.eq_ignore_ascii_case(s))
}

fn one_word(word: &str) -> String {
    if let Some((name, value)) = word.split_once('=')
        && !value.is_empty()
        && names_a_secret(name)
    {
        let bare = value.trim_matches(['\'', '"']);
        let shown =
            if bare.is_empty() { value.to_owned() } else { value.replacen(bare, PLACEHOLDER, 1) };
        return format!("{name}={shown}");
    }
    let word = url_password(word);
    known_tokens(&word)
}

/// Whether a flag, variable or header name says that it holds a secret, read
/// word by word: `DB_PASSWORD` and `X-Api-Key` do, `author` does not.
fn names_a_secret(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    let words: Vec<&str> =
        lower.split(|c: char| !c.is_ascii_alphanumeric()).filter(|w| !w.is_empty()).collect();
    words.iter().any(|w| SECRET_WORDS.contains(w))
        || words
            .windows(2)
            .any(|pair| matches!(pair, [first, "key" | "keys"] if KEY_BEFORE_KEY.contains(first)))
}

fn url_password(word: &str) -> String {
    let Some((scheme, rest)) = word.split_once("://") else { return word.to_owned() };
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let (authority, tail) = rest.split_at(authority_end);
    match authority.rsplit_once('@').and_then(|(user, host)| {
        user.split_once(':')
            .map(|(name, _)| format!("{scheme}://{name}:{PLACEHOLDER}@{host}{tail}"))
    }) {
        Some(hidden) => hidden,
        None => word.to_owned(),
    }
}

fn known_tokens(word: &str) -> String {
    for (prefix, least) in TOKEN_PREFIXES {
        let Some(start) = word.find(prefix) else { continue };
        let (before, from) = word.split_at(start);
        if before.ends_with(|c: char| c.is_ascii_alphanumeric()) {
            continue;
        }
        let end = from
            .find(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '_' | '-')))
            .unwrap_or(from.len());
        if end >= prefix.len() + least {
            let after = from.get(end..).unwrap_or("");
            return format!("{before}{PLACEHOLDER}{after}");
        }
    }
    word.to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hides_the_common_shapes() {
        for (text, want) in [
            ("GITHUB_TOKEN=abc git push", "GITHUB_TOKEN=[redacted] git push"),
            ("tool --password hunter2 -v", "tool --password [redacted] -v"),
            (
                "git clone https://bob:pw@h.example/a",
                "git clone https://bob:[redacted]@h.example/a",
            ),
            ("curl -H 'Authorization: Bearer abc'", "curl -H 'Authorization: Bearer [redacted]'"),
            ("X_API_KEY=\"abc\" run", "X_API_KEY=\"[redacted]\" run"),
        ] {
            assert_eq!(command(text), want);
        }
    }

    #[test]
    fn leaves_ordinary_words_alone() {
        for text in ["git log --author bob", "ls sk-worker-1", "echo max_tokens=4", "make -j4"] {
            assert_eq!(command(text), text);
        }
    }
}
