//! Files that are nothing but a key.

use std::path::Path;

use crate::hide::{self, PRIVATE_KEYS};

const BY_NAME: [&str; 7] =
    ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "id_ed25519_sk", "id_ecdsa_sk", ".pgpass"];

/// Whether a file is a private key: by its name alone, or by a name that
/// certificates and slides have too and what is in it.
pub(crate) fn is_one(name: &Path, file: &Path) -> bool {
    // `secrets/db_password`, as Docker reads them, is one word.
    let is_in_secrets = name.parent().is_some_and(|folder| folder.ends_with("secrets"));
    if is_called_one(name) {
        return true;
    }
    let name = name.file_name().unwrap_or_default().to_string_lossy().to_lowercase();
    let (stem, end) = name.rsplit_once('.').unwrap_or((&name, ""));
    match end {
        "pem" | "key" | "p8" | "pk8" | "agekey" | "asc" => holds_one(file, end == "key"),
        "" | "txt" | "token" | "password" if is_in_secrets => {
            hide::text(file).is_some_and(|text| text.split_whitespace().count() == 1)
        }
        "" | "txt" => {
            let is_called =
                stem.starts_with("id_") || ["key", "keys"].iter().any(|w| stem.ends_with(w));
            is_called && holds_one(file, false)
        }
        _ => false,
    }
}

/// Whether its name alone says so.
pub(crate) fn is_called_one(name: &Path) -> bool {
    let name = name.file_name().unwrap_or_default().to_string_lossy().to_lowercase();
    let (_, end) = name.rsplit_once('.').unwrap_or(("", ""));
    BY_NAME.contains(&&*name) || ["p12", "pfx", "jks", "keystore", "kdbx", "ppk"].contains(&end)
}

fn holds_one(file: &Path, may_be_a_word: bool) -> bool {
    let Some(text) = hide::text(file) else {
        // The same key without its letters. Slides end in `.key` too, and are
        // never this small.
        return file.metadata().is_ok_and(|meta| (32..=4096).contains(&meta.len()));
    };
    // The `master.key` of a Rails project is one word.
    let word = text.trim();
    let is_word = (16..=256).contains(&word.len()) && !word.contains(char::is_whitespace);
    let has_one = PRIVATE_KEYS.iter().any(|head| text.contains(head));
    has_one || text.contains("AGE-SECRET-KEY-") || (may_be_a_word && is_word)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_private_key_is_told_from_what_is_called_like_one() {
        let folder = tempfile::tempdir().unwrap();
        let pem = "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----\n";
        let cert = "-----BEGIN CERTIFICATE-----\nabc\n";
        let der = [0x30, 0x82, 0xff].repeat(40);
        let slides = [0x50, 0x4b, 0xff].repeat(4000);
        for (name, bytes, expected) in [
            ("id_rsa", b"" as &[u8], true),
            ("server.pem", pem.as_bytes(), true),
            ("ca.pem", cert.as_bytes(), false),
            ("DEPLOY.KEY", pem.as_bytes(), true),
            ("master.key", b"0123456789abcdef0123456789abcdef\n", true),
            ("sign.p8", &der, true),
            ("ann.asc", b"-----BEGIN PGP PRIVATE KEY BLOCK-----\n", true),
            ("ann-public.asc", b"-----BEGIN PGP PUBLIC KEY BLOCK-----\n", false),
            ("talk.key", &slides, false),
            ("release.jks", b"", true),
            ("deploy_key", pem.as_bytes(), true),
            ("id_work", pem.as_bytes(), true),
            ("deploy_key.pub", b"ssh-ed25519 AAAA\n", false),
            ("monkey", b"see no evil\n", false),
            ("keys.txt", b"# created\nAGE-SECRET-KEY-1ABC\n", true),
            ("notes.md", pem.as_bytes(), false),
            ("secrets/db_password", b"hunter2\n", true),
            ("secrets/README", b"One file for each.\n", false),
            ("data/db_password", b"hunter2\n", false),
        ] {
            let path = folder.path().join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, bytes).unwrap();
            assert_eq!(is_one(Path::new(name), &path), expected, "{name}");
        }
    }
}
