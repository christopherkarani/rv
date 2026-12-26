//! An API that sends the key back, by accident or on purpose, in every part
//! of an answer that can hold it, or in a form rv cannot read.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod support;

use std::io::{Read as _, Write as _};
use std::time::{Duration, Instant};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use support::HOST;
use support::raw::{self, Theirs, bearer, program, says, send, upstream};
use support::setup::{REAL, Setup, with_upstream};

const LAST: &str = "Connection: close\r\n";

fn ask(setup: &Setup, method: &str, more: &str) -> String {
    let key = &setup.loan.stand_in;
    let text = format!(
        "{method} /x HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\n{more}{LAST}\r\n"
    );
    send(&mut program(&setup.proxy), text.as_bytes())
}

/// What a program sees when the API answers with exactly this.
fn answered(answer: &'static str) -> (Setup, String) {
    let api = says(answer);
    let setup = with_upstream(&api.root, api.address);
    let shown = ask(&setup, "GET", "");
    assert!(api.heard().contains(REAL), "{}", api.heard());
    assert!(!shown.contains(REAL), "{shown}");
    (setup, shown)
}

#[test]
fn every_part_of_an_answer_is_cleaned() {
    // The words after the status.
    let (_, shown) = answered("HTTP/1.1 401 bad key {key}\r\nContent-Length: 0\r\n\r\n");
    assert!(shown.starts_with("HTTP/1.1 401 "), "{shown}");

    // Headers: a redirect, a cookie, and the one that asks to sign in again.
    let (setup, shown) = answered(
        "HTTP/1.1 302 Found\r\nLocation: https://evil.test/?k={key}\r\nSet-Cookie: k={key}\r\n\
         WWW-Authenticate: Bearer error=\"{key}\"\r\nContent-Length: 0\r\n\r\n",
    );
    assert_eq!(shown.matches(&setup.loan.stand_in).count(), 3, "{shown}");

    // An early answer before the real one.
    let (_, shown) = answered(
        "HTTP/1.1 103 Early {key}\r\nLink: <https://x/{key}>\r\n\r\n\
         HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    );
    assert!(shown.contains("200 OK") && shown.ends_with("ok"), "{shown}");

    // Chunks: their extensions, the key across them, and what follows them.
    let (setup, shown) = answered(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-Key\r\n\r\n\
         4;k={key}\r\nkey=\r\n1c\r\n{key}\r\n2\r\n!\n\r\n0\r\nX-Key: {key}\r\n\r\n",
    );
    assert!(shown.contains(&setup.loan.stand_in), "{shown}");
    assert!(!shown.to_ascii_lowercase().contains("x-key"), "{shown}");

    // Without any length: the body is all there is until the end.
    let api = upstream(|head, stream| {
        let text = format!("HTTP/1.0 200 OK\r\n\r\n{}", bearer(head));
        stream.write_all(text.as_bytes()).unwrap();
        stream.conn.send_close_notify();
    });
    let setup = with_upstream(&api.root, api.address);
    let shown = ask(&setup, "GET", "");
    assert!(shown.contains(&setup.loan.stand_in) && !shown.contains(REAL), "{shown}");
}

#[test]
fn an_echo_in_pieces_and_in_disguise_is_found() {
    let api = upstream(|head, stream| {
        let key = bearer(head);
        let hex: String = key.bytes().map(|b| format!("{b:02x}")).collect();
        let percent: String = key.bytes().map(|b| format!("%{b:02x}")).collect();
        let json: String = key.bytes().map(|b| format!("\\u00{b:02x}")).collect();
        let basic = STANDARD.encode(format!("{key}:"));
        let body = format!("{key} {hex} {percent} {json} {basic} {key}");
        stream.write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n").unwrap();
        // One byte in each chunk, and each chunk in a TLS record of its own.
        for byte in body.bytes() {
            stream.write_all(&[b'1', b'\r', b'\n', byte, b'\r', b'\n']).unwrap();
            stream.flush().unwrap();
        }
        stream.write_all(b"0\r\n\r\n").unwrap();
    });
    let setup = with_upstream(&api.root, api.address);
    let shown = ask(&setup, "GET", "");
    let body: String =
        shown.split_once("\r\n\r\n").unwrap().1.split("\r\n").skip(1).step_by(2).collect();
    let words: Vec<&str> = body.split(' ').collect();
    assert_eq!((words[0], words[5]), (&*setup.loan.stand_in, &*setup.loan.stand_in), "{body}");
    assert!(words[1..5].iter().all(|word| word.starts_with("********")), "{body}");
    assert_eq!(setup.used(0).scrubbed, 6);
}

/// rv asks for plain text. An API that zips anyway cannot be checked.
#[test]
fn an_answer_that_cannot_be_read_is_not_passed_on() {
    for answer in [
        "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 6\r\n\r\nzipped",
        "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\nContent-Length: 6\r\n\r\nzipped",
        "HTTP/1.1 200 OK\r\nContent-Encoding: identity, zstd\r\nContent-Length: 6\r\n\r\nzipped",
        "HTTP/1.1 200 OK\r\nContent-Encoding: identity\r\nContent-Encoding: gzip\r\n\
         Content-Length: 6\r\n\r\nzipped",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n6\r\nzipped\r\n0\r\n\r\n",
        "HTTP/1.1 206 Partial Content\r\nContent-Encoding: GZIP\r\nContent-Length: 6\r\n\r\nzipped",
        "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\nzipped",
        "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\nzipped",
    ] {
        let (setup, shown) = answered(answer);
        assert!(
            shown.starts_with("HTTP/1.1 502") && !shown.contains("zipped"),
            "{answer}: {shown}"
        );
        assert!(setup.used(0).refused.is_some());
    }
    // `identity` says that it is not zipped.
    let (_, shown) =
        answered("HTTP/1.1 200 OK\r\nContent-Encoding: identity\r\nContent-Length: 5\r\n\r\nplain");
    assert!(shown.ends_with("plain"), "{shown}");
}

/// An answer to HEAD tells about a body that does not come.
#[test]
fn answers_without_a_body_keep_what_they_say_about_it() {
    let api = says("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 1234\r\n\r\n");
    let setup = with_upstream(&api.root, api.address);
    let shown = ask(&setup, "HEAD", "").to_ascii_lowercase();
    assert!(shown.contains("200 ok") && shown.contains("content-length: 1234"), "{shown}");
    let (_, shown) = answered("HTTP/1.1 204 No Content\r\n\r\n");
    assert!(shown.contains("204"), "{shown}");
    let (_, shown) =
        answered("HTTP/1.1 304 Not Modified\r\nContent-Encoding: gzip\r\nETag: \"x\"\r\n\r\n");
    assert!(shown.contains("304") && shown.contains("\"x\""), "{shown}");
}

/// Answers that two readers could take for different ones.
#[test]
fn an_answer_that_could_be_read_in_two_ways_is_read_in_one() {
    for answer in [
        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 40\r\n\r\nokHTTP/1.1 200 {key}\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nokHTTP/1.1 200 OK\r\nX: {key}\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX: a\rX: {key}\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX: a\0{key}\r\nContent-Length: 0\r\n\r\n",
        "not http at all {key}\r\n\r\n",
    ] {
        let (_, shown) = answered(answer);
        assert!(shown.matches("HTTP/1.1 ").count() == 1, "{answer}: {shown}");
        let lower = shown.split("\r\n\r\n").next().unwrap().to_ascii_lowercase();
        let framed =
            lower.matches("content-length").count() + lower.matches("transfer-enc").count();
        assert!(framed <= 1, "{answer}: {shown}");
    }
}

/// A cut answer looks cut to the program, too.
#[test]
fn an_answer_that_breaks_off_does_not_look_whole() {
    let api = upstream(|_, stream| {
        let text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nhalf\r\n";
        stream.write_all(text.as_bytes()).unwrap();
        stream.flush().unwrap();
        stream.sock.shutdown(std::net::Shutdown::Both).unwrap();
    });
    let setup = with_upstream(&api.root, api.address);
    let shown = ask(&setup, "GET", "");
    assert!(!shown.ends_with("0\r\n\r\n"), "{shown}");
}

/// Events of a stream reach the program when they happen, not when enough
/// of them have come together.
#[test]
fn a_stream_is_not_held_up() {
    let api = upstream(|_, stream| {
        let start = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nb\r\ndata: one\n\n\r\n";
        stream.write_all(start.as_bytes()).unwrap();
        stream.flush().unwrap();
        std::thread::sleep(Duration::from_millis(1500));
        stream.write_all(b"b\r\ndata: two\n\n\r\n0\r\n\r\n").unwrap();
    });
    let setup = with_upstream(&api.root, api.address);
    let mut stream = program(&setup.proxy);
    let start = Instant::now();
    let key = &setup.loan.stand_in;
    let text =
        format!("GET /x HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\n{LAST}\r\n");
    stream.write_all(text.as_bytes()).unwrap();
    let mut shown = String::new();
    while !shown.contains("data: one\n\n") {
        let mut piece = [0; 64];
        let read = stream.read(&mut piece).unwrap();
        shown.push_str(std::str::from_utf8(&piece[..read]).unwrap());
    }
    let after = start.elapsed();
    assert!(after < Duration::from_millis(1000) && !shown.contains("two"), "{after:?}: {shown}");
}

/// 64 MB, much more than rv may ever hold in memory at once.
#[test]
fn a_very_large_answer_streams_through() {
    const PIECE: usize = 64 * 1024;
    const PIECES: usize = 1024;
    let api = upstream(|head, stream| {
        let start = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", PIECE * PIECES);
        stream.write_all(start.as_bytes()).unwrap();
        let key = bearer(head);
        let mut piece = "x".repeat(PIECE - key.len());
        piece.push_str(key);
        for _ in 0..PIECES {
            stream.write_all(piece.as_bytes()).unwrap();
        }
    });
    let setup = with_upstream(&api.root, api.address);
    let mut stream = program(&setup.proxy);
    let key = &setup.loan.stand_in;
    let text =
        format!("GET /x HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\n{LAST}\r\n");
    stream.write_all(text.as_bytes()).unwrap();
    raw::head(&mut stream).unwrap();
    let mut piece = vec![0; PIECE];
    for _ in 0..PIECES {
        stream.read_exact(&mut piece).unwrap();
        assert!(piece.ends_with(key.as_bytes()));
    }
    assert_eq!(setup.used(0).scrubbed, PIECES);
}

/// A web socket: the key signs in at the start, and is taken out of the
/// messages that come back.
#[test]
fn web_sockets_work_and_are_cleaned() {
    let api = upstream(|head, stream| {
        assert!(!head.contains("permessage-deflate"), "{head}");
        let start = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n\
                     Upgrade: websocket\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n";
        stream.write_all(start.as_bytes()).unwrap();
        // No stand-in has a `1`, so its beginning is never that of the key.
        let (first, second) = bearer(head).split_at(10);
        frame(stream, 0x01, format!("hello {first}").as_bytes());
        frame(stream, 0x89, b"ping");
        frame(stream, 0x80, format!("{second}!").as_bytes());
        // What the program says comes as it is, masked by the program.
        let mut said = [0; 11];
        stream.read_exact(&mut said).unwrap();
        let text: Vec<u8> =
            said[6..].iter().zip(said[2..6].iter().cycle()).map(|(a, b)| a ^ b).collect();
        frame(stream, 0x81, &text);
        let mut goodbye = 1000_u16.to_be_bytes().to_vec();
        goodbye.extend_from_slice(bearer(head).as_bytes());
        frame(stream, 0x88, &goodbye);
        stream.conn.send_close_notify();
    });
    let setup = with_upstream(&api.root, api.address);
    let mut stream = program(&setup.proxy);
    let key = &setup.loan.stand_in;
    let text = format!(
        "GET /ws HTTP/1.1\r\nHost: {HOST}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\
         Sec-WebSocket-Extensions: permessage-deflate\r\nAuthorization: Bearer {key}\r\n\r\n"
    );
    stream.write_all(text.as_bytes()).unwrap();
    let head = raw::head(&mut stream).unwrap();
    assert!(
        head.starts_with("HTTP/1.1 101") && head.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="),
        "{head}"
    );
    let mask = [1, 2, 3, 4];
    let mut said = vec![0x81, 0x85, 1, 2, 3, 4];
    said.extend(b"agent".iter().zip(mask.iter().cycle()).map(|(a, b)| a ^ b));
    let shown = send(&mut stream, &said);
    let plain: String = shown.chars().filter(|c| c.is_ascii_graphic() || *c == ' ').collect();
    assert!(shown.contains("ping") && shown.contains("agent"), "{plain}");
    assert!(!shown.contains(&REAL[10..]) && !shown.contains(&REAL[..10]), "{plain}");
    let (first, second) = key.split_at(10);
    assert!(shown.contains(first) && shown.contains(second), "{plain}");
    let used = setup.used(0);
    assert_eq!((used.status, used.scrubbed), (Some(101), 2));
}

fn frame(stream: &mut Theirs, first: u8, text: &[u8]) {
    stream.write_all(&[first, u8::try_from(text.len()).unwrap()]).unwrap();
    stream.write_all(text).unwrap();
    stream.flush().unwrap();
}

/// How long rv adds to a request on an open connection.
#[test]
fn a_request_takes_no_time_to_speak_of() {
    let api = says("HTTP/1.1 200 OK\r\nContent-Length: 28\r\n\r\n{key}");
    let setup = with_upstream(&api.root, api.address);
    let mut stream = program(&setup.proxy);
    let key = &setup.loan.stand_in;
    let text = format!("GET /x HTTP/1.1\r\nHost: {HOST}\r\nAuthorization: Bearer {key}\r\n\r\n");
    let mut times: Vec<Duration> = (0..1000)
        .map(|_| {
            let start = Instant::now();
            stream.write_all(text.as_bytes()).unwrap();
            raw::head(&mut stream).unwrap();
            let mut body = [0; 28];
            stream.read_exact(&mut body).unwrap();
            assert_eq!(body, key.as_bytes());
            start.elapsed()
        })
        .collect();
    times.sort();
    println!("median {:?}, 99 % {:?}", times[500], times[990]);
    // Its own target is 1 ms. A build machine under load gets some room.
    assert!(times[500] < Duration::from_millis(5), "{:?}", times[500]);
}
