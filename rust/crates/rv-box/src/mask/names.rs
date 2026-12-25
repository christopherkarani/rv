//! What a name says about its value.

/// Words in a name that say its value is a key.
pub(super) fn is_key_name(name: &str) -> bool {
    const SECRET: [&str; 27] = [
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
        "AUTHORIZATION",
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
        "PSK",
        "SK",
        "PASSPHRASE",
        "PASSCODE",
        "SEED",
        "MNEMONIC",
    ];
    /// `APIKEY`, `accessToken`
    const ENDS: [&str; 4] = ["KEY", "TOKEN", "SECRET", "PASSWORD"];
    let upper = in_words(name);
    let words = words(&upper);
    let is_secret =
        |word: &&str| SECRET.contains(word) || ENDS.iter().any(|end| word.ends_with(end));
    // An AWS key's id signs requests together with its secret.
    upper == "AWS_ACCESS_KEY_ID"
        || (!is_open(&words) && !is_about_one(&words) && words.iter().any(is_secret))
}

/// Whether somebody may have made the value up, so that it does not look like
/// a key: `dbpass`, `EMAIL_HOST_PASSWORD`, `clientSecret`.
pub(super) fn is_password_name(name: &str) -> bool {
    const ENDS: [&str; 7] =
        ["PASSWORD", "PASSWD", "PASS", "PWD", "PASSPHRASE", "PASSCODE", "SECRET"];
    const OTHERS: [&str; 6] = ["BYPASS", "COMPASS", "ENCOMPASS", "SURPASS", "TRESPASS", "OVERPASS"];
    /// `DB_PASSWORD_PROD`, `password_hash`
    const AFTER: [&str; 14] = [
        "",
        "ADMIN",
        "CONFIRM",
        "DB",
        "DEV",
        "HASH",
        "LIVE",
        "LOCAL",
        "NEW",
        "OLD",
        "PROD",
        "PRODUCTION",
        "ROOT",
        "STAGING",
    ];
    // Every word of a text is asked about, and few have one of these.
    if !["pass", "pwd", "pw", "secret"].iter().any(|part| has(name, part)) {
        return false;
    }
    let upper = in_words(name);
    let words = words(&upper);
    let bare = |word: &str| word.trim_end_matches(|c: char| c.is_ascii_digit()).to_owned();
    let is_one = |word: &str| {
        word == "PW" || (ENDS.iter().any(|end| word.ends_with(end)) && !OTHERS.contains(&word))
    };
    let mut rest = words.iter().rev().map(|word| bare(word));
    rest.find(|word| !AFTER.contains(&&**word)).is_some_and(|word| is_one(&word))
}

/// Whether a name has a part, in small or large letters.
pub(super) fn has(name: &str, part: &str) -> bool {
    let mut windows = name.as_bytes().windows(part.len());
    windows.any(|bytes| bytes.eq_ignore_ascii_case(part.as_bytes()))
}

/// A table or a column of them: `api_keys`, `sessions`.
pub(super) fn is_name_of_keys(name: &str) -> bool {
    is_key_name(name) || name.strip_suffix(['s', 'S']).is_some_and(is_key_name)
}

/// `JWT_ALGORITHM` and `--auth-host` say something about a key. A page's token
/// is only a bookmark.
fn is_about_one(words: &[&str]) -> bool {
    const ENDS: [&str; 22] = [
        "ALG",
        "ALGORITHM",
        "AUDIENCE",
        "DOMAIN",
        "ENABLED",
        "ENDPOINT",
        "ENV",
        "EXPIRES",
        "EXPIRY",
        "HOST",
        "ISSUER",
        "LENGTH",
        "METHOD",
        "MODE",
        "NAME",
        "PORT",
        "PREFIX",
        "PROVIDER",
        "SIZE",
        "TTL",
        "TYPE",
        "VERSION",
    ];
    match words {
        [.., "NEXT" | "PAGE" | "CONTINUATION" | "CURSOR", "TOKEN"] => true,
        [.., last] => ENDS.contains(last),
        [] => false,
    }
}

/// `clientSecret` as `CLIENT_SECRET`.
pub(super) fn in_words(name: &str) -> String {
    let mut upper = String::with_capacity(name.len() + 4);
    let mut was_small = false;
    for c in name.chars() {
        if was_small && c.is_uppercase() {
            upper.push('_');
        }
        was_small = c.is_lowercase();
        upper.extend(c.to_uppercase());
    }
    upper
}

pub(super) fn words(name: &str) -> Vec<&str> {
    // `$dbpass`, `@password`
    name.trim_start_matches(['$', '@']).split(['_', '-', '.']).collect()
}

/// Words in a name that say its value is none.
pub(super) fn is_open(words: &[&str]) -> bool {
    words.contains(&"PUBLIC")
        || words.last().is_some_and(|last| ["PATH", "FILE", "URL", "ID"].contains(last))
}
