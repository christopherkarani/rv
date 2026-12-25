//! What a value looks like, whatever its name.

/// How keys of known services start.
const BEGINNINGS: [&str; 55] = [
    "eyJ",
    "sk-",
    "sk_live_",
    "sk_test_",
    "rk_live_",
    "rk_test_",
    "whsec_",
    "glpat-",
    "gldt-",
    "glrt-",
    "xoxb-",
    "xoxp-",
    "xoxa-",
    "xoxe-",
    "xoxs-",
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
    "ASIA",
    "AIza",
    "ya29.",
    "1//0",
    "GOCSPX-",
    "SG.",
    "ATATT3",
    "shpat_",
    "shpss_",
    "dop_v1_",
    "xkeysib-",
    "lin_api_",
    "figd_",
    "ntn_",
    "gsk_",
    "xai-",
    "pplx-",
    "sbp_",
    "hvs.",
    "tskey-",
    "PMAK-",
    "secret_",
    "sb_secret_",
    "r8_",
    "dapi",
    "sntrys_",
    "glsa_",
    "NRAK-",
    "AGE-SECRET-KEY-1",
];

pub(super) fn starts_like_a_key(value: &str) -> bool {
    value.len() >= 20 && BEGINNINGS.iter().any(|start| value.starts_with(start))
}

/// Whether a value is a key by its looks, whatever its name.
pub(crate) fn is_like_a_key(value: &str) -> bool {
    starts_like_a_key(value) || is_random(value)
}

/// Letters and digits mixed as nobody writes them by hand.
pub(crate) fn is_random(value: &str) -> bool {
    let is_code = |c: char| c.is_ascii_alphanumeric() || "+/=".contains(c);
    !value.starts_with('/')
        && value.split(|c| !is_code(c)).any(|part| {
            let digits = part.chars().filter(char::is_ascii_digit).count();
            part.len() >= 20 && digits >= 3 && part.len() - digits >= 3
        })
}

/// Whether a word in code or notes is the key of a known service. More than
/// its beginning is asked for: `npm_config_user_agent` has one too.
pub(super) fn is_known_key(word: &str) -> bool {
    if !starts_like_a_key(word) || is_example(word) || word.contains('@') {
        return false;
    }
    if word.starts_with("eyJ") {
        return is_web_token(word);
    }
    let is_aws = ["AKIA", "ASIA"].iter().any(|start| word.starts_with(start));
    if is_aws {
        return word.len() == 20
            && word.bytes().all(|b| b.is_ascii_uppercase() || b.is_ascii_digit());
    }
    // A `-` now and then is chance, too.
    is_random(word) || is_mixed(word) || is_mixed(&word.replace(['-', '_'], ""))
}

const EXAMPLE_TOKEN: &str = "eyJzdWIiOiIxMjM0NTY3ODkw";

/// `eyJ….eyJ….…`. Other data in base64 begins the same way, and the examples
/// in the handbooks say next to nothing.
fn is_web_token(word: &str) -> bool {
    let mut parts = word.split('.');
    let (_, about, signed) = (parts.next(), parts.next(), parts.next());
    about.is_some_and(|about| about.len() >= 32 && !about.starts_with(EXAMPLE_TOKEN))
        && signed.is_some_and(|signed| signed.len() >= 20)
}

/// Whether a word is a random one, also when it is shorter than
/// [`is_random`] asks for or has few digits. Its letters change between small,
/// large and digits far more often than those of a name in code do.
pub(super) fn is_mixed(word: &str) -> bool {
    #[derive(PartialEq)]
    enum Letter {
        Small,
        Large,
        Digit,
    }
    word.split(|c: char| !c.is_ascii_alphanumeric()).any(|part| {
        let kind = |b: &u8| match b {
            b'0'..=b'9' => Letter::Digit,
            b'A'..=b'Z' => Letter::Large,
            _ => Letter::Small,
        };
        let bytes = part.as_bytes();
        let has = |wanted: Letter| bytes.iter().any(|b| kind(b) == wanted);
        let changes = bytes.windows(2).filter(|two| {
            two.first().zip(two.last()).is_some_and(|(one, next)| kind(one) != kind(next))
        });
        let share = changes.count() * 100 / bytes.len().max(2).saturating_sub(1);
        let has_digit = has(Letter::Digit);
        match (has(Letter::Small), has(Letter::Large)) {
            (true, true) if has_digit => part.len() >= 16 && share >= 40,
            (true, true) => part.len() >= 20 && share >= 48,
            (false, false) => false,
            _ if part.len() >= 32 && bytes.iter().all(u8::is_ascii_hexdigit) => {
                has_digit && share >= 10
            }
            _ => has_digit && part.len() >= 20 && share >= 25,
        }
    })
}

/// `123e4567-e89b-12d3-a456-426614174000`, as some services hand out.
pub(super) fn is_uuid(word: &str) -> bool {
    let mut lengths = word.split('-').map(str::len);
    word.len() == 36
        && word.bytes().filter(u8::is_ascii_digit).count() >= 3
        && [8, 4, 4, 4, 12].iter().all(|length| lengths.next() == Some(*length))
        && word.bytes().all(|b| b == b'-' || b.is_ascii_hexdigit())
}

/// What is left of a password when a program keeps it: `$2b$12$…`.
pub(super) fn is_hash(word: &str) -> bool {
    const KINDS: [&str; 10] = ["2a", "2b", "2y", "1", "5", "6", "y", "apr1", "argon2id", "argon2i"];
    let kind = word.strip_prefix('$').and_then(|rest| rest.split_once('$'));
    kind.is_some_and(|(kind, rest)| KINDS.contains(&kind) && rest.len() >= 16)
}

/// `AKIAIOSFODNN7EXAMPLE`, `ghp_0123456789…`, `T00000000`: chance gives nobody
/// such a key.
pub(super) fn is_example(word: &str) -> bool {
    const LONG: usize = 8;
    let upper = word.to_ascii_uppercase();
    let (mut same, mut rising, mut before) = (1, 1, 0);
    let is_made_up = upper.bytes().any(|b| {
        // Zeros in base64 are `A`s.
        same = if b == before && b != b'A' { same + 1 } else { 1 };
        rising = if b == before + 1 || (before == b'9' && b == b'0') { rising + 1 } else { 1 };
        before = b;
        same >= LONG || rising >= LONG
    });
    is_made_up
        || upper.contains("EXAMPLE")
        // The web token of every handbook: `{"sub":"1234567890`.
        || word.contains(EXAMPLE_TOKEN)
        || upper.split(['_', '-', '.']).any(|part| {
            ["FAKE", "DUMMY", "PLACEHOLDER", "CHANGEME", "REDACTED", "XXXX"]
                .iter()
                .any(|word| part.starts_with(word))
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_random_word_is_told_from_a_name() {
        for word in [
            "wC8aReHogAxGzPJ7Kj4m9AFzCXN5",
            "MtxHsEPrJ7sQTVsbaXpLcOkAWRyd5uVz",
            "9f86d081884c7d659a2feaa0c55ad015",
            "74560123196e9778dbebfb3018d31eeb",
            "re_8Qv2LmZx4TnRk7Ws9YbH3c",
            "GXEgJVkXlUmawkPwyLzHrY",
        ] {
            assert!(is_mixed(word), "{word}");
        }
        for word in [
            "expectedContentDigestSHA256",
            "ECDHKeyExchangeX963SHA224AndMore",
            "TPM12IDBINDING3FLAGS4WITHMORE",
            "applicationDidFinishLaunching",
            "LimitLoadToSessionType",
            "node_modules_2024_backup_folder",
            "x25519",
        ] {
            assert!(!is_mixed(word), "{word}");
        }
    }

    #[test]
    fn a_key_of_a_known_service_is_told_from_an_example() {
        let long = "a1B2c3D4e5F6g7H8i9J0k1L2";
        for (word, expected) in [
            (format!("ghp_{long}"), true),
            ("AKIAQWERTZUIOPASDF23".to_owned(), true),
            ("AKIAIOSFODNN7EXAMPLE".to_owned(), false),
            ("AKIAQWERTZUIOPASDF23x".to_owned(), false),
            (format!("eyJ{long}.eyJ{long}{long}.{long}"), true),
            (format!("eyJ{long}{long}"), false),
            ("npm_config_user_agent_forTheBuild".to_owned(), false),
            ("ghp_0123456789012345678901".to_owned(), false),
            ("sk_fake_4eC39HqLyjWDarjtT1zdp7dc".to_owned(), false),
            ("sk-ssh-ed25519-cert-v01@openssh.com".to_owned(), false),
        ] {
            assert_eq!(is_known_key(&word), expected, "{word}");
        }
    }
}
