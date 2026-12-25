//! Random words that nothing calls a key.
//!
//! A list of what keys look like never ends. So in a file that Git does not
//! know, every word that chance made counts as one, unless something says that
//! it is a sum, a number for a thing, a place, or a piece of data. When rv
//! is wrong, the box sees another word there, and the file comes home whole.

use std::ops::Range;

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE};

use super::ends_word;
use super::looks::{is_hash, is_mixed, is_random, is_uuid};
use super::names::{in_words, is_key_name, words};

/// Longer ones are pictures and other data.
const LONGEST: usize = 512;
/// How long the lines of a certificate are, at least.
const LINE: usize = 60;

/// Whether a random word is a key, although nothing calls it so. `before` is
/// what stands where its name would, and `last` the word right before it.
pub(super) fn is_a_key(text: &str, place: &Range<usize>, before: &str, last: &str) -> bool {
    let word = text.get(place.clone()).unwrap_or("");
    word.len() <= LONGEST
        && !is_uuid(word)
        && !is_hash(word)
        && !is_a_sum(word)
        && !is_a_place(word)
        && !is_data(word)
        && !is_a_name_in_code(word)
        && !is_an_alphabet(word)
        && !(is_said_to_be_open(before) || is_said_to_be_open(last))
        && !is_one_of_many_lines(text, place)
}

/// Hexadecimal digits, as every checksum and commit is written, also behind a
/// word: `sha512-…`, `sha256:…`, `main-3f2a…`. A key that is written so needs a
/// name, or a word such as `key-` before it.
fn is_a_sum(word: &str) -> bool {
    let is_kind = |kind: &str| {
        ["sha", "md5", "blake", "h1", "crc"].iter().any(|start| {
            kind.get(..start.len()).is_some_and(|kind| kind.eq_ignore_ascii_case(start))
        }) && kind.len() <= 8
    };
    let mut parts = word.split(['-', '_', '.', '/', '@']);
    if word.split_once('-').is_some_and(|(kind, _)| is_kind(kind)) {
        return true;
    }
    let is_named = word.rsplit_once(['-', '_']).is_some_and(|(name, _)| is_key_name(name));
    let hex = |part: &str| {
        // `0x9f86d081884c7d65ULL` and `0x9f86d081884c7d65u128` in code.
        let number = part.strip_prefix("0x").map(|rest| {
            rest.trim_end_matches("u128").trim_end_matches("u64").trim_end_matches(['U', 'L'])
        });
        number.unwrap_or(part).bytes().all(|b| b.is_ascii_hexdigit())
    };
    // What is random in it is all in its hexadecimal parts.
    !is_named && parts.all(|part| part.len() < 16 || hex(part))
}

/// A path, an address or the name of a file: it has parts that a person wrote.
fn is_a_place(word: &str) -> bool {
    let is_written = |part: &str| {
        let small = part.trim_start_matches(|c: char| c.is_ascii_uppercase());
        part.len() >= 3
            && part.len() - small.len() <= 1
            && !small.is_empty()
            && small.bytes().all(|b| b.is_ascii_lowercase())
    };
    let is_end = |end: &str| {
        (1..=5).contains(&end.len())
            && end.starts_with(|c: char| c.is_ascii_lowercase())
            && end.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    };
    ["/", "./", "../", "~", "@", "$", "\\"].iter().any(|start| word.starts_with(start))
        || word.contains(['@', '\\', '%', '*', '|', '^', '!'])
        || word.rsplit_once('.').is_some_and(|(_, end)| is_end(end))
        || (word.contains(['/', '.', '+']) && word.split(['/', '.', '+', '-']).any(is_written))
}

/// The beginnings of pictures, public keys and certificates in base64.
fn is_data(word: &str) -> bool {
    let is_json = word.starts_with("eyJ") && !word.contains('.') && !has_a_key_inside(word);
    is_json
        || ["iVBOR", "R0lGOD", "/9j/", "UklGR", "PHN2Zy", "AAAA", "MII", "AGFzbQ", "d09G"]
            .iter()
            .any(|start| word.starts_with(start))
}

/// Some keys are a piece of JSON in base64, with the random part in it.
fn has_a_key_inside(word: &str) -> bool {
    let whole = word.get(..word.len() / 4 * 4).unwrap_or("");
    let json = STANDARD.decode(whole).or_else(|_| URL_SAFE.decode(whole)).unwrap_or_default();
    let json = String::from_utf8_lossy(&json);
    json.split(ends_word).any(|word| is_mixed(word) || is_random(word))
}

/// Whether a word in code is one of its names: no quote and no note is
/// around it, and it does not stand alone on its line.
pub(super) fn is_a_name(text: &str, place: &Range<usize>) -> bool {
    let word = text.get(place.clone()).unwrap_or("");
    let is_name = !word.starts_with(|c: char| c.is_ascii_digit())
        && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"_.".contains(&b));
    let before = text.get(..place.start).and_then(|text| text.rsplit('\n').next()).unwrap_or("");
    let after = text.get(place.end..).and_then(|text| text.split('\n').next()).unwrap_or("");
    let is_alone = before.trim().is_empty() && after.trim().is_empty();
    let is_in_quotes = ["\"", "'", "`"].iter().any(|quote| before.matches(quote).count() % 2 == 1);
    let is_in_a_note = ["//", "#", "/*", "--"].iter().any(|start| before.contains(start))
        || before.trim_start().starts_with('*');
    is_name && !is_alone && !is_in_quotes && !is_in_a_note
}

/// `"integrity": "…"`, `commit …`, `userId: …`
pub(super) fn is_said_to_be_open(name: &str) -> bool {
    const WORDS: [&str; 38] = [
        "BASE64",
        "BLOB",
        "BUILD",
        "CERT",
        "CERTIFICATE",
        "CHECKSUM",
        "CLASS",
        "CLASSNAME",
        "COMMIT",
        "CURSOR",
        "DATA",
        "DIGEST",
        "ETAG",
        "FILE",
        "FINGERPRINT",
        "GUID",
        "H1",
        "HASH",
        "ID",
        "IDENTIFIER",
        "IDS",
        "IMAGE",
        "INTEGRITY",
        "MD5",
        "NONCE",
        "PATH",
        "PUBLIC",
        "REF",
        "REV",
        "REVISION",
        "SHA",
        "SHA1",
        "SHA256",
        "SHA512",
        "SIGNATURE",
        "SUM",
        "URL",
        "VERSION",
    ];
    // A list of files and their sums.
    let is_a_file = name.contains('/')
        || name.rsplit_once('.').is_some_and(|(_, end)| {
            const ENDS: [&str; 34] = [
                "c", "cc", "cpp", "css", "gif", "go", "h", "html", "ico", "java", "jpg", "js",
                "json", "jsx", "kt", "lock", "map", "md", "php", "png", "py", "rb", "rs", "sh",
                "svg", "swift", "toml", "ts", "tsx", "txt", "wasm", "webp", "woff2", "yml",
            ];
            ENDS.contains(&end)
        });
    let upper = in_words(name);
    let words = words(&upper);
    is_a_file
        || (!is_key_name(name)
            && (words.contains(&"PUBLIC") || words.last().is_some_and(|w| WORDS.contains(w))))
}

/// `ChaCha20Poly1305`, `getGlobToRegExpSource`: most of it is words, each with
/// a large letter at most, with a vowel in it, few numbers, and hardly a `q` or
/// an `x`. Chance makes one like it in 200 words of 24 letters.
fn is_a_name_in_code(word: &str) -> bool {
    let is_small = |c: char| c.is_ascii_lowercase();
    let kind = |b: u8| (b.is_ascii_lowercase(), b.is_ascii_uppercase());
    let is_one = |part: &str| {
        let (mut in_words, mut longest, mut rest) = (0, 0, part);
        while let Some((before, small)) = rest.find(is_small).map(|at| rest.split_at(at)) {
            let length = small.find(|c| !is_small(c)).unwrap_or(small.len());
            let large = usize::from(before.ends_with(|c: char| c.is_ascii_uppercase()));
            let first = before.bytes().next_back().filter(|_| large == 1);
            let mut letters = first.into_iter().chain(small.bytes().take(length));
            let has_vowel = letters.any(|b| b"aeiouy".contains(&b.to_ascii_lowercase()));
            if length >= 2 && length + large >= 3 && has_vowel {
                in_words += length + large;
            }
            longest = longest.max(length);
            rest = small.get(length..).unwrap_or("");
        }
        let numbers = part.split(|c: char| !c.is_ascii_digit()).filter(|n| !n.is_empty()).count();
        let odd = part.bytes().filter(|b| b"jqxz".contains(&b.to_ascii_lowercase())).count();
        let next = part.bytes().skip(1);
        let changes = part.bytes().zip(next).filter(|(one, next)| kind(*one) != kind(*next));
        let share = |count: usize| count * 100 / part.len();
        let (in_words, changes) = (share(in_words), share(changes.count()));
        if numbers > 3 || (odd > 1 && in_words < 85) {
            return false;
        }
        (in_words >= 50 && changes < 58 && longest >= 4) || (in_words >= 60 && changes < 52)
    };
    let mut long = word.split(|c: char| !c.is_ascii_alphanumeric()).filter(|part| part.len() >= 16);
    long.all(is_one)
}

/// `bcDEeFIiJLlmOopQRSWw`: a list of letters.
fn is_an_alphabet(word: &str) -> bool {
    let mut row = 0;
    let mut before = 0;
    word.bytes().map(|b| b.to_ascii_lowercase()).any(|b| {
        row = if b >= before { row + 1 } else { 1 };
        before = b;
        row >= 12
    })
}

/// A line that is nothing but this word, beside a long one of the same kind: a
/// certificate, or a file that somebody packed into a text.
fn is_one_of_many_lines(text: &str, place: &Range<usize>) -> bool {
    let before = text.get(..place.start).unwrap_or("");
    let after = text.get(place.end..).unwrap_or("");
    let bare = |line: &str| {
        line.trim_matches(|c: char| c.is_whitespace() || "\"'`,;+\\=.()".contains(c)).len()
    };
    let own = before.rsplit('\n').next().map_or(0, bare) + after.split('\n').next().map_or(0, bare);
    let is_long = |line: Option<&str>| {
        line.is_some_and(|line| line.len() >= LINE && !line.trim().contains(char::is_whitespace))
    };
    own == 0 && (is_long(before.rsplit('\n').nth(1)) || is_long(after.split('\n').nth(1)))
}

#[cfg(test)]
mod tests {
    use super::*;

    const LONG: &str = "a1B2c3D4e5F6g7H8i9J0k1L2";
    const HEX: &str = "9f86d081884c7d659a2feaa0c55ad015";

    fn is(text: &str, before: &str, last: &str) -> bool {
        let start = text.find("a1B2").or_else(|| text.find("9f86")).unwrap();
        let ends = |c: char| c.is_whitespace() || "\"'`=:,;&?#<>()[]{}".contains(c);
        let from = text.get(..start).unwrap().rfind(ends).map_or(0, |at| at + 1);
        let to = text.get(start..).unwrap().find(ends).map_or(text.len(), |at| start + at);
        is_a_key(text, &(from..to), before, last)
    }

    #[test]
    fn a_name_in_code_is_told_from_chance() {
        for word in [
            "ChaCha20Poly1305",
            "ImageNtHeaders64",
            "getGlobToRegExpSource",
            "NoWayToWaitForSocketError",
            "pbeWithMD2AndDES",
            "throwIfKmsKeyNameIsSet",
            "WerStoreGetSizeOnDisk",
            "NodeJS.NonSharedUint8Array",
            "Ed25519PublicKey",
            "JetCreateTableColumnIndex4W",
            "ResUtilSetExpandSzValue",
        ] {
            assert!(is_a_name_in_code(word), "{word}");
        }
        for word in [
            "wC8aReHogAxGzPJ7Kj4m9AFzCXN5",
            "MtxHsEPrJ7sQTVsbaXpLcOkAWRyd5uVz",
            "acme_8Qv2LmZx4TnRk7Ws9YbH3c",
            "GXEgJVkXlUmawkPwyLzHrY",
        ] {
            assert!(!is_a_name_in_code(word), "{word}");
        }
        assert!(is_an_alphabet("AbcCdDeEFhHKmoPQrtTuUwxXyYz") && !is_an_alphabet(LONG));
    }

    #[test]
    fn a_random_word_is_a_key_unless_something_says_no() {
        for text in [
            LONG.to_owned(),
            format!("acme_{LONG}"),
            format!("pat{LONG}.{HEX}{HEX}"),
            format!("key-{HEX}"),
            format!("{LONG}/{LONG}+x"),
            format!("x {LONG}{LONG}{LONG} y\n{LONG}{LONG}{LONG}"),
        ] {
            assert!(is(&text, "", "") && is(&text, "note", "is"), "{text}");
        }
        for text in [
            HEX.to_owned(),
            format!("0x{HEX}"),
            format!("0x{HEX}ULL"),
            format!("0x{HEX}u128"),
            format!("main-{HEX}"),
            format!("sha512-{LONG}"),
            format!("assets/index-{LONG}.js"),
            format!("dist/{LONG}/{LONG}"),
            format!("foo@{LONG}"),
            format!("MII{LONG}"),
            format!("{LONG}{LONG}{LONG}\n{LONG}{LONG}{LONG}"),
            format!("  \"{LONG}{LONG}{LONG}\" +\n  \"{LONG}{LONG}{LONG}\";\n"),
            format!("{LONG}\n{LONG}{LONG}{LONG}\n"),
        ] {
            assert!(!is(&text, "", ""), "{text}");
        }
        for name in ["integrity", "userId", "publicKey", "commit", "sha256", "src/main.rs", "a.js"]
        {
            assert!(!is(LONG, name, "") && !is(LONG, "", name), "{name}");
        }
    }
}
