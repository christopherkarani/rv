//! How the letters of a text are written in its file.
//!
//! Most are UTF-8. An older program may have one byte for each letter, and a
//! file from Windows two. Keys are in those as well.

/// As much of a file as tells whether it may be a text.
pub(crate) const BEGINNING: usize = 8192;

/// Whether these bytes begin as a text does: other data has a zero early on.
pub(crate) fn may_be_text(bytes: &[u8]) -> bool {
    let beginning = bytes.get(..BEGINNING).unwrap_or(bytes);
    [[0xff, 0xfe], [0xfe, 0xff]].iter().any(|mark| bytes.starts_with(mark))
        || !beginning.contains(&0)
}

/// A text, and how to write it again.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Text {
    pub(crate) text: String,
    pub(crate) letters: Letters,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Letters {
    Utf8,
    /// One byte for each. Whichever set of them it is, the first 128 are the
    /// same, and rv changes no others.
    Bytes,
    /// UTF-16, with a mark at the beginning. rv reads it and does not write it.
    Pairs,
}

impl Text {
    /// `None` when these are not the bytes of a text.
    pub(crate) fn of(bytes: Vec<u8>) -> Option<Self> {
        let is_large_first = match bytes.get(..2) {
            Some([0xff, 0xfe]) => Some(false),
            Some([0xfe, 0xff]) => Some(true),
            _ => None,
        };
        if let Some(is_large_first) = is_large_first {
            let pairs = bytes.get(2..)?.chunks_exact(2).map(|two| {
                let two = [two.first().copied().unwrap_or(0), two.last().copied().unwrap_or(0)];
                if is_large_first { u16::from_be_bytes(two) } else { u16::from_le_bytes(two) }
            });
            let text = char::decode_utf16(pairs).collect::<Result<String, _>>().ok()?;
            return Some(Self { text, letters: Letters::Pairs });
        }
        if !may_be_text(&bytes) {
            return None;
        }
        match String::from_utf8(bytes) {
            Ok(text) => Some(Self { text, letters: Letters::Utf8 }),
            Err(why) => {
                let bytes = why.into_bytes();
                let is_text = |b: &u8| *b >= 0x20 || b"\t\n\r\x0c\x1b".contains(b);
                let plain = bytes.iter().filter(|b| b.is_ascii()).count();
                if plain * 2 < bytes.len() || !bytes.iter().all(is_text) {
                    return None;
                }
                let text = bytes.iter().map(|b| char::from(*b)).collect();
                Some(Self { text, letters: Letters::Bytes })
            }
        }
    }
}

impl Letters {
    /// A text as bytes. `None` when it cannot be written this way.
    pub(crate) fn write(self, text: &str) -> Option<Vec<u8>> {
        match self {
            Self::Utf8 => Some(text.as_bytes().to_vec()),
            Self::Bytes => text.chars().map(|c| u8::try_from(u32::from(c)).ok()).collect(),
            Self::Pairs => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_text_is_read_however_it_is_written() {
        let of = |bytes: &[u8]| Text::of(bytes.to_vec());
        for (bytes, text, letters) in [
            ("grün=1\n".as_bytes(), "grün=1\n", Letters::Utf8),
            (b"gr\xfcn=1\r\n", "grün=1\r\n", Letters::Bytes),
            (b"\xff\xfea\0=\0", "a=", Letters::Pairs),
            (b"\xfe\xff\0a\0=", "a=", Letters::Pairs),
        ] {
            assert_eq!(of(bytes), Some(Text { text: text.to_owned(), letters }));
            if letters != Letters::Pairs {
                assert_eq!(letters.write(text).as_deref(), Some(bytes));
            }
        }
        assert_eq!(of(b"\x89PNG\r\n\x1a\n\0\0"), None);
        assert_eq!(of(b"\x1f\x8b\x08\x01\xff"), None);
        assert_eq!(Letters::Bytes.write("€"), None);
    }
}
