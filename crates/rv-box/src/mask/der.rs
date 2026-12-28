//! Private keys without the lines around them: base64, and nothing says so.
//!
//! A certificate begins with the same letters, `MII`. What tells them apart is
//! what comes first inside.

use std::ops::Range;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;

/// Whether base64 begins as a private key does: a list, and in it first the
/// number of its version. A certificate and a public key have a list there.
pub(super) fn is_a_private_key(word: &str) -> bool {
    /// RSA's own names, for a key that a password locks: PKCS 5 and PKCS 12.
    const LOCKED: [&[u8]; 2] =
        [&[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 5], &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 12]];
    if word.len() < 40 || !word.starts_with('M') {
        return false;
    }
    let Some(bytes) = word.get(..40).and_then(|start| STANDARD.decode(start).ok()) else {
        return false;
    };
    let inside = |bytes: &'_ [u8]| -> Option<usize> {
        let length = bytes.get(1)?;
        (*bytes.first()? == 0x30).then_some(2 + usize::from(length.saturating_sub(0x80).min(4)))
    };
    let Some(rest) = inside(&bytes).and_then(|at| bytes.get(at..)) else { return false };
    match rest {
        [2, 1, 0 | 1 | 3, ..] => true,
        [0x30, _, 6, length, name @ ..] => {
            LOCKED.iter().any(|locked| *length >= 9 && name.starts_with(locked))
        }
        _ => false,
    }
}

/// Where the key ends that begins here: many tools break it into lines, and
/// code puts quotes around each.
pub(super) fn end(text: &str, first: &Range<usize>) -> usize {
    const AROUND: &[char] = &['"', '\'', '`', ',', ';', ')', '+', '\\', ' ', '\t', '\r', '='];
    let mut end = first.end;
    if first.len() > 100 {
        return end;
    }
    while let Some((left, rest)) = text.get(end..).and_then(|rest| rest.split_once('\n')) {
        let line = rest.split('\n').next().unwrap_or("");
        let word = line.trim_matches(AROUND);
        let is_next = left.trim_matches(AROUND).is_empty()
            && (1..=first.len()).contains(&word.len())
            && word.bytes().all(|b| b.is_ascii_alphanumeric() || b"+/".contains(&b));
        if !is_next {
            break;
        }
        end = word.as_ptr() as usize - text.as_ptr() as usize + word.len();
        if word.len() < first.len() {
            break;
        }
    }
    end
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_private_key_is_told_from_a_certificate() {
        let rest = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6";
        for (start, expected) in [
            ("MIIEvQIBADANBgkqhkiG9w0BAQEFAASC", true),     // PKCS 8
            ("MIIEowIBAAKCAQEA", true),                     // RSA
            ("MHcCAQEEI", true),                            // EC
            ("MC4CAQAwBQYDK2VwBCIEI", true),                // Ed25519
            ("MIIFHDBOBgkqhkiG9w0BBQ0wQTApBgkqhkiG", true), // locked
            ("MIIKYQIBAzCCCicGCSqGSIb3DQEHAaCC", true),     // PKCS 12
            ("MIIDXTCCAkWgAwIBAgIJAKL0UG", false),          // a certificate
            ("MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A", false),    // a public key
            ("MIIBCgKCAQEAt", false),                       // the same, without its kind
            ("MEUCIQDf5TqL", false),                        // a signature
            ("MainMenuViewControllerFactoryAndMore", false),
        ] {
            assert_eq!(is_a_private_key(&format!("{start}{rest}")), expected, "{start}");
        }
    }

    #[test]
    fn its_lines_belong_together() {
        let line = "a1B2".repeat(16);
        for (between, last) in [("\n", "==\n"), ("\" +\n  \"", "\";\n")] {
            let key = format!("{line}{between}{line}{between}a1B2");
            let text = format!("key = \"{key}{last}rest");
            let start = text.find(&line).unwrap();
            assert_eq!(text.get(start..end(&text, &(start..start + 64))), Some(&*key));
        }
        assert_eq!(end(&format!("{line} x\n{line}"), &(0..64)), 64);
    }
}
