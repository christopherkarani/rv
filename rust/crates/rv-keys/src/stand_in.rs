//! What a program sees instead of a key.

use rv_core::{Error, Result};

use crate::KeyKind;

/// The shortest value rv lends. Below this, scrubbing would hit ordinary text.
pub const SHORTEST_VALUE: usize = 12;

/// The longest beginning a stand-in shares with its key.
const LONGEST_BEGINNING: usize = 12;

const SMALL: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
const LARGE: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

pub(crate) fn for_value(kind: KeyKind, value: &str) -> Result<String> {
    match kind {
        KeyKind::Sent => {
            fits(value)?;
            Ok(format!(
                "{}{}",
                beginning(value),
                random(value.len() - beginning(value).len(), SMALL)?
            ))
        }
        KeyKind::AwsSigning => {
            let (id, secret) = value.split_once(':').unwrap_or((value, ""));
            fits(secret)?;
            if !(16..=128).contains(&id.len()) || !id.bytes().all(|b| b.is_ascii_alphanumeric()) {
                return Err(refuse("This is not an AWS access key id. It looks like AKIA…"));
            }
            // AKIA, ASIA: what sort of id it is, which programs do check.
            let sort = id.get(..4).unwrap_or("AKIA");
            let id = random(id.len() - sort.len(), LARGE)?;
            Ok(format!("{sort}{id}:{}", random(secret.len(), SMALL)?))
        }
    }
}

fn fits(value: &str) -> Result<()> {
    if value.len() < SHORTEST_VALUE {
        return Err(refuse("This is too short for a key. Did all of it get pasted?"));
    }
    if !value.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(refuse(
            "This holds a space, a line break or a letter with an accent. \
             rv can only lend keys that fit in one word.",
        ));
    }
    Ok(())
}

fn refuse(why: &str) -> Error {
    Error::NotHere(why.to_owned())
}

/// `sk_live_`, `ghp_`, `sk-ant-`: the words an issuer puts before the random
/// part. Anything that does not read as such a word is already the secret.
fn beginning(value: &str) -> &str {
    // `abcd-efgh-ijkl-mnop`: four parts of one password, and no word.
    if value.contains('-') && value.split('-').all(|part| part.len() == 4) {
        return "";
    }
    let mut end = 0;
    for (at, _) in value.match_indices(['_', '-']) {
        let word = value.get(end..at).unwrap_or("");
        if at >= LONGEST_BEGINNING || value.len() - at <= SHORTEST_VALUE || !is_word(word) {
            break;
        }
        end = at + 1;
    }
    value.get(..end).unwrap_or("")
}

/// Up to seven small letters, then up to two digits: `live`, `v1`, `api03`.
fn is_word(text: &str) -> bool {
    let letters = text.bytes().take_while(u8::is_ascii_lowercase).count();
    let digits = text.bytes().skip(letters).take_while(u8::is_ascii_digit).count();
    (1..=7).contains(&letters) && digits <= 2 && letters + digits == text.len()
}

fn random(length: usize, letters: &[u8; 32]) -> Result<String> {
    let mut random = vec![0_u8; length];
    getrandom::fill(&mut random).map_err(|_| refuse("This computer gave rv no random numbers."))?;
    let letter = |b: &u8| letters.get(usize::from(b % 32)).copied().unwrap_or(b'A');
    Ok(random.iter().map(|b| char::from(letter(b))).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_looks_like_the_key_and_is_not_it() {
        for (value, beginning) in [
            ("sk_live_51H8abcdefghijklmnop", "sk_live_"),
            ("ghp_0123456789abcdefghij", "ghp_"),
            ("github_pat_11ABCDEFG0123456789", "github_pat_"),
            ("sk-ant-api03-AbCdEfGhIjKlMnOp", "sk-ant-"),
            ("0123456789abcdef", ""),
        ] {
            let one = for_value(KeyKind::Sent, value).unwrap();
            let two = for_value(KeyKind::Sent, value).unwrap();
            assert_eq!(one.len(), value.len());
            assert_ne!(one, value);
            assert_ne!(one, two);
            assert!(one.starts_with(beginning), "{one}");
            let same = one.bytes().zip(value.bytes()).take_while(|(a, b)| a == b).count();
            assert!(same < beginning.len() + 6, "{one}");
        }
    }

    /// Random characters may hold `_` and `-` themselves. They are the secret.
    #[test]
    fn a_random_key_gives_nothing_away() {
        for value in [
            "Zx_8Q-Kp3_9aBcDeFgHiJ",
            "123e4567-e89b-12d3-a456-426614174000",
            "a1B2-c3D4e5F6g7H8",
            "wjtk-vqrk-wvlj-dxle",
        ] {
            assert_eq!(beginning(value), "", "{value}");
        }
    }

    #[test]
    fn what_cannot_be_lent_is_refused() {
        for value in [
            "short",
            "eleven_char",
            "two words here",
            "line\nbreak-0123456789",
            "pässwörd-0123456789",
        ] {
            assert!(for_value(KeyKind::Sent, value).is_err(), "{value}");
        }
    }

    #[test]
    fn an_aws_pair_stays_a_pair() {
        let real = "AKIAIOSFODNN7EXAMPLE:wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY";
        let shown = for_value(KeyKind::AwsSigning, real).unwrap();
        let (id, secret) = shown.split_once(':').unwrap();
        assert!(id.starts_with("AKIA") && id.len() == 20 && secret.len() == 40, "{shown}");
        assert!(!real.contains(id) && !real.contains(secret));
        assert!(for_value(KeyKind::AwsSigning, "wJalrXUtnFEMI/K7MDENG").is_err());
    }
}
