//! What a box gets: names that nobody outside is asked for, the key swap
//! behind them, and no way to the person's own network.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod support;

use std::collections::HashMap;
use std::io::{Read as _, Write as _};
use std::net::{Ipv4Addr, SocketAddr, TcpStream, UdpSocket};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use rv_keys::proxy::{Outside, Proxy, Room, Visitor};
use rv_keys::{Key, KeyKind, Loan, Site, Value};
use support::setup::{REAL, bare};
use support::{HOST, api};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

fn question(name: &str) -> Vec<u8> {
    let mut text = vec![7, 9, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    for label in name.split('.') {
        text.push(u8::try_from(label.len()).unwrap());
        text.extend(label.as_bytes());
    }
    text.extend([0, 0, 1, 0, 1]);
    text
}

fn address_in(said: &[u8]) -> Ipv4Addr {
    let last: [u8; 4] = *said.last_chunk().unwrap();
    last.into()
}

fn over_udp(at: SocketAddr, name: &str) -> Ipv4Addr {
    let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
    socket.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    socket.send_to(&question(name), at).unwrap();
    let mut said = [0; 512];
    let (length, _) = socket.recv_from(&mut said).unwrap();
    address_in(&said[..length])
}

fn over_tcp(at: SocketAddr, name: &str) -> Ipv4Addr {
    let mut stream = TcpStream::connect(at).unwrap();
    let question = question(name);
    stream.write_all(&u16::try_from(question.len()).unwrap().to_be_bytes()).unwrap();
    stream.write_all(&question).unwrap();
    let mut said = Vec::new();
    stream.read_to_end(&mut said).unwrap();
    assert_eq!(usize::from(u16::from_be_bytes([said[0], said[1]])), said.len() - 2);
    address_in(&said)
}

/// What the proxy says when `msb` asks it for a way to `place`.
fn way_to(proxy: &Proxy, place: &str) -> String {
    let output = bare("curl")
        .args(["-sv", "-m", "3", "--proxytunnel", "-x", &proxy.url(), &format!("http://{place}/")])
        .output()
        .unwrap();
    String::from_utf8_lossy(&output.stderr).into_owned()
}

#[test]
fn a_name_leads_to_its_api_with_the_key() {
    let api = api();
    let key = Key {
        name: "EXAMPLE_KEY".into(),
        sites: vec![Site::new(HOST)],
        kind: KeyKind::Sent,
        which: None,
    };
    let loan = Loan::new(key, Value::new(REAL.into())).unwrap();
    let world = Outside {
        more_roots: vec![api.root.clone()],
        addresses: [(format!("{HOST}:443"), api.address)].into(),
    };
    let proxy =
        Proxy::start_for_box(vec![loan.clone()], Arc::new(|_| {}), world, HashMap::new()).unwrap();
    let names = proxy.names().unwrap();
    let address = over_udp(names, HOST);
    assert_eq!(address.octets()[..2], [198, 18]);
    assert_eq!(over_tcp(names, HOST), address);

    // As a program in the box: it connects to the address it was told.
    let folder = tempfile::tempdir().unwrap();
    let trusted = folder.path().join("trusted.pem");
    std::fs::write(&trusted, proxy.trusted()).unwrap();
    let output = bare("curl")
        .args(["-s", "-m", "3", "--proxytunnel", "-x", &proxy.url(), "--cacert"])
        .arg(&trusted)
        .args(["--connect-to", &format!("{HOST}:443:{address}:443")])
        .args(["-H", &format!("Authorization: Bearer {}", loan.stand_in)])
        .arg(format!("https://{HOST}/v1"))
        .output()
        .unwrap();
    let shown = String::from_utf8_lossy(&output.stdout);
    assert!(shown.contains(&loan.stand_in) && !shown.contains(REAL), "{output:?}");
    assert!(api.heard.lock().unwrap().join("\n").contains(REAL));
}

#[test]
fn each_connection_of_a_box_names_its_host_with_a_key_or_without() {
    let api = api();
    let key = Key {
        name: "EXAMPLE_KEY".into(),
        sites: vec![Site::new(HOST)],
        kind: KeyKind::Sent,
        which: None,
    };
    let loan = Loan::new(key, Value::new(REAL.into())).unwrap();
    let world = Outside {
        more_roots: vec![api.root.clone()],
        addresses: [(format!("{HOST}:443"), api.address)].into(),
    };
    let heard = Arc::new(Mutex::new(Vec::<String>::new()));
    let sink = Arc::clone(&heard);
    let on_reach = Arc::new(move |host: &str| sink.lock().unwrap().push(host.to_owned()));
    let uses = Arc::new(Mutex::new(0));
    let counted = Arc::clone(&uses);
    let on_use = Arc::new(move |_| *counted.lock().unwrap() += 1);
    let proxy =
        Proxy::start_for_box_reaching(vec![loan.clone()], on_use, world, HashMap::new(), on_reach)
            .unwrap();
    let address = over_udp(proxy.names().unwrap(), HOST);
    let folder = tempfile::tempdir().unwrap();
    let trusted = folder.path().join("trusted.pem");
    std::fs::write(&trusted, proxy.trusted()).unwrap();
    for _ in 0..2 {
        let output = bare("curl")
            .args(["-s", "-m", "3", "--proxytunnel", "-x", &proxy.url(), "--cacert"])
            .arg(&trusted)
            .args(["--connect-to", &format!("{HOST}:443:{address}:443")])
            .args(["-H", &format!("Authorization: Bearer {}", loan.stand_in)])
            .arg(format!("https://{HOST}/v1"))
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
    }
    assert_eq!(*heard.lock().unwrap(), [HOST, HOST]);
    assert_eq!(*uses.lock().unwrap(), 2);
    // A site that can't be reached was not reached, and used no key.
    way_to(&proxy, "example.invalid:80");
    assert_eq!(heard.lock().unwrap().len(), 2);
    assert_eq!(*uses.lock().unwrap(), 2);
}

#[test]
fn this_computer_and_its_network_are_out_of_reach() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let open = Proxy::start(Vec::new(), Arc::new(|_| {}), Outside::default()).unwrap();
    assert!(open.names().is_none());
    assert!(way_to(&open, &format!("127.0.0.1:{port}")).contains("200"));

    let boxed =
        Proxy::start_for_box(Vec::new(), Arc::new(|_| {}), Outside::default(), HashMap::new())
            .unwrap();
    for place in ["127.0.0.1", "[::1]", "localhost", "0.0.0.0", "198.18.77.77"] {
        let said = way_to(&boxed, &format!("{place}:{port}"));
        assert!(said.contains("502") && !said.contains("200 OK"), "{place}: {said}");
    }
}

/// A box can talk to rv itself at a name that nobody on the internet can
/// have, and at no other.
#[test]
fn a_room_is_rvs_own_answer() {
    let room: Room = Arc::new(|mut visitor: Visitor| {
        tokio::spawn(async move {
            let _ = visitor.write_all(b"HTTP/1.1 200 OK\r\ncontent-length: 7\r\n\r\ncome in").await;
            let _ = visitor.read(&mut [0; 512]).await;
        });
    });
    let rooms = HashMap::from([("tea.rv.internal".to_owned(), room)]);
    let world = Outside::default();
    let proxy = Proxy::start_for_box(Vec::new(), Arc::new(|_| {}), world, rooms).unwrap();
    let names = proxy.names().unwrap();
    let address = over_udp(names, "tea.rv.internal");
    assert_eq!(address.octets()[..2], [198, 18]);
    let output = bare("curl")
        .args(["-s", "-m", "3", "--proxytunnel", "-x", &proxy.url(), &format!("http://{address}/")])
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&output.stdout), "come in", "{output:?}");
    let other = way_to(&proxy, "coffee.rv.internal:80");
    assert!(!other.contains("200 OK"), "{other}");
}

#[test]
fn nothing_answers_after_the_box_is_gone() {
    let proxy =
        Proxy::start_for_box(Vec::new(), Arc::new(|_| {}), Outside::default(), HashMap::new())
            .unwrap();
    let names = proxy.names().unwrap();
    over_udp(names, "example.com");
    drop(proxy);
    std::thread::sleep(Duration::from_millis(100));
    assert!(TcpStream::connect(names).is_err());
}
