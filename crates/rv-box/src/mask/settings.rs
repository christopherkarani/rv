//! Keys in settings files: TOML, YAML, JSON, INI, Terraform's variables, and
//! the sign-in files that are written like one of them.
//!
//! rv does not parse them, so a file with a mistake in it is read too. It
//! looks for `name = value`, `name: value` and `"name": "value"` wherever they
//! stand, and hides the value when its name or its beginning says that it is a
//! key.

use std::ops::Range;

use super::looks::{is_example, is_mixed};
use super::names::is_password_name;
use super::passwords::is_a_pin;
use super::{
    ends_word, in_addresses, is_key_name, is_like_a_key, is_random, key_in_address, password_in,
    starts_like_a_key,
};

type Replace<'a> = &'a mut dyn FnMut(&str, &str) -> Option<String>;

/// Each key's name, and where the key stands. Where a file is only `guessed` to
/// hold keys, a value that is a text for people, another name or an example is
/// none.
pub(super) fn keys(text: &str, guessed: bool) -> Vec<(String, Range<usize>)> {
    let mut found = Vec::new();
    rewrite(text, guessed, &mut |name, value| {
        let start = value.as_ptr() as usize - text.as_ptr() as usize;
        found.push((name.to_owned(), start..start + value.len()));
        None
    });
    found
}

fn rewrite(text: &str, guessed: bool, replace: Replace<'_>) -> String {
    let mut out = String::with_capacity(text.len());
    let (mut done, mut from) = (0, 0);
    while let Some(at) = after(text, from).find(['=', ':']).map(|at| from + at) {
        from = at + 1;
        let line = text.get(..at).and_then(|before| before.rfind('\n')).map_or(0, |end| end + 1);
        let before = text.get(line.max(done)..at).unwrap_or("");
        let Some(name) = name_at_the_end(before) else { continue };
        let line = text.get(line..at).unwrap_or("");
        let Some(value) = value(text, from, line) else { continue };
        let found = text.get(value.clone()).unwrap_or("");
        let Some(key) = key_in(name, found) else { continue };
        if guessed && is_plain(name, found.get(key.clone()).unwrap_or("")) {
            continue;
        }
        let key = value.start + key.start..value.start + key.end;
        out.push_str(&between(text.get(done..key.start).unwrap_or(""), replace));
        let shown = text.get(key.clone()).unwrap_or("");
        match replace(name, shown) {
            Some(new) => out.push_str(&new),
            None => out.push_str(shown),
        }
        (done, from) = (key.end, key.end);
    }
    out + &between(after(text, done), replace)
}

/// `machine host login me password secret`, over as many lines as it likes.
pub(super) fn netrc(text: &str, replace: Replace<'_>) -> String {
    let mut out = String::with_capacity(text.len());
    let (mut host, mut login, mut before) = ("", "", "");
    for piece in text.split_inclusive(char::is_whitespace) {
        let word = piece.trim_end();
        let key = match before {
            "password" if !word.is_empty() => replace(&format!("{login}@{host}"), word),
            _ => None,
        };
        match before {
            "machine" => host = word,
            "login" => login = word,
            _ => {}
        }
        match key {
            Some(new) => out.extend([&*new, piece.get(word.len()..).unwrap_or("")]),
            None => out.push_str(piece),
        }
        if !word.is_empty() {
            before = word;
        }
    }
    out
}

fn after(text: &str, at: usize) -> &str {
    text.get(at..).unwrap_or("")
}

/// The name right before a `=` or a `:`, with or without its quotes.
fn name_at_the_end(text: &str) -> Option<&str> {
    let text = text.trim_end_matches([' ', '\t']);
    if let Some(quote) = text.chars().last().filter(|c| "\"'".contains(*c)) {
        return text.strip_suffix(quote)?.rsplit(quote).next().filter(|name| !name.is_empty());
    }
    let is_name = |c: char| c.is_alphanumeric() || "_.-".contains(c);
    let start = text.trim_end_matches(is_name).len();
    text.get(start..).filter(|name| !name.is_empty())
}

/// Where the value after a `=` or a `:` stands. `line` is what is before it on
/// its line.
fn value(text: &str, from: usize, line: &str) -> Option<Range<usize>> {
    let rest = after(text, from);
    let start = from + (rest.len() - rest.trim_start_matches([' ', '\t']).len());
    let rest = after(text, start);
    for quote in ["\"\"\"", "'''"] {
        if let Some(inside) = rest.strip_prefix(quote) {
            let length = inside.find(quote).unwrap_or(inside.len());
            return some(start + quote.len(), length);
        }
    }
    let to_end = rest.find('\n').unwrap_or(rest.len());
    let on_line = rest.get(..to_end)?;
    if let Some(quote) = rest.chars().next().filter(|c| "\"'`".contains(*c)) {
        let inside = rest.get(1..)?;
        let length = super::closing(inside, quote).unwrap_or(to_end - 1);
        return some(start + 1, length);
    }
    let word = on_line.trim_end();
    let is_block = word.starts_with(['|', '>'])
        && word.chars().skip(1).all(|c| c.is_ascii_digit() || "+-".contains(c));
    if word.is_empty() || is_block {
        return below(text, start + to_end, indent(line), is_block);
    }
    // In a `"…"` of its own, in `{…}`, or alone on its line.
    let ends: &[&str] = match () {
        () if line.matches('"').count() % 2 == 1 => &["\"", ";", "\\"],
        () if line.contains('{') => &[",", "}", " #"],
        () => &[" #", "\t#", " //"],
    };
    let end = ends.iter().filter_map(|end| on_line.find(end)).min().unwrap_or(on_line.len());
    some(start, on_line.get(..end)?.trim_end().len())
}

fn some(start: usize, length: usize) -> Option<Range<usize>> {
    (length > 0).then_some(start..start + length)
}

fn indent(line: &str) -> usize {
    line.len() - line.trim_start_matches([' ', '\t']).len()
}

/// A value on the lines below its name, which stand further in.
fn below(text: &str, end: usize, own: usize, is_block: bool) -> Option<Range<usize>> {
    let lines = after(text, end + 1);
    let mut length = 0;
    for line in lines.split_inclusive('\n') {
        let words = line.trim();
        // `X-Api-Key:` and `- …` below it, as recorded requests have it.
        if let Some(item) = words.strip_prefix("- ").filter(|_| length == 0 && !is_block) {
            let is_in = indent(line) >= own && (is_random(item) || starts_like_a_key(item));
            let start = end + 1 + line.find(item)?;
            return is_in.then_some(start..start + item.len());
        }
        // Without a mark, other settings may be there.
        let is_text = is_block || !words.contains(['=', ':']) && !words.starts_with(['-', '#']);
        if !words.is_empty() && (indent(line) <= own || !is_text) {
            break;
        }
        length += line.len();
    }
    let value = lines.get(..length)?;
    let skip = value.len() - value.trim_start().len();
    some(end + 1 + skip, value.trim().len())
}

/// The part of a value that is a key.
fn key_in(name: &str, value: &str) -> Option<Range<usize>> {
    let part = |key: &str| {
        let start = key.as_ptr() as usize - value.as_ptr() as usize;
        start..start + key.len()
    };
    if value.contains("://") {
        return key_in_address(name, value).map(part);
    }
    // `Bearer …` goes with any key.
    let words = value.split_once(' ').filter(|(first, _)| {
        ["bearer", "basic", "token"].iter().any(|scheme| first.eq_ignore_ascii_case(scheme))
    });
    let key = words.map_or(value, |(_, key)| key.trim());
    let is_key = starts_like_a_key(key)
        || (is_key_name(name) && !stands_for_another(name, key))
        || is_a_pin(name, key)
        // Google's name for one of its keys, beside the key.
        || (name == "private_key_id" && is_random(key));
    is_key.then(|| part(key))
}

/// `"input_token": "NextToken"`, `"secret": "Where you keep it"`
fn is_plain(name: &str, value: &str) -> bool {
    let is_a_text = !value.contains("-----") && value.contains(char::is_whitespace);
    let is_a_word = value.chars().all(|c| c.is_alphabetic() || "_-. ".contains(c));
    is_a_text || is_example(value) || (is_a_word && !is_password_name(name) && !is_mixed(value))
}

/// A switch, a number, a file, a name for something else, or what is sealed
/// already.
fn stands_for_another(name: &str, value: &str) -> bool {
    const PLAIN: [&str; 9] = ["true", "false", "yes", "no", "on", "off", "null", "none", "~"];
    const BEGINNINGS: [&str; 11] =
        ["${", "$(", "{", "[", "<", "!", "*", "&", "var.", "local.", "ENC["];
    let is_number = value.len() < 8 && value.bytes().all(|b| b.is_ascii_digit());
    let is_password = ["PASS", "PWD", "PIN"].iter().any(|word| name.to_uppercase().contains(word));
    let is_switch = is_number && value.len() == 1;
    let is_file = ["/", "./", "../", "~/"].iter().any(|start| value.starts_with(start))
        && value.contains('.')
        && !is_random(value);
    value.is_empty()
        || is_switch
        || is_file
        || PLAIN.iter().any(|plain| value.eq_ignore_ascii_case(plain))
        || BEGINNINGS.iter().any(|start| value.starts_with(start))
        || (is_number && !is_password)
}

/// What stands between two values: an address may hold a password, any word may
/// be the key of a known service, and `"--api-key", "…"` names the next word.
pub(super) fn between(text: &str, replace: Replace<'_>) -> String {
    let mut out = String::with_capacity(text.len());
    let ends = |c: char| c.is_whitespace() || "\"'`".contains(c);
    let mut before = "";
    for piece in text.split_inclusive(ends) {
        if piece.contains("://") && password_in(piece.trim_end_matches(ends)).is_some() {
            out.push_str(&in_addresses(piece, replace));
            continue;
        }
        for word in piece.split_inclusive(ends_word) {
            let key = word.trim_end_matches(ends_word);
            let new = if starts_like_a_key(key) {
                replace("", key)
            } else if is_after_a_flag(before, key) {
                replace(before, key)
            } else {
                None
            };
            out.push_str(new.as_deref().unwrap_or(key));
            out.push_str(word.get(key.len()..).unwrap_or(""));
            if !key.is_empty() {
                before = key;
            }
        }
    }
    out
}

/// `--key server.pem` names a file.
fn is_after_a_flag(flag: &str, word: &str) -> bool {
    flag.starts_with("--")
        && !word.is_empty()
        && !word.starts_with('-')
        && is_key_name(flag)
        && !stands_for_another(flag, word)
        && (is_like_a_key(word) || !word.contains(['/', '.', '@']))
}

#[cfg(test)]
mod tests {
    use super::super::{Kind, kind, rewrite};

    fn hidden(text: &str) -> String {
        rewrite(text, Kind::Settings, &mut |_, _| Some("X".to_owned()))
    }

    #[test]
    fn a_key_is_found_in_every_way_to_write_settings() {
        for (text, expected) in [
            // Terraform.
            ("db_password = \"pw\"\nregion = \"eu\"\n", "db_password = \"X\"\nregion = \"eu\"\n"),
            (
                "db = { user = \"a\", password = \"b\" }\n",
                "db = { user = \"a\", password = \"X\" }\n",
            ),
            // TOML.
            ("[db]\nuser = 'me'\nPassWord = 'it''s'\n", "[db]\nuser = 'me'\nPassWord = 'X''s'\n"),
            ("private_key = \"\"\"\na\nb\"\"\"\nx = 1\n", "private_key = \"\"\"X\"\"\"\nx = 1\n"),
            // YAML.
            ("a:\n  api_key: two words # x\n  b: c\n", "a:\n  api_key: X # x\n  b: c\n"),
            ("- {name: a, token: b}\n", "- {name: a, token: X}\n"),
            ("key: |\n  one\n  two\n\nnext: 1\n", "key: |\n  X\n\nnext: 1\n"),
            ("  secret: >-\n    one\n  next: 1\n", "  secret: >-\n    X\n  next: 1\n"),
            ("secret:\n  name: a\n  key: b\n", "secret:\n  name: a\n  key: X\n"),
            // JSON, on one line or many.
            (
                "{\"a\":1,\"clientSecret\":\"b\",\"c\":\"d\"}",
                "{\"a\":1,\"clientSecret\":\"X\",\"c\":\"d\"}",
            ),
            (
                "{\n  \"auths\": {\"ghcr.io\": {\"auth\": \"YTpi\"}}\n}",
                "{\n  \"auths\": {\"ghcr.io\": {\"auth\": \"X\"}}\n}",
            ),
            ("\"private_key\": \"-----BEGIN\\nabc\\n\",\n", "\"private_key\": \"X\",\n"),
            ("\"Authorization\": \"Bearer abc\"", "\"Authorization\": \"Bearer X\""),
            // INI, with a value on the next line.
            ("[pypi]\npassword =\n    pypi-abc\n", "[pypi]\npassword =\n    X\n"),
            (
                "aws_access_key_id=AKIA1\naws_secret_access_key = b/c+d\n",
                "aws_access_key_id=X\naws_secret_access_key = X\n",
            ),
            ("Db: \"Host=h;Password=pw;Port=1\"\n", "Db: \"Host=h;Password=X;Port=1\"\n"),
            // A command's words.
            (
                "\"args\": [\"-y\", \"x\", \"--api-key\", \"abc\", \"--key\", \"a.pem\"]",
                "\"args\": [\"-y\", \"x\", \"--api-key\", \"X\", \"--key\", \"a.pem\"]",
            ),
            // A recorded request.
            (
                "X-Api-Key:\n- k99jhCLHiBi2vMYUSRuMibwX\nAccept:\n- '*/*'\n",
                "X-Api-Key:\n- X\nAccept:\n- '*/*'\n",
            ),
            (
                "secrets:\n  - db_password\n  - api_key\n",
                "secrets:\n  - db_password\n  - api_key\n",
            ),
            ("pin: 13\nadmin_pin: 57489068\n", "pin: 13\nadmin_pin: X\n"),
            // By its beginning, wherever it stands.
            ("env:\n  - ghp_0123456789012345678901\n", "env:\n  - X\n"),
            ("url: https://ann:pw@db.test/x\n", "url: https://ann:X@db.test/x\n"),
        ] {
            assert_eq!(hidden(text), expected);
            assert_eq!(rewrite(text, Kind::Settings, &mut |_, _| None), text);
        }
    }

    /// Whatever stands in a file, nothing of it is lost, and the second look
    /// that puts the keys back finds the same ones.
    #[test]
    fn any_text_stays_whole() {
        const BITS: [&str; 26] = [
            "password",
            "key",
            "=",
            ":",
            " ",
            "\n",
            "\"",
            "'",
            "\"\"\"",
            "{",
            "}",
            "[a]\n",
            "|\n",
            ">-\n",
            "  ",
            "ü",
            "x",
            "https://a:b@c",
            "ghp_0123456789012345678901",
            "\\",
            "#",
            ",",
            "Bearer ",
            "machine h login l password ",
            "--api-key ",
            "-----BEGIN PRIVATE KEY-----",
        ];
        let mut seed = 7_u64;
        for _ in 0..20_000 {
            let mut text = String::new();
            for _ in 0..12 {
                seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
                text.push_str(BITS[(seed >> 33) as usize % BITS.len()]);
            }
            for kind in [Kind::Settings, Kind::Netrc, Kind::Dotenv, Kind::Npmrc, Kind::Addresses] {
                let mut found = String::new();
                let same = rewrite(&text, kind, &mut |_, value| {
                    found.push_str(value);
                    None
                });
                assert_eq!(same, text);
                let mut again = String::new();
                rewrite(&text, kind, &mut |_, value| {
                    again.push_str(value);
                    Some("hidden".to_owned())
                });
                assert_eq!(found, again, "{text:?} {kind:?}");
                assert_eq!(super::super::parts(&text, Some(kind)).concat(), text);
            }
        }
    }

    #[test]
    fn what_only_sounds_like_a_key_stays() {
        for text in [
            "use_auth: true\nsession_timeout: 3600\n",
            "password = var.db_password\n",
            "token: ${GITHUB_TOKEN}\napi_key: {{ key }}\n",
            "auth_uri: https://accounts.example.com/o/oauth2/auth\n",
            "publicKey: abc\nkey_file: /etc/x.pem\n",
            "\"private_key_id\": \"abc\",\n",
            "password: !vault |\n",
            "ALLOW_EMPTY_PASSWORD: 1\nssl-key = /etc/mysql/server.key\n",
        ] {
            assert_eq!(hidden(text), text);
        }
        assert_eq!(hidden("password: 1234\n"), "password: X\n");
    }

    #[test]
    fn a_sign_in_over_several_lines_is_found() {
        let shown = |text: &str, kind| {
            let mut names = Vec::new();
            let new = rewrite(text, kind, &mut |name, _| {
                names.push(name.to_owned());
                Some("X".to_owned())
            });
            (new, names)
        };
        let text =
            "machine api.test\n  login me\n  password\n    s3\nmachine b login c password d\n";
        let (new, names) = shown(text, Kind::Netrc);
        assert_eq!(new, text.replace("s3", "X").replace("password d", "password X"));
        assert_eq!(names, ["me@api.test", "c@b"]);
        let text = "npmScopes:\n  me:\n    npmAuthToken: >-\n      abc\n    npmAuthIdent: a:b\n";
        let (new, _) = shown(text, Kind::Yarnrc);
        assert_eq!(new, text.replace("abc", "X").replace("a:b", "X"));
    }

    #[test]
    fn settings_files_are_known_by_name() {
        for name in [
            "terraform.tfvars",
            "envs/prod.auto.tfvars.json",
            "terraform.tfstate.backup",
            ".streamlit/secrets.toml",
            "config/secrets.yml",
            "k8s/Secret.yaml",
            ".aws/credentials",
            ".docker/config.json",
            ".mcp.json",
            ".claude/settings.local.json",
            "android/key.properties",
            "app-firebase-adminsdk-x1.json",
            "client_secret_123.apps.json",
        ] {
            assert_eq!(kind(std::path::Path::new(name)), Some(Kind::Settings), "{name}");
        }
        for name in [
            "terraform.tfvars.example",
            "secrets.example.yml",
            "src/secrets.rs",
            "src/config.json",
            "settings.json",
            "locales/en.json",
        ] {
            assert_eq!(kind(std::path::Path::new(name)), None, "{name}");
        }
    }
}
