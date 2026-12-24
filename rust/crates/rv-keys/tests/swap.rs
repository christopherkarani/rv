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
use std::path::PathBuf;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use rv_keys::proxy::{Outside, Proxy, Use};
use rv_keys::{Key, KeyKind, Loan, Site, Value, session_environment};
use support::{Api, HOST, api};

const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

struct Setup {
    api: Api,
    loan: Loan,
    proxy: Proxy,
    trusted: PathBuf,
    uses: Arc<Mutex<Vec<Use>>>,
}

fn setup(name: &str) -> Setup {
    let api = api();
    let key = Key {
        name: "EXAMPLE_KEY".into(),
        sites: vec![Site { host: HOST.into(), port: 443 }],
        kind: KeyKind::Sent,
    };
    let loan = Loan::new(key, Value::new(REAL.into())).unwrap();
    let uses = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&uses);
    let world = Outside {
        more_roots: vec![api.root.clone()],
        addresses: HashMap::from([
            (format!("{HOST}:443"), api.address),
            ("other.test:443".to_owned(), api.address),
        ]),
    };
    let on_use = Arc::new(move |one| sink.lock().unwrap().push(one));
    let proxy = Proxy::start(vec![loan.clone()], on_use, world).unwrap();
    let trusted = std::env::temp_dir().join(format!("rv-{name}-{}.pem", std::process::id()));
    std::fs::write(&trusted, proxy.trusted()).unwrap();
    Setup { api, loan, proxy, trusted, uses }
}

impl Setup {
    fn run(&self, program: &str, args: &[&str]) -> Option<Output> {
        let mut command = Command::new(program);
        // The machine's own proxy settings must not leak into the test.
        for (name, _) in std::env::vars() {
            let lower = name.to_ascii_lowercase();
            if lower.contains("proxy") || lower.contains("cert") || lower.contains("ca_bundle") {
                command.env_remove(name);
            }
        }
        command.envs(session_environment(
            std::slice::from_ref(&self.loan),
            &self.proxy.url(),
            &self.trusted,
        ));
        let output = command.args(args).output();
        if output.is_err() {
            println!("{program} is not here, skipped");
        }
        output.ok()
    }

    fn curl(&self, args: &[&str]) -> String {
        let args = [&["-sS", "--max-time", "20", "-i"], args].concat();
        let output = self.run("curl", &args).unwrap_or_else(|| panic!("this test needs curl"));
        let text = [output.stdout, output.stderr].concat();
        String::from_utf8_lossy(&text).into_owned()
    }

    fn heard(&self) -> String {
        self.api.heard.lock().unwrap().join("\n")
    }
}

impl Drop for Setup {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.trusted);
    }
}

fn address(path: &str) -> String {
    format!("https://{HOST}{path}")
}

#[test]
fn the_api_gets_the_key_and_the_program_never_does() {
    let setup = setup("bearer");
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
    let setup = setup("forms");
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
    let setup = setup("zipped");
    let shown = setup.curl(&[&address("/zipped")]);
    assert!(shown.contains("502") && shown.contains("compressed"), "{shown}");
}

/// The host in the TLS greeting, the Host header and the certificate must
/// agree, or the key stays home.
#[test]
fn the_key_goes_to_its_own_host_only() {
    let setup = setup("elsewhere");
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
    let mut setup = setup("impostor");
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
    setup.proxy = proxy;
    std::fs::write(&setup.trusted, setup.proxy.trusted()).unwrap();
    let header = format!("Authorization: Bearer {}", setup.loan.stand_in);
    let to = format!("{HOST}:443:{address_of}");
    let shown = setup.curl(&["--connect-to", &to, "-H", &header, &address("/x")]);
    assert!(shown.contains("502"), "{shown}");
    assert!(impostor.heard.lock().unwrap().is_empty());
}

#[test]
fn strangers_on_this_machine_are_turned_away() {
    let setup = setup("stranger");
    let url = format!("http://{}", setup.proxy.address());
    let shown = setup.curl(&["-x", &url, &address("/x")]);
    assert!(shown.contains("407"), "{shown}");
}

/// The languages people's tools are written in, each with its own idea of
/// proxies and certificates.
#[test]
fn common_clients_work_unchanged() {
    let setup = setup("clients");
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
