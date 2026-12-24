//! Keys known by their look: a known start, or nothing but random letters.

use super::PLACEHOLDER;

/// Which characters follow a known start.
#[derive(Clone, Copy)]
pub(super) enum Tail {
    /// Letters, digits and these.
    Any(&'static str),
    /// Capital letters and digits.
    Capitals,
}

/// What a real key's tail holds, and a word's does not.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Needs {
    Nothing,
    Digit,
    DigitAndLetter,
    Dot,
}

use Needs::{Digit, DigitAndLetter, Dot, Nothing};
use Tail::{Any, Capitals};

/// How each issuer's keys start, what follows, and the fewest characters of
/// it. `sk-worker-0001` and `npm_config_loglevel` are words, not keys.
pub(super) const KNOWN: &[(&[&str], Tail, usize, Needs)] = &[
    (&["github_pat_"], Any("_"), 30, Nothing),
    (&["ghp_", "gho_", "ghu_", "ghs_", "ghr_"], Any(""), 30, Nothing),
    (&["sk_live_", "sk_test_", "rk_live_", "rk_test_", "whsec_"], Any(""), 16, Nothing),
    (&["sk-"], Any("-_"), 20, DigitAndLetter),
    (&["xoxb-", "xoxp-", "xoxa-", "xoxr-", "xoxs-", "xoxe-", "xapp-"], Any("-"), 10, Digit),
    (
        &[
            "glpat-",
            "glptt-",
            "gldt-",
            "glrt-",
            "glcbt-",
            "glft-",
            "glimt-",
            "glsoat-",
            "GR1348941",
        ],
        Any("-_"),
        20,
        Nothing,
    ),
    (&["AKIA", "ASIA"], Capitals, 16, Nothing),
    (&["AIza"], Any("-_"), 30, Nothing),
    (&["ya29."], Any("-_."), 30, Nothing),
    (&["dop_v1_", "doo_v1_", "dor_v1_"], Any(""), 40, Nothing),
    (&["hvs.", "hvb.", "hvr."], Any("-_"), 20, Nothing),
    (&["fo1_"], Any("-_"), 30, Nothing),
    (&["sbp_", "napi_", "nfp_"], Any(""), 30, Nothing),
    (&["pscale_tkn_", "pscale_pw_", "pscale_oauth_"], Any("-_."), 30, Nothing),
    (&["rnd_"], Any(""), 25, Nothing),
    (&["tskey-"], Any("-"), 20, Nothing),
    (&["dckr_pat_", "dckr_oat_"], Any("-_"), 20, Nothing),
    (&["pul-"], Any(""), 32, Nothing),
    (&["ops_"], Any("-_."), 40, Nothing),
    (&["hf_", "r8_"], Any(""), 30, Nothing),
    (&["gsk_", "pplx-", "xai-"], Any(""), 40, Nothing),
    (&["lsv2_pt_", "lsv2_sk_"], Any("_"), 30, Nothing),
    (&["SG."], Any("-_."), 60, Nothing),
    (&["shpat_", "shpss_", "shpca_", "shppa_", "lin_api_", "lin_oauth_"], Any(""), 32, Nothing),
    (&["ntn_", "phx_"], Any(""), 40, Nothing),
    (&["secret_"], Any(""), 40, Digit),
    (&["PMAK-"], Any("-"), 50, Nothing),
    (&["dapi"], Any(""), 32, Digit),
    (&["sntrys_", "sntryu_"], Any("_=+/"), 40, Nothing),
    (&["glc_", "glsa_"], Any("_=+/"), 30, Nothing),
    (&["figd_"], Any("-_"), 30, Nothing),
    (&["sq0atp-", "sq0csp-"], Any("-_"), 22, Nothing),
    (&["EAAA"], Any("-_"), 50, Nothing),
    (&["ATATT", "ATCTT"], Any("-_="), 50, Nothing),
    (&["ATBB"], Any(""), 28, Nothing),
    (&["AGE-SECRET-KEY-1"], Capitals, 50, Nothing),
    (&["npm_"], Any(""), 30, Nothing),
    (&["pypi-"], Any("-_"), 50, Nothing),
    // The three parts of a JWT.
    (&["eyJ"], Any("-_."), 30, Dot),
];

/// Hides every known key, wherever it sits: in quotes, after `=`, `:` or `/`.
pub(super) fn known(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let bytes = text.as_bytes();
    let (mut at, mut copied) = (0, 0);
    while at < bytes.len() {
        let before = at.checked_sub(1).and_then(|i| bytes.get(i));
        let starts = !before.is_some_and(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'));
        let length = if starts { text.get(at..).and_then(key_length) } else { None };
        if let Some(length) = length {
            out.push_str(text.get(copied..at).unwrap_or(""));
            out.push_str(PLACEHOLDER);
            at += length;
            copied = at;
        } else {
            at += 1;
        }
    }
    out + text.get(copied..).unwrap_or("")
}

/// The shortest known key: `xoxb-` and ten more.
pub(super) const SHORTEST: usize = 15;

fn key_length(text: &str) -> Option<usize> {
    // Most words end sooner than any key, and need no look at the list.
    let start = text.as_bytes().get(..SHORTEST)?;
    if !start.iter().all(|b| b.is_ascii_alphanumeric() || b"-_.=+/".contains(b)) {
        return None;
    }
    KNOWN.iter().find_map(|(starts, tail, least, needs)| {
        let start = starts.iter().find(|start| text.starts_with(**start))?;
        let allows = |c: char| match tail {
            Any(more) => c.is_ascii_alphanumeric() || more.contains(c),
            Capitals => c.is_ascii_uppercase() || c.is_ascii_digit(),
        };
        let rest = text.get(start.len()..)?;
        let tail = rest.get(..rest.find(|c| !allows(c)).unwrap_or(rest.len()))?;
        let has = |what: fn(&char) -> bool| tail.chars().any(|c| what(&c));
        let fits = match needs {
            Nothing => true,
            Digit => has(char::is_ascii_digit),
            DigitAndLetter => has(char::is_ascii_digit) && has(char::is_ascii_alphabetic),
            Dot => tail.contains('.'),
        };
        (tail.len() >= *least && fits).then_some(start.len() + tail.len())
    })
}

/// Hides long random strings: keys of issuers that are not in the list. Only
/// letters and digits in a row are read together, so that paths, package names
/// and UUIDs stay readable.
pub(super) fn random(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while !rest.is_empty() {
        let run = rest.find(|c: char| !c.is_ascii_alphanumeric()).unwrap_or(rest.len());
        let (run, after) = rest.split_at(run);
        out.push_str(if looks_like_key(run.as_bytes()) { PLACEHOLDER } else { run });
        let gap = after.find(|c: char| c.is_ascii_alphanumeric()).unwrap_or(after.len());
        let (gap, after) = after.split_at(gap);
        out.push_str(gap);
        rest = after;
    }
    out
}

/// Whether letters and digits in a row are a random key, not a word, a hash or
/// a version.
fn looks_like_key(run: &[u8]) -> bool {
    let has = |what: fn(&u8) -> bool| run.iter().any(what);
    if run.len() < 20 || !has(u8::is_ascii_digit) {
        return false;
    }
    if run.iter().all(u8::is_ascii_hexdigit) {
        // 40 is a Git commit and 64 a SHA-256.
        return run.len() >= 32 && !matches!(run.len(), 40 | 64) && has(u8::is_ascii_alphabetic);
    }
    has(u8::is_ascii_uppercase) && has(u8::is_ascii_lowercase) && is_varied(run) && !is_words(run)
}

/// About as varied as random letters of this length are. There are only 62
/// different ones, so past 128 letters nothing gets more varied.
#[allow(clippy::cast_precision_loss, reason = "lengths of words")]
fn is_varied(run: &[u8]) -> bool {
    let length = run.len() as f64;
    let mut counts = [0_usize; 256];
    for byte in run {
        if let Some(count) = counts.get_mut(usize::from(*byte)) {
            *count += 1;
        }
    }
    let shares = counts.iter().filter(|count| **count > 0).map(|count| *count as f64 / length);
    let bits: f64 = shares.map(|share| -share * share.log2()).sum();
    bits >= 0.72 * length.min(128.0).log2()
}

/// Whether more than half of it reads like words, as in
/// `ServiceRuntimeAnalyticsTests2`.
fn is_words(run: &[u8]) -> bool {
    let mut covered = 0;
    let mut rest = run;
    while let [first, after @ ..] = rest {
        let capital = usize::from(first.is_ascii_uppercase());
        let small = rest.iter().skip(capital).take_while(|b| b.is_ascii_lowercase()).count();
        match rest.split_at_checked(capital + small) {
            Some((word, next)) if small >= 3 && reads_like_word(word) => {
                covered += word.len();
                rest = next;
            }
            _ => rest = after,
        }
    }
    covered * 100 >= run.len() * 55
}

/// A vowel somewhere, and never four consonants in a row.
fn reads_like_word(word: &[u8]) -> bool {
    let is_vowel = |b: &u8| b"aeiouy".contains(&b.to_ascii_lowercase());
    word.iter().any(is_vowel) && word.split(is_vowel).all(|consonants| consonants.len() < 4)
}
