//! Echoes of a key in the spellings an API is likely to give it on the way
//! back: percent codes, JSON and HTML escapes, base64 and hex. The cases are
//! those of the Swift rv, and more.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::time::Instant;

use base64::Engine as _;
use base64::engine::general_purpose::{STANDARD, URL_SAFE};
use rv_keys::scrub::Scrubber;
use rv_keys::{Key, KeyKind, Loan, Site, Value};

fn loan(value: &str) -> Loan {
    let key = Key {
        name: "K".into(),
        sites: vec![Site::new("api.key.test")],
        kind: KeyKind::Sent,
        which: None,
    };
    Loan::new(key, Value::new(value.into())).unwrap()
}

fn scrub(loan: &Loan, body: &str) -> String {
    let clean = Scrubber::new([loan]).whole(body.as_bytes());
    assert_eq!(clean.len(), body.len(), "a length announced earlier must stay true: {body}");
    String::from_utf8(clean).unwrap()
}

/// The body in two chunks, cut at every place there is.
fn in_two(loan: &Loan, body: &str) -> impl Iterator<Item = (usize, String)> {
    (0..=body.len()).map(move |split| {
        let mut scrubber = Scrubber::new([loan]);
        let mut clean = scrubber.next(&body.as_bytes()[..split]);
        clean.extend(scrubber.next(&body.as_bytes()[split..]));
        clean.extend(scrubber.finish());
        (split, String::from_utf8(clean).unwrap())
    })
}

/// Stars as long as `text`.
fn stars(text: &str) -> String {
    "*".repeat(text.len())
}

fn hex(text: &str, between: &str, large: bool) -> String {
    let byte = |b: u8| if large { format!("{b:02X}") } else { format!("{b:02x}") };
    text.bytes().map(byte).collect::<Vec<_>>().join(between)
}

#[test]
fn percent_codes() {
    let loan = loan("sk-live/REAL+0123=xyz:ok");
    for spelled in [
        "sk-live%2FREAL%2B0123%3Dxyz%3Aok",
        "sk-live%2fREAL%2b0123%3dxyz%3aok",
        // Some encoders leave `/` alone, some encode twice.
        "sk-live/REAL%2B0123=xyz%3Aok",
        "sk-live%252FREAL%252B0123%253Dxyz%253Aok",
        "%73%6B%2Dlive%2FREAL%2B0123%3Dxyz%3Aok",
    ] {
        assert_eq!(scrub(&loan, &format!("q={spelled}&x=1")), format!("q={}&x=1", stars(spelled)));
    }
    let plain = scrub(&loan, "q=sk-live/REAL+0123=xyz:ok&x=1");
    assert_eq!(plain, format!("q={}&x=1", loan.stand_in));
}

#[test]
fn escapes_in_json_and_html() {
    for (value, spelled) in [
        ("sk-live/REAL-0123456789", r"sk-live\/REAL-0123456789"),
        (r#"a"b\c-0123456789"#, r#"a\"b\\c-0123456789"#),
        ("sk-<live>&0123456789", r"sk-\u003clive\u003e\u00260123456789"),
        ("sk-<live>&0123456789", r"sk-\u003Clive\u003E\u00260123456789"),
        ("sk-<live>&0123456789", "sk-&lt;live&gt;&amp;0123456789"),
        ("sk-'live'\"0123456789", "sk-&#39;live&#x27;&quot;0123456789"),
        // JSON inside JSON.
        (r#"a"b\c-0123456789"#, r#"a\\\"b\\\\c-0123456789"#),
        ("sk-<live>&0123456789", r"sk-\\u003clive\\u003e\\u00260123456789"),
    ] {
        let body = |inside: &str| format!(r#"{{"k":"{inside}"}}"#);
        assert_eq!(scrub(&loan(value), &body(spelled)), body(&stars(spelled)), "{spelled}");
    }
}

/// What the Swift rv scrubs and this one never lends in the first place.
#[test]
fn a_key_is_one_word_of_plain_characters() {
    for value in
        ["pässwörd-0123456789", "key-😀-0123456789", "line\nbreak-0123456789", "a b-0123456789"]
    {
        let key = Key { name: "K".into(), sites: Vec::new(), kind: KeyKind::Sent, which: None };
        let refused = Loan::new(key, Value::new(value.into())).unwrap_err().to_string();
        assert!(!refused.contains(value), "{refused}");
    }
}

#[test]
fn base64_at_every_alignment() {
    let value = "sk-live-REAL-0123456789?>~";
    let loan = loan(value);
    for before in ["", "u:", "user:", "x"] {
        for after in ["", ":", ":x-oauth-basic"] {
            for engine in [&STANDARD, &URL_SAFE] {
                let encoded = engine.encode(format!("{before}{value}{after}"));
                let clean = scrub(&loan, &format!("{{\"auth\":\"Basic {encoded}\"}}"));
                // Only the few characters that also carry a neighbour's bits
                // are left. No eight that are the value's alone stand together.
                for at in 0..=encoded.len() - 8 {
                    let (first, last) = (at * 6 / 8, (at * 6 + 47) / 8);
                    if first >= before.len() && last < before.len() + value.len() {
                        let run = &encoded[at..at + 8];
                        assert!(!clean.contains(run), "{before}{after}: {clean}");
                    }
                }
            }
        }
    }
}

#[test]
fn base64_of_the_value_alone_goes_with_its_tail() {
    let value = "sk-live-REAL-0123456789";
    let encoded = STANDARD.encode(value);
    let clean = scrub(&loan(value), &format!("token={encoded}&next=1"));
    assert_eq!(clean, format!("token={}&next=1", stars(&encoded)));
}

#[test]
fn a_spelling_cut_in_two_is_found() {
    let value = r#"sk-live/REAL+0123"456789"#;
    let loan = loan(value);
    let base64 = STANDARD.encode(value);
    for (spelled, becomes) in [
        ("sk-live%2FREAL%2B0123%22456789", None),
        (r#"sk-live\/REAL+0123\"456789"#, None),
        (value, Some(loan.stand_in.clone())),
        (base64.as_str(), None),
        (hex(value, " ", false).as_str(), None),
        (hex(value, "", true).as_str(), None),
    ] {
        let becomes = becomes.unwrap_or_else(|| stars(spelled));
        for (split, clean) in in_two(&loan, &format!("a={spelled};b={spelled}.")) {
            assert_eq!(clean, format!("a={becomes};b={becomes}."), "{spelled} cut at {split}");
        }
    }
}

#[test]
fn chunks_of_any_size() {
    let value = "sk_live_51H8/AbCdEf+GhIjKl";
    let loan = loan(value);
    let text = format!("before {value} after {value}");
    for size in 1..text.len() {
        let mut scrubber = Scrubber::new([&loan]);
        let mut clean: Vec<u8> =
            text.as_bytes().chunks(size).flat_map(|c| scrubber.next(c)).collect();
        clean.extend(scrubber.finish());
        let clean = String::from_utf8(clean).unwrap();
        assert_eq!(clean, text.replace(value, &loan.stand_in), "chunks of {size}");
        assert_eq!(scrubber.found, 2);
    }
}

/// Amazon's error page repeats the signed request in hex.
#[test]
fn hex_in_one_piece_or_spaced_in_either_case() {
    let value = "real-session-token-0000111122223333";
    let loan = loan(value);
    for between in ["", " ", ":"] {
        for large in [false, true] {
            let encoded = hex(value, between, large);
            let page = |inside: &str| format!("<Bytes>47 45 54 0a {inside} 0a 68</Bytes>");
            assert_eq!(scrub(&loan, &page(&encoded)), page(&stars(&encoded)));
        }
    }
}

#[test]
fn text_without_the_value_is_left_alone() {
    let real = loan("real-session-token-0000111122223333");
    let digest = format!("digest {}", hex("not the token at all, just text", "", false));
    assert_eq!(scrub(&real, &digest), digest);
    let escapes = r#"{"path":"a\/b","pct":"100%","b64":"aGVsbG8=","u":"é","x":"&amp;"}"#;
    assert_eq!(scrub(&loan("sk-live-REAL-0123456789"), escapes), escapes);
}

/// A stream must not wait for bytes that cannot matter. Events end in a line
/// break, JSON in a bracket.
#[test]
fn only_the_last_word_is_held_back() {
    let loan = loan("sk-live-REAL-0123456789");
    let mut scrubber = Scrubber::new([&loan]);
    for event in ["data: {\"delta\":\"hi\"}\n\n", "{\"a\":1}", "line of a log\n"] {
        assert_eq!(scrubber.next(event.as_bytes()), event.as_bytes());
    }
    assert_eq!(scrubber.next(b"then sk-li"), b"then ");
    assert_eq!(scrubber.next(b"ght "), b"sk-light ");
    assert_eq!(scrubber.finish(), b"");
    // A word much longer than any spelling of the key does not pile up.
    let endless = "x".repeat(100_000);
    let passed = scrubber.next(endless.as_bytes()).len();
    assert!(passed > 95_000 && scrubber.held() == endless.len() - passed);
}

/// A program can have its own text repeated by many APIs. If only the right
/// beginning of a key were held back, it could try one letter after another
/// and see from the size of a chunk which one is right.
#[test]
fn what_is_held_back_tells_nothing_about_the_key() {
    let value = "sk-live/REAL+0123=456789~x";
    // Another key of the same length: what a program sees is the same.
    let (loan, other) = (loan(value), loan("ab_CDEF.ghijk0987lmnop+qrs"));
    let base64 = |before: &str| STANDARD.encode(format!("{before}{value}{before}"));
    let spelled = [
        value.to_owned(),
        value.bytes().map(|b| format!("%{b:02X}")).collect(),
        value.bytes().map(|b| format!("\\\\u00{b:02x}")).collect(),
        value.bytes().map(|b| format!("&#x{b:02x};")).collect(),
        base64(""),
        base64("a"),
        base64("ab"),
        URL_SAFE.encode(value),
        hex(value, "", false),
        hex(value, " ", false),
        hex(value, ":", true),
        // A mix that no API writes, but a program can.
        value.bytes().map(|b| format!("%{:02X}{:x} ", (b >> 4) + b'0', b & 15)).collect(),
    ];
    for right in spelled {
        for end in 1..right.len() {
            let text = format!("say {}", &right[..end]);
            let passed = |loan| Scrubber::new([loan]).next(text.as_bytes()).len();
            // A whole value is replaced, and that may show: whoever wrote it
            // knew it already.
            assert_eq!(passed(&loan), passed(&other), "{text}");
        }
    }
}

/// Two keys of one run, one of which begins like the other.
#[test]
fn a_key_that_begins_another_does_not_hide_it() {
    let (short, long) = (loan("0123456789abcdef"), loan("0123456789abcdef-and-more-of-it"));
    let text = "x 0123456789abcdef-and-more-of-it y 0123456789abcdef z";
    let clean = String::from_utf8(Scrubber::new([&short, &long]).whole(text.as_bytes())).unwrap();
    assert_eq!(clean, format!("x {} y {} z", long.stand_in, short.stand_in));
}

/// A lot of what looks like the beginning of a value, over and over.
#[test]
fn a_hostile_answer_does_not_take_forever() {
    for value in
        ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa%%%%%%%%b", "%25%25%25%25%25%25%25%25%25%25"]
    {
        let loan = loan(value);
        for piece in ["a", "%", "%61", "%25", "%2525", "\\", "&#x61;", "%25%36%31"] {
            let start = Instant::now();
            let mut scrubber = Scrubber::new([&loan]);
            let body = piece.repeat(60_000 / piece.len());
            for chunk in body.as_bytes().chunks(16 * 1024) {
                let _ = scrubber.next(chunk);
            }
            let _ = scrubber.finish();
            println!("60 KB of {piece}: {:?}", start.elapsed());
            assert!(start.elapsed().as_secs() < 30, "{piece}: {:?}", start.elapsed());
        }
    }
}
