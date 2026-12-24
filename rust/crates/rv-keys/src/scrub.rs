//! Takes real values out of what an API sends back.
//!
//! Some APIs echo a credential: in an error message, a debug page, a signed
//! link. The scrubber replaces the value, and the ways it is commonly
//! encoded, as the bytes stream past. Every replacement is exactly as long as
//! what it replaces, so lengths announced earlier stay true.
//!
//! The Swift rv's `SecretGatewayScrubber.swift` also handles mixed percent
//! and JSON escapes; its tests are the acceptance list (LANES.md, lane C).

use aho_corasick::{AhoCorasick, MatchKind};
use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD_NO_PAD, URL_SAFE_NO_PAD};

use crate::Loan;

/// Shorter encoded runs would hit ordinary text.
const SHORTEST: usize = 8;

/// Finds values in a stream of chunks.
#[derive(Debug, Clone)]
pub struct Scrubber {
    finder: Option<AhoCorasick>,
    wanted: Vec<Vec<u8>>,
    replacements: Vec<Vec<u8>>,
    /// The end of the last chunk, when it could be the start of a value.
    held: Vec<u8>,
    /// How many values were taken out.
    pub found: usize,
}

impl Scrubber {
    /// A scrubber for the values of these loans.
    #[must_use]
    pub fn new<'l>(loans: impl IntoIterator<Item = &'l Loan>) -> Self {
        let mut pairs: Vec<(Vec<u8>, Vec<u8>)> = Vec::new();
        for loan in loans {
            let value = loan.value.expose();
            pairs.push((value.into(), loan.stand_in.clone().into()));
            for form in encodings(value.as_bytes()) {
                let stars = vec![b'*'; form.len()];
                pairs.push((form, stars));
            }
        }
        pairs.retain(|(form, _)| form.len() >= SHORTEST);
        let (wanted, replacements): (Vec<_>, Vec<_>) = pairs.into_iter().unzip();
        // Building fails only past millions of patterns; a run has a handful.
        let finder =
            AhoCorasick::builder().match_kind(MatchKind::LeftmostLongest).build(&wanted).ok();
        Self { finder, wanted, replacements, held: Vec::new(), found: 0 }
    }

    /// The bytes that are safe to pass on, given the next chunk.
    pub fn next(&mut self, chunk: &[u8]) -> Vec<u8> {
        self.held.extend_from_slice(chunk);
        let mut ready = std::mem::take(&mut self.held);
        self.clean(&mut ready);
        let keep = self.start_of_a_value(&ready);
        self.held = ready.split_off(ready.len() - keep);
        ready
    }

    /// The bytes still held when the stream ends.
    pub fn finish(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.held)
    }

    /// How many bytes are waiting for the next chunk.
    #[must_use]
    pub fn held(&self) -> usize {
        self.held.len()
    }

    /// Cleans text that is complete, such as a header.
    #[must_use]
    pub fn whole(&mut self, text: &[u8]) -> Vec<u8> {
        let mut text = text.to_vec();
        self.clean(&mut text);
        text
    }

    fn clean(&mut self, text: &mut [u8]) {
        let Some(finder) = &self.finder else { return };
        let matches: Vec<_> = finder.find_iter(&*text).collect();
        for found in matches {
            let with = self.replacements.get(found.pattern().as_usize());
            if let (Some(slot), Some(with)) = (text.get_mut(found.range()), with) {
                slot.copy_from_slice(with);
                self.found += 1;
            }
        }
    }

    /// How many bytes at the end could be the start of a value. Usually none,
    /// so a streamed answer is not delayed.
    fn start_of_a_value(&self, text: &[u8]) -> usize {
        self.wanted
            .iter()
            .filter_map(|form| {
                let most = text.len().min(form.len() - 1);
                (1..=most).rev().find(|n| {
                    text.len().checked_sub(*n).and_then(|at| text.get(at..)) == form.get(..*n)
                })
            })
            .max()
            .unwrap_or(0)
    }
}

/// The value in base64 (three ways it can sit in a longer text, two
/// alphabets), hex, percent and JSON escapes, where these differ from it.
fn encodings(value: &[u8]) -> Vec<Vec<u8>> {
    let mut forms = Vec::new();
    for shift in 0..3_usize {
        let mut padded = vec![0_u8; shift];
        padded.extend_from_slice(value);
        // The first characters mix with what comes before, the last with
        // what comes after; only those in between are the value's alone.
        let first = (shift * 8).div_ceil(6);
        let last = padded.len() * 8 / 6;
        for encoded in [STANDARD_NO_PAD.encode(&padded), URL_SAFE_NO_PAD.encode(&padded)] {
            forms.extend(encoded.as_bytes().get(first..last).map(<[u8]>::to_vec));
        }
    }
    let hex: String = value.iter().map(|b| format!("{b:02x}")).collect();
    forms.push(hex.to_uppercase().into());
    forms.push(hex.into());
    let percent: String = value
        .iter()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"-_.~".contains(b) {
                char::from(*b).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect();
    forms.push(percent.into());
    forms.push(String::from_utf8_lossy(value).replace('/', "\\/").into());
    forms.sort();
    forms.dedup();
    forms.retain(|form| form != value);
    forms
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Key, KeyKind, Loan, Site, Value};

    const REAL: &str = "sk_live_51H8/AbCdEf+GhIjKl";

    fn loan() -> Loan {
        let key =
            Key { name: "K".into(), sites: vec![Site::new("api.example")], kind: KeyKind::Sent };
        Loan::new(key, Value::new(REAL.into())).unwrap()
    }

    #[test]
    fn a_value_is_found_wherever_the_chunks_are_cut() {
        let loan = loan();
        let text = format!("before {REAL} after {REAL}");
        for size in 1..text.len() {
            let mut scrubber = Scrubber::new([&loan]);
            let mut out = Vec::new();
            for chunk in text.as_bytes().chunks(size) {
                out.extend(scrubber.next(chunk));
            }
            out.extend(scrubber.finish());
            assert_eq!(out.len(), text.len());
            let out = String::from_utf8(out).unwrap();
            assert_eq!(out, text.replace(REAL, &loan.stand_in), "chunks of {size}");
        }
    }

    #[test]
    fn encoded_values_are_found() {
        let loan = loan();
        for prefix in ["", "u", "us", "use", "user:"] {
            let encoded = STANDARD_NO_PAD.encode(format!("{prefix}{REAL}:tail"));
            let out = Scrubber::new([&loan]).whole(encoded.as_bytes());
            let shown = String::from_utf8(out).unwrap();
            let left = STANDARD_NO_PAD.decode(shown.replace('*', "A")).unwrap();
            assert!(!String::from_utf8_lossy(&left).contains(&REAL[3..20]), "{prefix}: {shown}");
        }
    }

    #[test]
    fn ordinary_text_is_not_held_back() {
        let loan = loan();
        let mut scrubber = Scrubber::new([&loan]);
        assert_eq!(scrubber.next(b"data: hello\n\n"), b"data: hello\n\n");
    }
}
