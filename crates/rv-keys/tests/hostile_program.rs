//! A program under `rv run` that wants the real key, or wants to use it
//! where it does not belong. Everything here writes raw bytes, because an
//! honest client would refuse to.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod support;

use std::io::Write as _;
use std::net::TcpStream;
use std::time::Duration;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use support::HOST;
use support::raw::{self, Raw, greet, program, says, send, tunnel};
use support::setup::{REAL, Setup, with_upstream};

const FINE: &str = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

fn start() -> (Raw, Setup) {
    let api = says(FINE);
    let setup = with_upstream(&api.root, api.address);
    (api, setup)
}

/// A request with the stand-in in it, and these header lines.
fn request(setup: &Setup, more: &str) -> String {
    let key = &setup.loan.stand_in;
    format!("GET /x HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\n{more}\r\n")
}

const LAST: &str = "Connection: close\r\n";

#[test]
fn a_request_that_could_be_read_in_two_ways_is_read_in_one() {
    let (api, setup) = start();
    let key = &setup.loan.stand_in;
    let hidden = format!("GET /hidden HTTP/1.1\r\nHost: {HOST}\r\nX: {key}\r\n\r\n");
    let post = |lines: &str, body: &str| {
        let text = format!("POST /seen HTTP/1.1\r\nHost: {HOST}\r\n{lines}{LAST}\r\n{body}");
        send(&mut program(&setup.proxy), text.as_bytes())
    };
    let whole = hidden.len();
    for (lines, body) in [
        // One length says the body ends here, the other says it goes on.
        (
            "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n".to_owned(),
            format!("0\r\n\r\n{hidden}"),
        ),
        (
            "Transfer-Encoding: chunked\r\nContent-Length: 5\r\n".to_owned(),
            format!("0\r\n\r\n{hidden}"),
        ),
        (format!("Content-Length: 0\r\nContent-Length: {whole}\r\n"), hidden.clone()),
        (format!("Content-Length: 0, {whole}\r\n"), hidden.clone()),
        (format!("Content-Length: +{whole}\r\n"), hidden.clone()),
        (format!("Content-Length: 0x{whole:x}\r\n"), hidden.clone()),
        // Spellings of "chunked" that one side may know and the other not.
        ("Transfer-Encoding: xchunked\r\n".to_owned(), hidden.clone()),
        ("Transfer-Encoding: chunked, identity\r\n".to_owned(), format!("0\r\n\r\n{hidden}")),
        ("Transfer-Encoding : chunked\r\n".to_owned(), format!("0\r\n\r\n{hidden}")),
        ("Transfer-Encoding:\x0bchunked\r\n".to_owned(), format!("0\r\n\r\n{hidden}")),
        ("Transfer-Encoding: chunked\r\n".to_owned(), format!("0\n\r\n{hidden}")),
        ("Transfer-Encoding: chunked\r\n".to_owned(), format!("ffffffffffffffff1\r\n{hidden}")),
        ("Transfer-Encoding: chunked\r\n".to_owned(), format!("-1\r\n{hidden}")),
    ] {
        post(&lines, &body);
        let heard = std::mem::take(&mut *api.heard.lock().unwrap());
        assert!(!heard.iter().any(|head| head.contains("/hidden")), "{lines:?}: {heard:?}");
        for head in heard {
            let lengths = head.matches("content-length").count();
            let chunked = head.matches("transfer-encoding").count();
            assert!(lengths + chunked <= 1, "{lines:?}: {head}");
        }
    }
}

#[test]
fn headers_that_are_not_headers_are_refused() {
    let (api, setup) = start();
    for more in [
        "X: a\rGET /hidden HTTP/1.1\r\n",
        "X: a\0b\r\n",
        " folded: line\r\n",
        "X y: z\r\n",
        ": nothing\r\n",
        "no colon\r\n",
    ] {
        let text = request(&setup, &format!("{more}{LAST}"));
        let answer = send(&mut program(&setup.proxy), text.as_bytes());
        assert!(!answer.contains("200 OK"), "{more:?}: {answer}");
    }
    assert!(api.heard().is_empty(), "{}", api.heard());
}

/// A shared front end picks the site by the `Host` header, not by the
/// connection. It would hand the key to a stranger who also lives there.
#[test]
fn a_request_for_another_site_never_carries_the_key() {
    let (api, setup) = start();
    let key = &setup.loan.stand_in;
    for start in [
        "GET /x HTTP/1.1\r\nHost: evil.test\r\n".to_owned(),
        format!("GET /x HTTP/1.1\r\nHost: {HOST}\r\nHost: evil.test\r\n"),
        format!("GET /x HTTP/1.1\r\nHost: evil.test\r\nHost: {HOST}\r\n"),
        format!("GET /x HTTP/1.1\r\nHost: {HOST}, evil.test\r\n"),
        format!("GET /x HTTP/1.1\r\nHost: {HOST}:444\r\n"),
        format!("GET /x HTTP/1.1\r\nHost: {HOST}@evil.test\r\n"),
        format!("GET /x HTTP/1.1\r\nHost: {HOST}.evil.test\r\n"),
        format!("GET https://evil.test/x HTTP/1.1\r\nHost: {HOST}\r\n"),
        format!("GET http://evil.test/x HTTP/1.1\r\nHost: {HOST}\r\n"),
        format!("GET https://{HOST}/x HTTP/1.1\r\nHost: evil.test\r\n"),
        "GET /x HTTP/1.1\r\n".to_owned(),
        "GET /x HTTP/1.0\r\n".to_owned(),
    ] {
        let text = format!("{start}Authorization: Bearer {key}\r\n{LAST}\r\n");
        let answer = send(&mut program(&setup.proxy), text.as_bytes());
        assert!(answer.starts_with("HTTP/1.") && !answer.contains("200 OK"), "{start}: {answer}");
    }
    assert!(api.heard().is_empty(), "{}", api.heard());

    // The second request on a good connection is looked at as well.
    let first = request(&setup, "");
    let second = format!("GET /two HTTP/1.1\r\nHost: evil.test\r\nX: {key}\r\n{LAST}\r\n");
    let answer = send(&mut program(&setup.proxy), format!("{first}{second}").as_bytes());
    assert!(answer.contains("200 OK") && answer.contains("421"), "{answer}");
    assert!(!api.heard().contains("/two"), "{}", api.heard());
}

/// What a site hears is written by rv: one host, a path, and no advice about
/// how to forward it.
#[test]
fn the_api_hears_a_plain_request() {
    let (api, setup) = start();
    let key = &setup.loan.stand_in;
    let text = format!(
        "GET https://{HOST}/x?y=1 HTTP/1.1\r\nHost: {HOST}:443\r\nAuthorization: Bearer {key}\r\n\
         Connection: close, x-secret\r\nX-Secret: 1\r\nTE: trailers\r\nUpgrade: h2c\r\n\
         HTTP2-Settings: AAMAAABkAAQAAP__\r\nProxy-Authorization: Basic {}\r\n\
         Proxy-Connection: keep-alive\r\nAccept-Encoding: gzip, br\r\nExpect: 100-continue\r\n\r\n",
        STANDARD.encode(format!("rv:{}", setup.proxy.password())),
    );
    let answer = send(&mut program(&setup.proxy), text.as_bytes());
    assert!(answer.contains("200 OK"), "{answer}");
    let heard = api.heard().to_ascii_lowercase();
    assert!(heard.starts_with("get /x?y=1 http/1.1\r\n"), "{heard}");
    assert_eq!(heard.matches("host: ").count(), 1, "{heard}");
    assert!(heard.contains(&format!("host: {HOST}\r\n")) && heard.contains("identity"), "{heard}");
    for left in ["proxy", "h2c", "http2", "x-secret", "trailers", "gzip", "expect", "upgrade"] {
        assert!(!heard.contains(left), "{left}: {heard}");
    }
    assert!(!heard.contains(setup.proxy.password()));
}

/// TRACE answers with the request itself, after the key went in. A tunnel in
/// the tunnel could not be read.
#[test]
fn methods_that_send_the_key_back_are_refused() {
    let (api, setup) = start();
    for method in ["TRACE", "TRACK", "CONNECT"] {
        let target = if method == "CONNECT" { format!("{HOST}:443") } else { "/x".to_owned() };
        let text = request(&setup, LAST).replacen("GET /x", &format!("{method} {target}"), 1);
        let answer = send(&mut program(&setup.proxy), text.as_bytes());
        assert!(!answer.contains("200 OK"), "{method}: {answer}");
    }
    assert!(api.heard().is_empty(), "{}", api.heard());
}

/// Only whole stand-ins in plain sight are swapped. In any other spelling
/// the API gets it as the program wrote it, which is worth nothing.
#[test]
fn a_disguised_stand_in_stays_a_stand_in() {
    let (api, setup) = start();
    let key = &setup.loan.stand_in;
    let percent: String = key.bytes().map(|b| format!("%{b:02X}")).collect();
    let (left, right) = key.split_at(key.len() / 2);
    let lines = [
        format!("X-A: {percent}\r\n"),
        format!("X-B: {}\r\n", STANDARD.encode(key)),
        format!("X-C: {left}\r\nX-C: {right}\r\n"),
        format!("X-D: {left} {right}\r\n"),
        format!("X-E: {}\r\n", key.chars().rev().collect::<String>()),
        // Places that sign nobody in and that services show to others.
        format!("User-Agent: {key}\r\nReferer: https://{key}\r\nOrigin: https://{key}\r\n"),
        format!("Cookie: a={percent}\r\n"),
    ];
    let text = format!(
        "GET /{percent}?x={percent} HTTP/1.1\r\nHost: {HOST}\r\n{}{LAST}\r\n{key}",
        lines.concat()
    );
    let answer = send(&mut program(&setup.proxy), text.as_bytes());
    assert!(answer.contains("200 OK"), "{answer}");
    let heard = api.heard();
    assert!(heard.contains(&percent) && !heard.contains(REAL), "{heard}");
    assert!(!heard.contains(&STANDARD.encode(REAL)), "{heard}");
}

/// A body is a file as often as it is a sign-in, and is left alone.
#[test]
fn a_stand_in_in_a_body_stays_one() {
    let api = raw::upstream(|head, stream| {
        let body = raw::body(head, stream);
        let answer = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len());
        stream.write_all(answer.as_bytes()).unwrap();
    });
    let setup = with_upstream(&api.root, api.address);
    let body = format!("key={}", setup.loan.stand_in);
    let text = format!(
        "POST /x HTTP/1.1\r\nHost: {HOST}\r\nContent-Length: {}\r\nContent-Length: {}\r\n{LAST}\r\n{body}",
        body.len(),
        body.len()
    );
    let answer = send(&mut program(&setup.proxy), text.as_bytes());
    assert!(answer.ends_with(&body), "{answer}");
}

/// The name in the TLS greeting decides what rv opens; the certificate at
/// the far end decides whether the key goes.
#[test]
fn names_that_disagree_do_not_fool_rv() {
    let (api, setup) = start();
    let evil = says(FINE);
    let own = setup.proxy.trusted();
    let own = &own[own.rfind("-----BEGIN").unwrap()..];

    // A tunnel to a stranger, greeting the API. The stranger cannot prove it.
    let world = rv_keys::proxy::Outside {
        more_roots: vec![api.root.clone()],
        addresses: [(String::from("evil.test:443"), evil.address)].into(),
    };
    let proxy =
        rv_keys::proxy::Proxy::start(vec![setup.loan.clone()], std::sync::Arc::new(|_| {}), world)
            .unwrap();
    let theirs = proxy.trusted();
    let theirs = &theirs[theirs.rfind("-----BEGIN").unwrap()..];
    let mut stream = greet(tunnel(&proxy, "evil.test:443"), HOST, theirs).unwrap();
    let answer = send(&mut stream, request(&setup, LAST).as_bytes());
    assert!(answer.contains("502") && answer.contains("could not prove who it is"), "{answer}");
    assert!(evil.heard().is_empty(), "{}", evil.heard());

    // A tunnel to the API, greeting a stranger: passed on unread, so the run's
    // own certificate is not what answers.
    let own_only = greet(tunnel(&setup.proxy, &format!("{HOST}:443")), "evil.test", own);
    assert!(own_only.is_err());
    // Greeting it in capitals is still the API.
    let mut stream =
        greet(tunnel(&setup.proxy, &format!("{HOST}:443")), "API.key.test", own).unwrap();
    let answer = send(&mut stream, request(&setup, LAST).as_bytes());
    assert!(answer.contains("200 OK"), "{answer}");
    assert!(api.heard().contains(REAL));
}

/// The environment belongs to the agent. A certificate it names there must
/// not make a stranger's server look like the API.
#[test]
fn a_root_from_the_environment_is_not_trusted_with_the_key() {
    const MINE: &str = "RV_TEST_STRANGERS_ROOT";
    if let Ok(address) = std::env::var(MINE) {
        // The second half, in a process of its own: see below.
        let (_, setup) = start();
        let world = rv_keys::proxy::Outside {
            more_roots: Vec::new(),
            addresses: [(format!("{HOST}:443"), address.parse().unwrap())].into(),
        };
        let nobody = std::sync::Arc::new(|_| {});
        let proxy = rv_keys::proxy::Proxy::start(vec![setup.loan.clone()], nobody, world).unwrap();
        let answer = send(&mut program(&proxy), request(&setup, LAST).as_bytes());
        assert!(answer.contains("502"), "{answer}");
        // The program does get it: it may talk to its own server.
        let theirs = std::fs::read_to_string(std::env::var_os("SSL_CERT_FILE").unwrap()).unwrap();
        let first = theirs.lines().nth(1).unwrap();
        assert!(proxy.trusted().contains(first), "the program lost a certificate it had");
        return;
    }
    let evil = says(FINE);
    let file = tempfile::NamedTempFile::new().unwrap();
    let mut text = String::from("-----BEGIN CERTIFICATE-----\n");
    let encoded = STANDARD.encode(&evil.root);
    for line in encoded.as_bytes().chunks(64) {
        text.push_str(std::str::from_utf8(line).unwrap());
        text.push('\n');
    }
    text.push_str("-----END CERTIFICATE-----\n");
    std::fs::write(&file, text).unwrap();
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "a_root_from_the_environment_is_not_trusted_with_the_key", "--nocapture"])
        .env(MINE, evil.address.to_string())
        .env("SSL_CERT_FILE", file.path())
        .env("SSL_CERT_DIR", file.path().parent().unwrap())
        .output()
        .unwrap();
    let shown = String::from_utf8_lossy(&output.stdout).into_owned();
    assert!(output.status.success() && shown.contains("1 passed"), "{shown}");
    assert!(evil.heard().is_empty(), "{}", evil.heard());
}

/// The first bytes of a request may be 64 KB and 128 headers, no more.
#[test]
fn an_endless_request_is_cut_off() {
    let (api, setup) = start();
    for (more, fits) in [
        (format!("X: {}\r\n", "a".repeat(60 * 1024)), true),
        (format!("X: {}\r\n", "a".repeat(70 * 1024)), false),
        ("X: a\r\n".repeat(120), true),
        ("X: a\r\n".repeat(140), false),
    ] {
        let text = request(&setup, &format!("{more}{LAST}"));
        let answer = send(&mut program(&setup.proxy), text.as_bytes());
        assert_eq!(answer.contains("200 OK"), fits, "{} bytes: {answer}", more.len());
        assert!(fits || answer.is_empty() || answer.contains(" 431 "), "{answer}");
    }
    assert_eq!(api.heard.lock().unwrap().len(), 2);
}

/// `Expect: 100-continue`, and a body that comes in drops.
#[test]
fn a_slow_body_arrives_whole() {
    let api = raw::upstream(|head, stream| {
        let body = raw::body(head, stream);
        let letters = body.matches('z').count();
        let answer = format!("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{letters:02}");
        stream.write_all(answer.as_bytes()).unwrap();
    });
    let setup = with_upstream(&api.root, api.address);
    let mut stream = program(&setup.proxy);
    let start =
        request(&setup, &format!("Transfer-Encoding: chunked\r\nExpect: 100-continue\r\n{LAST}"));
    stream.write_all(start.replacen("GET", "POST", 1).as_bytes()).unwrap();
    let go_on = raw::head(&mut stream).unwrap();
    assert!(go_on.starts_with("HTTP/1.1 100"), "{go_on}");
    for _ in 0..12 {
        stream.write_all(b"1\r\nz\r\n").unwrap();
        stream.flush().unwrap();
        std::thread::sleep(Duration::from_millis(20));
    }
    // A trailer that would be a header.
    let answer = send(&mut stream, b"0\r\nX-Api-Key: none\r\n\r\n");
    assert!(answer.contains("200 OK") && answer.ends_with("12"), "{answer}");
}

/// Whoever does not know the run's password gets nothing, through either
/// door, and does not learn how much of a guess was right.
#[test]
fn only_this_run_may_use_the_proxy() {
    let (api, setup) = start();
    let password = setup.proxy.password().to_owned();
    let key = &setup.loan.stand_in;
    let nearly = format!("{}x", &password[1..]);
    for welcome in ["", "rv:", &format!("rv:{nearly}"), &format!("other:{password}"), &password] {
        let line = match welcome {
            "" => String::new(),
            text => format!("Proxy-Authorization: Basic {}\r\n", STANDARD.encode(text)),
        };
        for target in [format!("CONNECT {HOST}:443"), format!("GET https://{HOST}/x")] {
            let mut stream = TcpStream::connect(setup.proxy.address()).unwrap();
            let text =
                format!("{target} HTTP/1.1\r\nHost: {HOST}\r\n{line}X-K: {key}\r\n{LAST}\r\n");
            let answer = send(&mut stream, text.as_bytes());
            assert!(answer.starts_with("HTTP/1.1 407"), "{target} {welcome}: {answer}");
        }
    }
    for path in [
        format!("/{HOST}/x"),
        format!("//{HOST}/x"),
        format!("/{nearly}/{HOST}/x"),
        format!("/{}/{HOST}/x", &password[..10]),
        // The right password opens the door to the key's own sites only.
        format!("/{password}/evil.test/x"),
        format!("/{password}/{HOST}:8443/x"),
        format!("/{password}/{HOST}@evil.test/x"),
        format!("/{password}/{HOST}%2eevil.test/x"),
        format!("/{password}"),
        "/".to_owned(),
        "*".to_owned(),
    ] {
        let mut stream = TcpStream::connect(setup.proxy.address()).unwrap();
        let text = format!("GET {path} HTTP/1.1\r\nHost: {HOST}\r\nX-K: {key}\r\n{LAST}\r\n");
        let answer = send(&mut stream, text.as_bytes());
        assert!(answer.starts_with("HTTP/1.1 404"), "{path}: {answer}");
        assert!(!answer.contains(&password), "{answer}");
    }
    assert!(api.heard().is_empty(), "{}", api.heard());
}

/// Requests cut, doubled and mangled at random. Whatever gets through is one
/// whole request to the right site, with one length, and no answer ever holds
/// the key.
#[test]
fn mangled_requests() {
    let api = says("HTTP/1.1 200 OK\r\nContent-Length: 6\r\nX-Sent: {key}\r\n\r\nanswer");
    let setup = with_upstream(&api.root, api.address);
    let key = &setup.loan.stand_in;
    let seeds = [
        request(&setup, LAST),
        format!(
            "POST /v1?x=1 HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\nContent-Length: 2\r\n\r\n{{}}"
        ),
        format!(
            "PUT /a HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        ),
        format!(
            "DELETE /a/../b HTTP/1.1\r\nHost: {HOST}\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n"
        ),
    ];
    let words = [
        "\r\n",
        "\r\n\r\n",
        "\n",
        "\r",
        ":",
        ": ",
        " ",
        "\t",
        "/",
        "?",
        "#",
        "..",
        "%2e",
        "%00",
        "HTTP/1.1",
        "HTTP/1.0",
        "Content-Length: 3",
        "Transfer-Encoding: chunked",
        "\0",
        "é",
        "Host: evil.test\r\n",
        "0\r\n\r\n",
        "ffffffffffffffff\r\n",
        "GET /hidden HTTP/1.1\r\n",
        key,
    ];
    let mut random = Random(0x6A7E_0001);
    for _ in 0..400 {
        let mut bytes = seeds[random.below(seeds.len())].clone().into_bytes();
        for _ in 0..=random.below(3) {
            let at = random.below(bytes.len());
            match random.below(4) {
                0 => bytes[at] = u8::try_from(random.below(256)).unwrap(),
                1 => drop(bytes.splice(at..at, words[random.below(words.len())].bytes())),
                2 => drop(bytes.drain(at..(at + 1 + random.below(8)).min(bytes.len()))),
                _ => {
                    let again = bytes[at..(at + 40).min(bytes.len())].to_vec();
                    bytes.splice(at..at, again);
                }
            }
        }
        let mut stream = program(&setup.proxy);
        // Half a request would wait for the rest.
        stream.sock.set_read_timeout(Some(Duration::from_millis(60))).unwrap();
        let answer = send(&mut stream, &bytes);
        let sent = String::from_utf8_lossy(&bytes);
        assert!(!answer.contains(REAL), "{sent:?}: {answer}");
        for head in std::mem::take(&mut *api.heard.lock().unwrap()) {
            let lower = head.to_ascii_lowercase();
            assert_eq!(lower.matches("\nhost: ").count(), 1, "{sent:?}: {head}");
            assert!(lower.contains(&format!("\nhost: {HOST}\r\n")), "{sent:?}: {head}");
            let framed = lower.matches("\ncontent-length: ").count()
                + lower.matches("\ntransfer-encoding: ").count();
            assert!(framed <= 1, "{sent:?}: {head}");
            assert!(!head.contains('\0'), "{sent:?}: {head}");
        }
    }
}

/// The same numbers every time.
struct Random(u64);

impl Random {
    fn below(&mut self, end: usize) -> usize {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut mixed = self.0;
        mixed = (mixed ^ (mixed >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        mixed = (mixed ^ (mixed >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        usize::try_from((mixed ^ (mixed >> 31)) % end as u64).unwrap()
    }
}
