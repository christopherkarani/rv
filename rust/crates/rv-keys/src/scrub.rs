//! Takes real values out of what an API sends back.
//!
//! Some APIs echo a credential: in an error message, a debug page, a signed
//! link. The scrubber replaces the value as the bytes stream past, in every
//! spelling an API is likely to give it: percent codes, JSON and HTML escapes
//! (any mix of them with plain characters), base64 at each of its three
//! alignments, and hex.
//!
//! Every replacement is exactly as long as what it replaces, so lengths
//! announced earlier stay true. A plain value becomes the stand-in. Any other
//! spelling becomes stars, which are legal wherever it stood.
//!
//! The end of a chunk may be the beginning of a value, so some bytes wait for
//! the next one. Which bytes wait never depends on the value: a program can
//! make many APIs repeat a text of its own, and would otherwise learn the key
//! letter by letter from where the chunks end.
//!
//! It is made for accidents. A value that an API compresses, encrypts or cuts
//! in half on request is not found.

use std::sync::Arc;

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD};

use crate::Loan;

/// Shorter encoded runs would hit ordinary text.
const SHORTEST: usize = 8;

/// The characters an escape begins with.
const ESCAPES: [u8; 3] = *b"%\\&";

/// The characters that end a word in JSON, HTML and code.
const BREAKS: [u8; 11] = *b"\"',(){}[]<>";

/// The longest spelling of one character: `\\u002F`.
const WIDEST: usize = 7;

/// Finds values in a stream of chunks.
#[derive(Clone)]
pub struct Scrubber {
    wanted: Arc<Wanted>,
    /// The end of the last chunk, when it could be the start of a value.
    held: Vec<u8>,
    /// How many values were taken out.
    pub found: usize,
}

struct Wanted {
    /// Longest first, so that a value's whole encoding goes, not its middle.
    needles: Vec<Needle>,
    /// By byte: whether a needle can begin with it.
    starts: Vec<bool>,
    /// By byte: every escaped spelling of it.
    spellings: Vec<Vec<Vec<u8>>>,
    /// The longest any value can be, in its longest spelling.
    longest: usize,
    /// Whether a value holds one of [`BREAKS`], which nearly none does.
    unusual: bool,
}

/// One text to look for.
struct Needle {
    text: Vec<u8>,
    /// What a plain match becomes. Stars when there is nothing better.
    becomes: Option<Vec<u8>>,
    /// Hex may be written in either case.
    any_case: bool,
}

/// Whether a needle begins at some place in the text.
#[derive(Debug, PartialEq, Eq)]
enum Fit {
    No,
    /// The text ended before it was clear.
    Cut,
    /// It does, and is this long there.
    Yes(usize),
}

impl std::fmt::Debug for Scrubber {
    /// The needles are the real values.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Scrubber(found {})", self.found)
    }
}

impl Scrubber {
    /// A scrubber for the values of these loans.
    #[must_use]
    pub fn new<'l>(loans: impl IntoIterator<Item = &'l Loan>) -> Self {
        let mut needles = Vec::new();
        for loan in loans {
            for (value, stand_in) in loan.pairs() {
                let becomes = Some(stand_in.into());
                needles.push(Needle { text: value.into(), becomes, any_case: false });
                needles.extend(encodings(value.as_bytes()));
            }
        }
        needles.retain(|needle| needle.text.len() >= SHORTEST);
        needles.sort_by_key(|needle| std::cmp::Reverse(needle.text.len()));

        let mut starts = vec![false; 256];
        let mut spellings = vec![Vec::new(); 256];
        for needle in &needles {
            for (at, byte) in needle.text.iter().enumerate() {
                let mut ways = [*byte, *byte];
                if needle.any_case {
                    ways = [byte.to_ascii_lowercase(), byte.to_ascii_uppercase()];
                }
                for way in ways {
                    if at == 0 {
                        mark(&mut starts, way);
                    }
                    if let Some(known) = spellings.get_mut(usize::from(way))
                        && known.is_empty()
                    {
                        *known = escaped(way);
                    }
                }
            }
        }
        if !needles.is_empty() {
            ESCAPES.iter().for_each(|escape| mark(&mut starts, *escape));
        }
        let longest = needles.first().map_or(0, |needle| needle.text.len() * WIDEST);
        // The first is the value in hex, so look at the plain ones.
        let mut plain = needles.iter().filter(|needle| needle.becomes.is_some());
        let unusual = plain.any(|needle| needle.text.iter().any(|b| BREAKS.contains(b)));
        let wanted = Arc::new(Wanted { needles, starts, spellings, longest, unusual });
        Self { wanted, held: Vec::new(), found: 0 }
    }

    /// The bytes that are safe to pass on, given the next chunk.
    pub fn next(&mut self, chunk: &[u8]) -> Vec<u8> {
        self.held.extend_from_slice(chunk);
        self.clean(false)
    }

    /// The bytes still held when the stream ends.
    pub fn finish(&mut self) -> Vec<u8> {
        self.clean(true)
    }

    /// How many bytes are waiting for the next chunk.
    #[must_use]
    pub fn held(&self) -> usize {
        self.held.len()
    }

    /// Cleans text that is complete, such as a header.
    #[must_use]
    pub fn whole(&mut self, text: &[u8]) -> Vec<u8> {
        let held = std::mem::replace(&mut self.held, text.to_vec());
        let clean = self.clean(true);
        self.held = held;
        clean
    }

    /// Replaces what is found, and takes out all but what has to wait.
    fn clean(&mut self, ended: bool) -> Vec<u8> {
        let wanted = Arc::clone(&self.wanted);
        let waits = if ended { self.held.len() } else { wanted.waits_from(&self.held) };
        let mut at = 0;
        'text: while let Some(byte) = self.held.get(at) {
            if wanted.starts.get(usize::from(*byte)) == Some(&true) {
                for needle in &wanted.needles {
                    match wanted.fit(needle, self.held.get(at..).unwrap_or(&[])) {
                        Fit::Yes(length) => {
                            if let Some(slot) = self.held.get_mut(at..at + length) {
                                needle.replace(slot);
                            }
                            self.found += 1;
                            at += length;
                            continue 'text;
                        }
                        Fit::Cut if at >= waits => break 'text,
                        Fit::Cut | Fit::No => {}
                    }
                }
            }
            at += 1;
        }
        let rest = self.held.split_off(waits);
        std::mem::replace(&mut self.held, rest)
    }
}

fn mark(starts: &mut [bool], byte: u8) {
    if let Some(start) = starts.get_mut(usize::from(byte)) {
        *start = true;
    }
}

impl Needle {
    fn replace(&self, slot: &mut [u8]) {
        match &self.becomes {
            // As long as the value: then it stood there in plain characters.
            Some(stand_in) if stand_in.len() == slot.len() => slot.copy_from_slice(stand_in),
            _ => slot.fill(b'*'),
        }
    }
}

impl Wanted {
    /// Where the last word of the text begins, or its last row of hex pairs.
    /// It has to wait, whether or not it looks like the beginning of a value.
    fn waits_from(&self, text: &[u8]) -> usize {
        let back = |goes_on: &dyn Fn(u8) -> bool| {
            let last = text.iter().rev().take(self.longest);
            text.len() - last.take_while(|byte| goes_on(**byte)).count()
        };
        let word = back(&|b| b.is_ascii_graphic() && (self.unusual || !BREAKS.contains(&b)));
        let pairs = back(&|b| b.is_ascii_hexdigit() || b == b' ' || b == b':');
        // A row of pairs begins with a digit, not with the space before it.
        let row = text.iter().skip(pairs).take_while(|b| !b.is_ascii_hexdigit()).count();
        word.min(pairs + row)
    }

    /// Reads the needle at the start of `text`, one character at a time, each
    /// in whatever spelling it has there.
    fn fit(&self, needle: &Needle, text: &[u8]) -> Fit {
        self.fit_from(needle, 0, text)
    }

    fn fit_from(&self, needle: &Needle, mut done: usize, text: &[u8]) -> Fit {
        let mut at = 0;
        loop {
            let Some(want) = needle.text.get(done) else { return Fit::Yes(at) };
            let Some(got) = text.get(at) else { return Fit::Cut };
            let plain = got == want || (needle.any_case && got.eq_ignore_ascii_case(want));
            done += 1;
            if !ESCAPES.contains(got) {
                if !plain {
                    return Fit::No;
                }
                at += 1;
                continue;
            }
            // An escape, or a `%`, `\` or `&` that is the value's own.
            let rest = text.get(at..).unwrap_or(&[]);
            let mut cut = false;
            let mut ways = Vec::new();
            for spelled in self.spellings.get(usize::from(*want)).into_iter().flatten() {
                match compare(spelled, rest) {
                    Fit::Yes(length) => ways.push(length),
                    Fit::Cut => cut = true,
                    Fit::No => {}
                }
            }
            if plain {
                ways.push(1);
            }
            match (ways.as_slice(), cut) {
                ([], true) => return Fit::Cut,
                ([], false) => return Fit::No,
                ([only], false) => at += only,
                (several, _) => {
                    for length in several {
                        let after = rest.get(*length..).unwrap_or(&[]);
                        match self.fit_from(needle, done, after) {
                            Fit::Yes(more) => return Fit::Yes(at + length + more),
                            Fit::Cut => cut = true,
                            Fit::No => {}
                        }
                    }
                    return if cut { Fit::Cut } else { Fit::No };
                }
            }
        }
    }
}

/// Whether `text` begins with `spelled`, in any case: `%2f` is `%2F`.
fn compare(spelled: &[u8], text: &[u8]) -> Fit {
    let shared = spelled.len().min(text.len());
    let same = spelled.iter().zip(text).all(|(s, t)| s.eq_ignore_ascii_case(t));
    match (same, shared == spelled.len()) {
        (false, _) => Fit::No,
        (true, true) => Fit::Yes(spelled.len()),
        (true, false) => Fit::Cut,
    }
}

/// Every escape for a character, also escaped twice, as in JSON inside JSON.
fn escaped(byte: u8) -> Vec<Vec<u8>> {
    let mut forms = vec![
        format!("%{byte:02X}"),
        format!("%25{byte:02X}"),
        format!("&#{byte};"),
        format!("&#x{byte:X};"),
        format!("&#x{byte:02X};"),
    ];
    for slashes in [r"\", r"\\"] {
        forms.push(format!("{slashes}u00{byte:02X}"));
        forms.push(format!("{slashes}x{byte:02X}"));
    }
    let named = match byte {
        b'&' => Some("amp"),
        b'<' => Some("lt"),
        b'>' => Some("gt"),
        b'"' => Some("quot"),
        b'\'' => Some("apos"),
        _ => None,
    };
    forms.extend(named.map(|name| format!("&{name};")));
    // `\/` and `\"`. Before a letter or a digit a backslash means other things.
    if byte.is_ascii_punctuation() {
        let own = char::from(byte);
        forms.push(format!(r"\{own}"));
        forms.push(if byte == b'\\' { r"\\\\".into() } else { format!(r"\\{own}") });
        forms.push(format!(r"\\\{own}"));
    }
    forms.sort();
    forms.dedup();
    forms.into_iter().map(String::into_bytes).collect()
}

/// The value in base64 and in hex.
fn encodings(value: &[u8]) -> Vec<Needle> {
    let mut forms: Vec<Vec<u8>> = vec![
        // Alone, with its last characters, which belong to nothing else then.
        STANDARD.encode(value).into(),
        URL_SAFE.encode(value).into(),
        STANDARD_NO_PAD.encode(value).into(),
        URL_SAFE_NO_PAD.encode(value).into(),
    ];
    for shift in 0..3_usize {
        let mut padded = vec![0_u8; shift];
        padded.extend_from_slice(value);
        // Inside a longer text the first characters mix with what comes
        // before, the last with what comes after. Only those in between are
        // the value's alone.
        let first = (shift * 8).div_ceil(6);
        let last = padded.len() * 8 / 6;
        for encoded in [STANDARD_NO_PAD.encode(&padded), URL_SAFE_NO_PAD.encode(&padded)] {
            forms.extend(encoded.as_bytes().get(first..last).map(<[u8]>::to_vec));
        }
    }
    forms.sort();
    forms.dedup();
    let hex = ["", " ", ":"].map(|between| {
        let bytes: Vec<String> = value.iter().map(|b| format!("{b:02x}")).collect();
        Needle { text: bytes.join(between).into(), becomes: None, any_case: true }
    });
    let base64 = forms.into_iter().map(|text| Needle { text, becomes: None, any_case: false });
    base64.chain(hex).collect()
}
