//! Keys in a text that is not known to hold any: code, notes, data.
//!
//! Only what nobody would write there for another reason counts: a word that
//! begins as a known service's keys do, a random one right after a name such
//! as `apiKey`, a password after a name such as `dbpass`, the inside of a
//! private key, and an address that lets somebody in. An example of a key, or
//! a word that is merely called `password`, stays.

use std::ops::Range;

use super::looks::{is_example, is_known_key, is_mixed, is_random, is_uuid};
use super::names::is_key_name;
use super::{data, ends_word, key_in_address, passwords, sign_in};
use crate::hide::PRIVATE_KEY;

/// Each key's name, which can be empty, and where the key stands.
pub(super) type Keys<'a> = Vec<(&'a str, Range<usize>)>;

/// Gives the text back with some of the `keys` in it replaced.
pub(super) fn rewrite<N: AsRef<str>>(
    text: &str,
    mut keys: Vec<(N, Range<usize>)>,
    replace: &mut dyn FnMut(&str, &str) -> Option<String>,
) -> String {
    // Of two that overlap, the longer one, which begins first.
    keys.sort_by_key(|(_, place)| (place.start, usize::MAX - place.end));
    let mut out = String::with_capacity(text.len());
    let mut done = 0;
    for (name, place) in keys {
        let Some(key) = text.get(place.clone()).filter(|_| place.start >= done) else { continue };
        out.push_str(text.get(done..place.start).unwrap_or(""));
        match replace(name.as_ref(), key) {
            Some(new) => out.push_str(&new),
            None => out.push_str(key),
        }
        done = place.end;
    }
    out + text.get(done..).unwrap_or("")
}

/// The keys of a text. It is `for_show` when it is a test or an example, where
/// passwords are made up.
pub(super) fn keys(text: &str, for_show: bool) -> Keys<'_> {
    let mut found = private_keys(text);
    found.extend(addresses(text));
    found.extend(passwords::passwords(text, for_show));
    found.extend(data::in_dumps(text));
    found.extend(data::in_a_table(text));
    found.extend(data::in_a_cluster_secret(text));
    found.extend(data::phrases(text));
    found.extend(data::wallet(text).map(|place| ("", place)));
    found.extend(words(text));
    found
}

/// How far a label may be from its value.
const NEAR: usize = 200;

/// The words that begin as a known service's keys do, and the random ones
/// whose name says that they are keys.
fn words(text: &str) -> Keys<'_> {
    // A browser's cookies, however each is called.
    let are_cookies = text.contains("\"cookies\"");
    let is_cookie_file = text.contains("HTTP Cookie File");
    let (mut found, mut aws_secrets, mut has_aws_id) = (Vec::new(), Vec::new(), false);
    let (mut at, mut before, mut last) = (0, "", "");
    let mut label = ("", 0);
    for piece in text.split_inclusive(ends_word) {
        let word = piece.trim_end_matches(ends_word);
        let place = at..at + word.len();
        at += piece.len();
        if word.contains(|c: char| c.is_alphanumeric()) {
            if is_known_key(word) {
                has_aws_id |= word.len() == 20;
                found.push((if is_key_name(before) { before } else { "" }, place.clone()));
            } else if last.eq_ignore_ascii_case("basic") {
                if is_sign_in(word).unwrap_or_else(|| is_a_kind_of_random(word)) {
                    found.push((last, place.clone()));
                }
            } else if is_a_kind_of_random(word) {
                let near = (place.start - label.1 <= NEAR).then_some(label.0);
                let is_given = text.get(..place.start).is_some_and(|text| text.ends_with('='));
                let is_header =
                    ["bearer", "basic"].iter().any(|one| last.eq_ignore_ascii_case(one));
                let name = match last {
                    _ if is_header => Some(last),
                    _ if is_cookie_file || (are_cookies && is_given) => Some("cookie"),
                    // `{"key": "token", "value": "…"}`, `<key>Token</key><string>…`
                    "value" | "Value" if are_cookies => Some("cookie"),
                    "value" | "Value" | "string" if !is_key_name(before) => near,
                    // The id says which key it is, and Google's files have both.
                    _ if before == "private_key_id" => Some(before),
                    _ if before == "accounts" && is_wallet_key(word) => Some("PRIVATE_KEY"),
                    _ => Some(before).filter(|name| is_key_name(name) && !name.contains('/')),
                };
                let name = name.filter(|name| !name.is_empty());
                if let Some(name) = name.filter(|_| is_header || is_value(text, &place)) {
                    found.push((name, place.clone()));
                } else if is_an_aws_secret(word) {
                    aws_secrets.push(("AWS_SECRET_ACCESS_KEY", place.clone()));
                }
            }
            if ["name", "key", "Name", "Key"].contains(&last) {
                label = if is_key_name(word) { (word, place.end) } else { ("", 0) };
            }
            last = word;
            // `apiKey: string = "…"`, `the token is …`, `</key>`
            if !["string", "str", "String", "is"].contains(&word) && !word.starts_with('/') {
                before = word;
            }
        }
        if piece.ends_with('\n') {
            before = "";
        }
    }
    if has_aws_id {
        // `Credentials.new('AKIA…', '…')`
        found.extend(aws_secrets);
    }
    found
}

/// Whether a password in base64, as `user:password`, is no example. `None` when
/// this is something else.
fn is_sign_in(word: &str) -> Option<bool> {
    let (mut bits, mut count) = (0_u32, 0);
    let mut plain = String::new();
    for b in word.trim_end_matches('=').bytes() {
        let value = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        (bits, count) = (bits << 6 | u32::from(value), count + 6);
        if count >= 8 {
            count -= 8;
            plain.push(char::from((bits >> count & 0xff) as u8));
        }
    }
    let is_plain = plain.chars().all(|c| c.is_ascii_graphic() || c == ' ');
    let (_, password) = plain.split_once(':').filter(|_| is_plain)?;
    Some(password.len() >= 6 && !passwords::is_made_of_examples(password))
}

/// Whether a word is what a name was given: it stands in quotes or in a tag,
/// right after a `=`, or at the end of the line. A type or another name in code
/// does not.
fn is_value(text: &str, place: &Range<usize>) -> bool {
    let before = text.get(..place.start).unwrap_or("");
    // Base64 can end in `==`.
    let after = text.get(place.end..).unwrap_or("").trim_start_matches(['=', '\r', ' ']);
    before.ends_with(['"', '\'', '`', '='])
        || (before.ends_with('>') && after.starts_with('<') && !after.starts_with("</key>"))
        || after.is_empty()
        || after.starts_with('\n')
}

/// Stricter than [`is_random`]: a path is no key, and the secret of an AWS key
/// has a `/` now and then.
fn is_a_kind_of_random(word: &str) -> bool {
    word.len() >= 16
        && !word.contains('@')
        && !is_example(word)
        // Where a coin is, which everybody may know.
        && !(word.starts_with("0x") && word.len() == 42)
        // The first part of a web token, as handbooks have it: `{"alg":`.
        && !word.starts_with("eyJhbGci")
        && (is_an_aws_secret(word) || is_uuid(word) || word.split(['/', '+']).any(is_mixed))
}

fn is_an_aws_secret(word: &str) -> bool {
    let has = |is: fn(&u8) -> bool| word.bytes().any(|b| is(&b));
    word.len() == 40
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"+/".contains(&b))
        && has(u8::is_ascii_digit)
        && has(u8::is_ascii_lowercase)
        && has(u8::is_ascii_uppercase)
}

/// `accounts: ['0x…']`, as the settings of Ethereum's tools have it.
fn is_wallet_key(word: &str) -> bool {
    let key = word.strip_prefix("0x").unwrap_or(word);
    let is_hex = key.bytes().all(|b| b.is_ascii_hexdigit());
    key.len() == 64 && !is_example(key) && (is_hex || is_mixed(key))
}

/// What stands between `-----BEGIN PRIVATE KEY-----` and its end. An example
/// has a word or two there, and a sentence goes on.
fn private_keys(text: &str) -> Keys<'_> {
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
        if is_begin && begins_as_a_key(key) {
            let start = start + (inside.len() - inside.trim_start().len());
            found.push(("PRIVATE_KEY", start..start + key.len()));
        }
    }
    found
}

/// Whether a long line of base64 comes first, after the signs that code and
/// notes put around it, or the lines that say how the key is locked.
fn begins_as_a_key(text: &str) -> bool {
    let is_code = |c: char| c.is_ascii_alphanumeric() || "+/=".contains(c);
    let mut words = text.split(|c: char| !is_code(c)).filter(|word| {
        // The `n` of a `\n`, and the `//` of a note.
        word.len() > 1 && word.contains(|c: char| c.is_ascii_alphanumeric())
    });
    let is_locked =
        ["Proc-Type", "DEK-Info", "Version", "Comment"].iter().any(|word| text.starts_with(word));
    if is_locked {
        return words.any(|word| word.len() >= 32 && is_random(word));
    }
    words.next().is_some_and(|word| word.len() >= 32 && (is_random(word) || is_mixed(word)))
}

/// `postgres://ann:s3cret-pw@host`, `https://hooks.slack.com/services/…`
fn addresses(text: &str) -> Keys<'_> {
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
                let key = key_in_address("", address);
                key.filter(|key| is_random(key) || is_a_kind_of_random(key)).map(|key| ("", key))
            }
        };
        if let Some((name, key)) = key.filter(|(_, key)| !is_example(key)) {
            let start = key.as_ptr() as usize - text.as_ptr() as usize;
            found.push((name, start..start + key.len()));
        }
    }
    // `app:…@tcp(db:3306)/shop`, as Go has it.
    for at in ["@tcp(", "@unix("].iter().flat_map(|end| text.match_indices(end)).map(|(at, _)| at) {
        let before = text.get(..at).unwrap_or("");
        let end = |c: char| c.is_whitespace() || "\"'`".contains(c);
        let sign_in = before.rsplit(end).next().unwrap_or("");
        if let Some((user, password)) = sign_in.split_once(':').filter(|(_, p)| is_no_example(p)) {
            found.push((user, at - password.len()..at));
        }
    }
    found
}

/// `password`, `<password>`, `${PASSWORD}` and `{pw}` are examples or code.
fn is_no_example(password: &str) -> bool {
    password.len() >= 8
        && password.contains(|c: char| c.is_ascii_digit())
        && !password.starts_with('$')
        && !password.contains(['{', '}', '<', '(', '['])
        && !["%s", "**"].iter().any(|part| password.contains(part))
        && !passwords::is_made_of_examples(password)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hidden(text: &str) -> String {
        rewrite(text, keys(text, false), &mut |_, _| Some("X".to_owned()))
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
            "const dsn = \"app:%@tcp(db:3306)/shop\"",
            "curl -H 'Cookie: sid=1' -H 'Authorization: Basic %'",
            "see https://hooks.slack.com/services/T01/B02/% there",
        ] {
            assert_eq!(
                hidden(&line.replace('%', long)),
                line.replace('%', "X").replace("ghp_", "")
            );
        }
        let sign_in = "Authorization: Basic YW5uOnJpdmVyLWxhbXA=";
        assert_eq!(hidden(sign_in), "Authorization: Basic X=");
        assert_eq!(
            hidden("Authorization: Basic dXNlcjpwYXNzd29yZA=="),
            "Authorization: Basic dXNlcjpwYXNzd29yZA=="
        );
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
    }
    #[test]
    fn a_label_names_the_value_beside_it() {
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2";
        for text in [
            "<key>API_KEY</key><string>%</string>",
            "<key>ClientSecret</key>\n  <string>%</string>",
            "<add key=\"ClearTextPassword\" value=\"%\" />",
            "{\"key\": \"token\",\n \"value\": \"%\", \"type\": \"string\"}",
            "- name: DB_TOKEN\n  value: %\n",
            "{\"cookies\": [{\"name\": \"sid\", \"value\": \"%\"}]}",
            "# Netscape HTTP Cookie File\n.a.test\tTRUE\t/\tTRUE\t0\tsid\t%\n",
            "curl -H 'Authorization: Bearer %' https://api.test",
        ] {
            assert_eq!(hidden(&text.replace('%', long)), text.replace('%', "X"));
        }
        for text in [
            "<key>BuildId</key><string>%</string>",
            "{\"key\": \"size\", \"value\": \"%\"}",
            "{\"Sources/Session.swift\": \"%\"}",
        ] {
            let text = text.replace('%', long);
            assert_eq!(hidden(&text), text);
        }
    }
}
