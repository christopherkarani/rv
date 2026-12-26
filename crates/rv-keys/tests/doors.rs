//! The other ways a program may come: the plain address on this machine, for
//! programs that do not trust the run's certificate; plain `http://`, which
//! never carries a key; and requests that are signed instead of carrying one.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod support;

use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

use rv_keys::{KeyKind, Site};
use support::raw::{self, says, upstream};
use support::setup::{REAL, bare, lend, setup, with_upstream};
use support::{HOST, certified};

fn curl(args: &[&str]) -> String {
    let args = [&["-sS", "--max-time", "20", "-i"], args].concat();
    let output = bare("curl").args(args).output().unwrap();
    String::from_utf8_lossy(&[output.stdout, output.stderr].concat()).into_owned()
}

#[test]
fn the_second_door_needs_no_certificate() {
    let setup = setup();
    let door = setup.proxy.door(&Site::new(HOST));
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    // Nothing of the run is in curl's environment.
    let shown = curl(&["-H", &header, &format!("{door}/v1/charges?limit=3")]);
    assert!(shown.contains("200 OK") && shown.contains(&setup.loan.stand_in), "{shown}");
    assert!(!shown.contains(REAL), "{shown}");
    assert!(setup.heard().contains(&format!("GET /v1/charges?limit=3 Bearer {REAL}")));
    let used = setup.used(0);
    assert_eq!((used.keys.len(), used.path.as_str(), used.status), (1, "/v1/charges", Some(200)));

    // Two on one connection, with a body, and a stream.
    let shown =
        curl(&["-H", &header, "-d", "x=1", &format!("{door}/a"), &format!("{door}/stream")]);
    assert_eq!(shown.matches("200 OK").count(), 2, "{shown}");
    assert!(shown.contains(&format!("data: {}\n\ndata: done", setup.loan.stand_in)), "{shown}");

    // A program that sends even this through the proxy.
    let shown =
        curl(&["--noproxy", "", "-x", &setup.proxy.url(), "-H", &header, &format!("{door}/b")]);
    assert!(shown.contains("200 OK"), "{shown}");
}

#[test]
fn a_redirect_within_the_site_stays_behind_the_door() {
    let api = upstream(|head, stream| {
        let to = match head.split(' ').nth(1).unwrap() {
            "/one" => "/two",
            "/two" => "https://api.key.test/three",
            "/three" => "https://api.key.test.evil.test/four",
            _ => "//evil.test/five",
        };
        let answer = format!("HTTP/1.1 302 Found\r\nLocation: {to}\r\nContent-Length: 0\r\n\r\n");
        stream.write_all(answer.as_bytes()).unwrap();
    });
    let setup = with_upstream(&api.root, api.address);
    let door = setup.proxy.door(&Site::new(HOST));
    for (from, to) in [
        ("/one", format!("{door}/two")),
        ("/two", format!("{door}/three")),
        ("/three", "https://api.key.test.evil.test/four".to_owned()),
        ("/four", "//evil.test/five".to_owned()),
    ] {
        let shown = curl(&[&format!("{door}{from}")]);
        assert!(shown.contains(&format!("{to}\r\n")), "{from}: {shown}");
    }
}

/// `http://` can be read by everybody on the way. It works as ever, and the
/// stand-in goes out as it is.
#[test]
fn a_key_never_goes_over_plain_http() {
    let api = says("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    let setup = with_upstream(&api.root, api.address);
    let plain = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = plain.local_addr().unwrap();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let hears = Arc::clone(&heard);
    std::thread::spawn(move || {
        for stream in plain.incoming() {
            let mut stream = stream.unwrap();
            while let Some(head) = raw::head(&mut stream) {
                raw::body(&head, &mut stream);
                hears.lock().unwrap().push(head);
                stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nplain").unwrap();
            }
        }
    });
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    let url = setup.proxy.url();
    let to = format!("http://{address}/x?y=1");
    let shown = curl(&["--noproxy", "", "-x", &url, "-H", &header, "-d", "body", &to]);
    assert!(shown.ends_with("plain"), "{shown}");
    let heard = heard.lock().unwrap().join("\n");
    assert!(heard.starts_with("POST /x?y=1 HTTP/1.1") && heard.contains("authorization: Bearer"));
    assert!(heard.contains(&setup.loan.stand_in) && !heard.contains(REAL), "{heard}");
    assert!(!heard.to_lowercase().contains("proxy"), "{heard}");
    // The key's own host does not make it safe.
    let to = format!("http://{HOST}:443/x");
    let shown = curl(&["--noproxy", "", "-x", &url, "-H", &header, &to]);
    assert!(!shown.contains("200 OK") && !api.heard().contains(REAL), "{shown}");
}

const PAIR: &str = "AKIAIOSFODNN7EXAMPLE:wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY";

/// curl signs with the stand-ins, rv signs again. The result is what curl
/// itself makes with the real pair.
#[test]
fn an_aws_request_is_signed_with_the_real_pair() {
    const BUCKET: &str = "photos.s3.eu-central-1.amazonaws.com";
    let api = aws(BUCKET);
    let setup = lend(BUCKET, KeyKind::AwsSigning, PAIR, &api.0, api.1);
    let (id, _) = PAIR.split_once(':').unwrap();
    let sign = "aws:amz:eu-central-1:s3";
    let url = format!("https://{BUCKET}/a%20b/c.txt?list-type=2&prefix=x%2Fy");
    let body = ["-d", "hello", "-H", "Content-Type:", &url];
    let sign = ["--aws-sigv4", sign, "--user"];
    let shown = setup.curl(&[&sign[..], &[&setup.loan.stand_in], &body].concat());
    assert!(shown.contains("200 OK"), "{shown}");
    assert!(!shown.contains(&PAIR[21..]) && !shown.contains(id), "{shown}");
    let first = api.2.lock().unwrap().pop().unwrap();
    let ours = line(&first, "authorization: ");
    assert!(ours.contains(&format!("Credential={id}/")), "{ours}");

    // The same with the real pair, straight to the server, at the same time
    // of day, with the headers rv signs.
    let date = format!("X-Amz-Date: {}", line(&first, "x-amz-date: "));
    let to = format!("{BUCKET}:443:{}", api.1);
    let straight = ["-k", "--connect-to", &to, "-H", &date];
    let straight = curl(&[&straight[..], &sign, &[PAIR], &body].concat());
    assert!(straight.contains("200 OK"), "{straight}");
    let second = api.2.lock().unwrap().pop().unwrap();
    let theirs = line(&second, "Authorization: ");
    assert_eq!(ours.replace(", ", ","), theirs.replace(", ", ","), "{first}\n{second}");
    let used = setup.used(0);
    assert_eq!(
        (used.keys.as_slice(), used.status),
        (["EXAMPLE_KEY".to_owned()].as_slice(), Some(200))
    );
}

#[test]
fn an_aws_key_signs_for_its_own_part_and_region_only() {
    const QUEUE: &str = "sqs.eu-central-1.amazonaws.com";
    let api = aws(QUEUE);
    let setup = lend(QUEUE, KeyKind::AwsSigning, PAIR, &api.0, api.1);
    let url = format!("https://{QUEUE}/");
    let ask = |sign: &str, more: &[&str]| {
        let mut args = vec!["--aws-sigv4", sign, "--user", &setup.loan.stand_in];
        args.extend(more);
        args.push(&url);
        setup.curl(&args)
    };
    for sign in ["aws:amz:us-east-1:sqs", "aws:amz:eu-central-1:sns", "aws:amz:eu-central-1:sts"] {
        let shown = ask(sign, &["-d", "x"]);
        assert!(
            shown.contains("403 Forbidden") && shown.contains("is for sqs in eu-central-1"),
            "{shown}"
        );
    }
    let shown = ask("aws:amz:eu-central-1:sqs", &["-d", "Action=ListQueues"]);
    assert!(shown.contains("200 OK"), "{shown}");
    assert_eq!(api.2.lock().unwrap().len(), 1);

    // The pair is never sent as it is, whatever the program tries.
    let (id, secret) = setup.loan.stand_in.split_once(':').unwrap();
    let bearer = format!("Authorization: Bearer {secret}");
    let shown = setup.curl(&["-H", &bearer, "-H", &format!("X: {id}"), &url]);
    let basic = setup.curl(&["--user", &setup.loan.stand_in, &url]);
    let heard = api.2.lock().unwrap().join("\n");
    assert!(shown.contains("200 OK") || basic.contains("200 OK"), "{shown}{basic}");
    assert!(!heard.contains(&PAIR[21..]) && !heard.contains("X: AKIAIOSFODNN7EXAMPLE"), "{heard}");
    // An address signed for somebody else to open.
    let shown = setup.curl(&[&format!("{url}?X-Amz-Credential={id}%2F20260101%2Feu-central-1")]);
    assert!(shown.contains("403"), "{shown}");
}

type Aws =
    (rustls::pki_types::CertificateDer<'static>, std::net::SocketAddr, Arc<Mutex<Vec<String>>>);

/// A server for one of Amazon's names that takes anything.
fn aws(host: &str) -> Aws {
    let (config, root) = certified(host);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let hears = Arc::clone(&heard);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let session = rustls::ServerConnection::new(Arc::clone(&config)).unwrap();
            let mut stream = rustls::StreamOwned::new(session, stream.unwrap());
            while let Some(head) = raw::head(&mut stream) {
                raw::body(&head.to_lowercase(), &mut stream);
                hears.lock().unwrap().push(head);
                stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok").unwrap();
            }
        }
    });
    (root, address, heard)
}

fn line<'t>(head: &'t str, name: &str) -> &'t str {
    head.lines()
        .find_map(|line| line.strip_prefix(name))
        .unwrap_or_else(|| panic!("{name}: {head}"))
}

/// A connection rv does not open must come out byte for byte.
#[test]
fn traffic_without_a_key_is_not_touched() {
    let api = says("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    let setup = with_upstream(&api.root, api.address);
    let echo = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = echo.local_addr().unwrap();
    std::thread::spawn(move || {
        let (mut stream, _) = echo.accept().unwrap();
        let mut from = stream.try_clone().unwrap();
        std::io::copy(&mut from, &mut stream).unwrap();
    });
    let mut stream = raw::tunnel(&setup.proxy, &address.to_string());
    let sent: Vec<u8> = (0..100_000_u32).flat_map(u32::to_le_bytes).collect();
    let mut writer = stream.try_clone().unwrap();
    let all = sent.clone();
    std::thread::spawn(move || writer.write_all(&all).unwrap());
    let mut got = vec![0; sent.len()];
    stream.read_exact(&mut got).unwrap();
    assert!(got == sent);
}

/// curl, asked to use a proxy for a site nobody can reach, says why.
#[test]
fn a_site_that_is_not_there_is_an_error_not_a_hang() {
    let setup = setup();
    let shown = setup.curl(&["https://nowhere.invalid/x"]);
    assert!(shown.contains("502"), "{shown}");
}
