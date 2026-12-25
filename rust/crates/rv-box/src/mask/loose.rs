//! Keys in a text that is not known to hold any: code, notes, data.
//!
//! Only what nobody would write there for another reason counts: a word that
//! begins as a known service's keys do, a random one right after a name such
//! as `apiKey`, the inside of a private key, and an address that lets somebody
//! in. A word that is merely called `password` stays.

use std::ops::Range;

use super::{
    ends_word, is_key_name, is_like_a_key, is_random, key_in_address, sign_in, starts_like_a_key,
};
use crate::hide::PRIVATE_KEY;

/// More random words than this after such names are data.
const MOST: usize = 100;

pub(super) fn rewrite(text: &str, replace: &mut dyn FnMut(&str, &str) -> Option<String>) -> String {
    let mut out = String::with_capacity(text.len());
    let mut done = 0;
    for (name, place) in keys(text) {
        let Some(key) = text.get(place.clone()).filter(|_| place.start >= done) else { continue };
        out.push_str(text.get(done..place.start).unwrap_or(""));
        match replace(name, key) {
            Some(new) => out.push_str(&new),
            None => out.push_str(key),
        }
        done = place.end;
    }
    out + text.get(done..).unwrap_or("")
}

/// Each key's name, which can be empty, and where it stands, in order.
fn keys(text: &str) -> Vec<(&str, Range<usize>)> {
    let (mut certain, mut random) = (private_keys(text), Vec::new());
    certain.extend(addresses(text));
    let (mut at, mut before) = (0, "");
    for piece in text.split_inclusive(ends_word) {
        let word = piece.trim_end_matches(ends_word);
        if !word.is_empty() {
            let name = if is_key_name(before) { before } else { "" };
            let place = at..at + word.len();
            if starts_like_a_key(word) && !is_a_name(word) {
                certain.push((name, place));
            } else if before == "accounts" && is_wallet_key(word) {
                certain.push(("PRIVATE_KEY", place));
            } else if !name.is_empty() && is_value(text, &place) && is_a_kind_of_random(word) {
                random.push((name, place));
            }
            // `apiKey: string = "…"`, `the token is …`
            if !["string", "str", "String", "is"].contains(&word) {
                before = word;
            }
        }
        if piece.ends_with('\n') {
            before = "";
        }
        at += piece.len();
    }
    if random.len() <= MOST {
        certain.extend(random);
    }
    // Of two that overlap, the longer one, which begins first.
    certain.sort_by_key(|(_, place)| (place.start, usize::MAX - place.end));
    certain
}

/// `hf_hub_download_all`, `npm_config_user_agent`, `sk-ssh-ed25519@openssh.com`
fn is_a_name(word: &str) -> bool {
    word.contains('@') || !word.contains(|c: char| c.is_ascii_digit() || c.is_ascii_uppercase())
}

/// Whether a word is what a name was given: it stands in quotes, right after a
/// `=`, or at the end of the line. A type or another name in code does not.
fn is_value(text: &str, place: &Range<usize>) -> bool {
    let before = text.get(..place.start).unwrap_or("");
    // Base64 can end in `==`.
    let after = text.get(place.end..).unwrap_or("").trim_start_matches(['=', '\r', ' ']);
    before.ends_with(['"', '\'', '`', '=']) || after.is_empty() || after.starts_with('\n')
}

/// Stricter than [`is_random`]: a path is no key, and the secret of an AWS key
/// has a `/` now and then.
fn is_a_kind_of_random(word: &str) -> bool {
    let has = |is: fn(&char) -> bool| word.chars().any(|c| is(&c));
    let is_aws = word.len() == 40
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"+/".contains(&b))
        && has(char::is_ascii_digit)
        && has(char::is_ascii_lowercase)
        && has(char::is_ascii_uppercase);
    !word.contains('@') && (is_aws || word.split(['/', '+']).any(is_random))
}

/// `accounts: ['0x…']`, as the settings of Ethereum's tools have it.
fn is_wallet_key(word: &str) -> bool {
    let digits = word.strip_prefix("0x").unwrap_or(word);
    digits.len() == 64 && digits.bytes().all(|b| b.is_ascii_hexdigit())
}

/// What stands between `-----BEGIN PRIVATE KEY-----` and its end. An example
/// has a word or two there.
fn private_keys(text: &str) -> Vec<(&str, Range<usize>)> {
    let mut found = Vec::new();
    let mut from = 0;
    while let Some(at) = text.get(from..).and_then(|rest| rest.find(PRIVATE_KEY)) {
        let start = from + at + PRIVATE_KEY.len();
        let head = text.get(..from + at).unwrap_or("");
        let is_begin = head.rsplit("-----").next().is_some_and(|kind| kind.starts_with("BEGIN"));
        let rest = text.get(start..).unwrap_or("");
        let inside = rest.split("-----END").next().unwrap_or("");
        from = if is_begin { start + inside.len() } else { start };
        let key = inside.trim();
        if is_begin && key.len() >= 40 && is_random(key) {
            let start = start + (inside.len() - inside.trim_start().len());
            found.push(("PRIVATE_KEY", start..start + key.len()));
        }
    }
    found
}

/// `postgres://ann:s3cret-pw@host`, `https://hooks.slack.com/services/…`
fn addresses(text: &str) -> Vec<(&str, Range<usize>)> {
    let mut found = Vec::new();
    for (at, _) in text.match_indices("://") {
        let start = at + 3;
        let rest = text.get(start..).unwrap_or("");
        let end = |c: char| c.is_whitespace() || "\"'`<>".contains(c);
        let line = rest.split(end).next().unwrap_or("");
        let key = match sign_in(line) {
            Some((user, password)) if is_no_example(password) => {
                Some((user.trim_end_matches(':'), password))
            }
            _ => {
                let address = text.get(at..start + line.len()).unwrap_or("");
                key_in_address("", address).filter(|key| is_like_a_key(key)).map(|key| ("", key))
            }
        };
        if let Some((name, key)) = key {
            let start = key.as_ptr() as usize - text.as_ptr() as usize;
            found.push((name, start..start + key.len()));
        }
    }
    found
}

/// `password`, `<password>`, `${PASSWORD}` and `{pw}` are examples or code.
fn is_no_example(password: &str) -> bool {
    password.len() >= 8
        && password.contains(|c: char| c.is_ascii_digit())
        && !password.contains(['{', '}', '$', '<', '(', '*', '['])
        && !password.contains("%s")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hidden(text: &str) -> String {
        rewrite(text, &mut |_, _| Some("X".to_owned()))
    }

    #[test]
    fn a_key_in_code_or_notes_is_found() {
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2";
        for line in [
            "Stripe.api_key = '%'",
            "const apiKey: string = \"%\";",
            "token := \"%\"",
            "'password' => '%',",
            "define('AUTH_KEY', '%');",
            "ENV NPM_TOKEN=%",
            "API_TOKEN = %==",
            "  TOKEN: %",
            "curl -H \"Authorization: Bearer ghp_%\"",
            "it is ghp_% now",
            "the prod token is %",
            "db = connect('postgres://app:%@db.test/x')",
            "see https://hooks.slack.com/services/T01/B02/% there",
        ] {
            assert_eq!(
                hidden(&line.replace('%', long)),
                line.replace('%', "X").replace("ghp_", "")
            );
        }
        let pem = format!("-----BEGIN RSA PRIVATE KEY-----\n{long}{long}\n{long}\n-----END RSA");
        assert_eq!(hidden(&pem), "-----BEGIN RSA PRIVATE KEY-----\nX\n-----END RSA");
        let json =
            format!("{{\"private_key\": \"-----BEGIN PRIVATE KEY-----\\n{long}{long}\\n\"}}");
        assert!(!hidden(&json).contains("a1B2"));
    }

    #[test]
    fn what_is_no_key_stays() {
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2";
        for text in [
            "labels = { password: 'Password', token: 'Token' }",
            "SECRET_KEY = os.environ['SECRET_KEY']",
            "const token = await getToken(user2, options3, 'abc');",
            "url = f\"postgres://{user}:{password1}@{host}/db\"",
            "postgres://postgres:postgres@localhost/db",
            "-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----",
            "PRIVATE KEY-----",
            "hf_hub_download_with_cache() or npm_config_user_agent_for",
            "sk-ssh-ed25519-cert-v01@openssh.com",
            "pub const STORAGE_KEY: TPM12IDBINDING3FLAGS4WITHMORE = 8i32;",
            "EXCHANGE_KEY => ECDHKeyExchangeX963SHA224AndMore,",
            "Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request",
            &format!("-----END PRIVATE KEY-----\n{long}{long}\n{long}\n"),
            &format!("\"integrity\": \"sha512-{long}\""),
            &format!("publicKey: '{long}', userId: '{long}'"),
            &format!("commit {long}\n{long}"),
        ] {
            assert_eq!(hidden(text), text);
        }
        // A table of them is data.
        let line = format!("{{\"token\": \"{long}\"}}\n");
        assert_eq!(hidden(&line.repeat(MOST + 1)), line.repeat(MOST + 1));
        assert!(!hidden(&line.repeat(MOST)).contains(long));
    }
}
