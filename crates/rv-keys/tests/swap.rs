//! A key's whole way: from a program that holds a stand-in, through the
//! proxy, to an API that repeats what it is sent, and back.
//!
//! The clients are real programs. A client that is not installed is skipped
//! and says so.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod support;

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use rv_keys::proxy::{Outside, Proxy};
use rv_keys::store::{self, Store};
use rv_keys::{Key, Loan, Site, Value};
use support::setup::{REAL, setup};
use support::{HOST, api};

fn address(path: &str) -> String {
    format!("https://{HOST}{path}")
}

#[test]
fn the_api_gets_the_key_and_the_program_never_does() {
    let setup = setup();
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    let shown = setup.curl(&["-H", &header, &address("/v1/charges")]);
    assert!(setup.heard().contains(&format!("Bearer {REAL}")), "{}", setup.heard());
    assert!(!shown.contains(REAL), "{shown}");
    assert!(shown.contains(&setup.loan.stand_in), "{shown}");
    let uses = setup.uses.lock().unwrap();
    assert_eq!(uses[0].keys, ["EXAMPLE_KEY"]);
    assert_eq!((uses[0].path.as_str(), uses[0].status), ("/v1/charges", Some(200)));
}

#[test]
fn basic_sign_in_the_address_and_streams_work_too() {
    let setup = setup();
    let user = format!("{}:", setup.loan.stand_in);
    let shown = setup.curl(&["-u", &user, &address("/v1/basic")]);
    assert!(shown.contains("200 OK"), "{shown}");
    assert!(!setup.heard().contains(&setup.loan.stand_in), "{}", setup.heard());

    let with_key = address(&format!("/v1/models?key={}", setup.loan.stand_in));
    let shown = setup.curl(&[&with_key]);
    assert!(setup.heard().contains(&format!("?key={REAL}")));
    assert!(!shown.contains(REAL), "{shown}");

    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    let shown = setup.curl(&["-N", "-H", &header, &address("/stream")]);
    assert!(shown.contains(&format!("data: {}\n\ndata: done", setup.loan.stand_in)), "{shown}");
}

#[test]
fn an_answer_rv_cannot_read_is_not_passed_on() {
    let setup = setup();
    let shown = setup.curl(&[&address("/zipped")]);
    assert!(shown.contains("502") && shown.contains("compressed"), "{shown}");
}

/// The host in the TLS greeting, the Host header and the certificate must
/// agree, or the key stays home.
#[test]
fn the_key_goes_to_its_own_host_only() {
    let setup = setup();
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);

    // Another host: passed through unread, so the API sees the stand-in. The
    // name on the certificate is wrong, which curl is told to ignore.
    let shown = setup.curl(&["-k", "-H", &header, "https://other.test/x"]);
    assert!(shown.contains(&setup.loan.stand_in), "{shown}");
    assert!(!setup.heard().contains(REAL), "{}", setup.heard());

    // The right connection, someone else's Host header.
    let shown = setup.curl(&["-H", &header, "-H", "Host: other.test", &address("/x")]);
    assert!(shown.contains("421"), "{shown}");
    assert!(!setup.heard().contains(REAL), "{}", setup.heard());
}

/// A program that claims a key's host while connecting to a machine that
/// cannot prove it is that host.
#[test]
fn an_impostor_does_not_get_the_key() {
    let mut setup = setup();
    let impostor = api();
    let address_of = impostor.address.to_string();
    let proxy = Proxy::start(
        vec![Loan {
            key: Key {
                sites: vec![Site { host: HOST.into(), port: impostor.address.port() }],
                ..setup.loan.key.clone()
            },
            ..setup.loan.clone()
        }],
        Arc::new(|_| {}),
        // The impostor's own root is not trusted.
        Outside::default(),
    )
    .unwrap();
    setup.use_proxy(proxy);
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    let to = format!("{HOST}:443:{address_of}");
    let shown = setup.curl(&["--connect-to", &to, "-H", &header, &address("/x")]);
    assert!(shown.contains("502"), "{shown}");
    assert!(impostor.heard.lock().unwrap().is_empty());
}

/// Breaks off when it is asked for a key, once it is told to.
struct Broken(Mutex<Option<Value>>, AtomicBool);

impl Store for Broken {
    fn put(&self, _: &str, value: &Value) -> rv_core::Result<()> {
        *self.0.lock().unwrap() = Some(value.clone());
        Ok(())
    }
    fn get(&self, _: &str) -> rv_core::Result<Option<Value>> {
        assert!(!self.1.load(Ordering::SeqCst), "this test breaks it off");
        Ok(self.0.lock().unwrap().clone())
    }
    fn forget(&self, _: &str) -> rv_core::Result<()> {
        Ok(())
    }
    fn called(&self) -> &'static str {
        "This test"
    }
}

/// The key may be swapped or gone, so the one from before is not sent.
#[test]
fn nothing_is_sent_when_rv_cannot_see_the_keys() {
    let mut setup = setup();
    let home = tempfile::tempdir().unwrap();
    let store = Arc::new(Broken(Mutex::default(), AtomicBool::new(false)));
    let add = || {
        let value = Value::new(REAL.to_owned());
        store::add(home.path(), &*store, &setup.loan.key, &value).unwrap();
    };
    add();
    let followed = Arc::clone(&store) as Arc<dyn Store>;
    let lending = rv_keys::follow(vec![setup.loan.clone()], home.path(), None, followed);
    let api = setup.api.as_ref().unwrap();
    let world = Outside {
        more_roots: vec![api.root.clone()],
        addresses: HashMap::from([(format!("{HOST}:443"), api.address)]),
    };
    let proxy = Proxy::start(lending, Arc::new(|_| {}), world).unwrap();
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    add();
    setup.use_proxy(proxy);
    let shown = setup.curl(&["-H", &header, &address("/before")]);
    assert!(shown.contains("200 OK"), "{shown}");

    store.1.store(true, Ordering::SeqCst);
    let value = Value::new(format!("{REAL}2"));
    store::add(home.path(), &*store, &setup.loan.key, &value).unwrap();
    // The second one too: the look that broke off left it unclear.
    for _ in 0..2 {
        let shown = setup.curl(&["-H", &header, &address("/after")]);
        assert!(shown.contains("502") && shown.contains("which keys you have now"), "{shown}");
    }
    assert!(!setup.heard().contains("/after"), "{}", setup.heard());
}

#[test]
fn strangers_on_this_machine_are_turned_away() {
    let setup = setup();
    let url = format!("http://{}", setup.proxy.address());
    let shown = setup.curl(&["-x", &url, &address("/x")]);
    assert!(shown.contains("407"), "{shown}");
}

/// The languages people's tools are written in, each with its own idea of
/// proxies and certificates.
#[test]
fn common_clients_work_unchanged() {
    let setup = setup();
    let url = address("/v1/hello");
    let python = "import os,sys,urllib.request as u\n\
                  r=u.Request(sys.argv[1],headers={'Authorization':'Bearer '+os.environ['EXAMPLE_KEY']})\n\
                  print(u.urlopen(r).read().decode())";
    let node = "fetch(process.argv[1],{headers:{authorization:'Bearer '+process.env.EXAMPLE_KEY}})\
                .then(r=>r.text()).then(t=>console.log(t))";
    let repo = format!("https://x:{}@{HOST}/repo.git", setup.loan.stand_in);
    let clients: [(&str, Vec<&str>); 3] = [
        ("python3", vec!["-c", python, &url]),
        ("node", vec!["-e", node, &url]),
        ("git", vec!["ls-remote", &repo]),
    ];
    for (program, args) in clients {
        let start = Instant::now();
        let Some(output) = setup.run(program, &args) else { continue };
        let shown = String::from_utf8_lossy(&[output.stdout, output.stderr].concat()).into_owned();
        println!("{program}: {:?} in {:?}", output.status, start.elapsed());
        assert!(output.status.success(), "{program}: {shown}");
        assert!(!shown.contains(REAL), "{program}: {shown}");
    }
    let heard = setup.heard();
    assert!(!heard.contains(&setup.loan.stand_in), "{heard}");
}
