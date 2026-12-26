//! Names that say they hold a secret.

/// Flags whose next word is a secret. Whole names only: `--max-tokens`,
/// `--secret-id` and `--password-stdin` hold none.
const FLAGS: [&str; 37] = [
    "password",
    "passwd",
    "pass",
    "pw",
    "pwd",
    "passphrase",
    "db_password",
    "admin_password",
    "secret",
    "client_secret",
    "api_secret",
    "app_secret",
    "secret_key",
    "secret_access_key",
    "token",
    "api_token",
    "auth_token",
    "access_token",
    "refresh_token",
    "bearer_token",
    "session_token",
    "id_token",
    "github_token",
    "oauth_token",
    "personal_access_token",
    "api_key",
    "apikey",
    "access_key",
    "access_key_id",
    "private_key",
    "auth",
    "authorization",
    "bearer",
    "oauth2_bearer",
    "aws_secret_access_key",
    "aws_session_token",
    "secret_token",
];

const WORDS: [&str; 21] = [
    "password",
    "passwd",
    "pass",
    "pwd",
    "pw",
    "passphrase",
    "secret",
    "token",
    "auth",
    "oauth",
    "authorization",
    "credential",
    "credentials",
    "cookie",
    "session",
    "signature",
    "bearer",
    "apikey",
    "privatekey",
    "accesskey",
    "secretkey",
];

/// A word that ends in one of these: `dbpassword`, `githubtoken`.
const ENDINGS: [&str; 7] =
    ["password", "passwd", "secret", "token", "apikey", "passwords", "secrets"];

/// `SECRETS`, `DB_PASSWORDS`. A `keys` alone holds none: `SSH_KEYS_DIR`.
const PLURALS: [&str; 11] = [
    "passwords",
    "passwds",
    "passphrases",
    "secrets",
    "keys",
    "apikeys",
    "privatekeys",
    "accesskeys",
    "secretkeys",
    "cookies",
    "signatures",
];

/// `<word> key`: `api_key`, `X-Access-Key`, `AccountKey`.
const BEFORE_KEY: [&str; 7] =
    ["api", "access", "private", "secret", "signing", "encryption", "account"];

/// Parts of the name in `NAME=value` that make the value a secret.
const PARTS: [&str; 12] = [
    "password",
    "passwd",
    "secret",
    "token",
    "authorization",
    "credential",
    "api_key",
    "apikey",
    "private_key",
    "privatekey",
    "access_key",
    "accesskey",
];

/// `Api-Key` as `api_key`.
pub(super) fn fold(name: &str) -> String {
    name.to_lowercase().replace(['-', '.'], "_")
}

/// `--api-key`: the next word, or what is after `=`, is a secret.
pub(super) fn is_secret_flag(flag: &str) -> bool {
    FLAGS.contains(&fold(flag.trim_start_matches('-')).as_str())
}

/// Whether a variable, header or field holds a secret, read word by word:
/// `X-Auth-Token`, `DB_PASSWORD` and `apiKey` do, `author` and `max_tokens` do
/// not.
pub(super) fn is_secret_name(name: &str) -> bool {
    let words = words(name);
    let words: Vec<&str> = words
        .iter()
        .map(|w| w.strip_suffix('s').filter(|_| PLURALS.contains(&w.as_str())).unwrap_or(w))
        .collect();
    words.iter().any(|w| WORDS.contains(w) || ENDINGS.iter().any(|end| w.ends_with(end)))
        || words.windows(2).any(|pair| matches!(pair, [first, "key"] if BEFORE_KEY.contains(first)))
}

/// The same for the name in `NAME=value`, where any part of it counts:
/// `PASSWORD2=x`. A number of tokens (`max_tokens=4`) is no secret.
pub(super) fn mentions_secret(name: &str, value: &str) -> bool {
    let folded = fold(name);
    let counts = folded.ends_with("tokens") && value.chars().all(|c| c.is_ascii_digit());
    !counts
        && !value.is_empty()
        && (PARTS.iter().any(|part| folded.contains(part)) || is_secret_name(name))
}

/// The words of a name, in small letters: `apiKey` is `api` and `key`,
/// `XAuthToken` is `x`, `auth` and `token`.
fn words(name: &str) -> Vec<String> {
    let letters: Vec<char> = name.trim().chars().collect();
    let mut words = vec![String::new()];
    for (at, letter) in letters.iter().enumerate() {
        let before = at.checked_sub(1).and_then(|i| letters.get(i));
        let next_is_small = letters.get(at + 1).is_some_and(|c| c.is_lowercase());
        let starts = letter.is_uppercase()
            && before.is_some_and(|b| {
                b.is_lowercase() || b.is_numeric() || (b.is_uppercase() && next_is_small)
            });
        let is_gap = !letter.is_alphanumeric();
        if starts || is_gap {
            words.push(String::new());
        }
        if !is_gap && let Some(word) = words.last_mut() {
            word.extend(letter.to_lowercase());
        }
    }
    words.retain(|word| !word.is_empty());
    words
}
