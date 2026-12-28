//! A proxy with one lent key, and real programs that go through it.

use std::collections::HashMap;
use std::io::Write as _;
use std::net::SocketAddr;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex};

use rustls::pki_types::CertificateDer;
use rv_keys::proxy::{Outside, Proxy, Use};
use rv_keys::{Key, KeyKind, Loan, Site, Value, session_environment};
use tempfile::NamedTempFile;

use super::{Api, HOST, api};

pub const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

pub struct Setup {
    pub loan: Loan,
    pub proxy: Proxy,
    pub trusted: NamedTempFile,
    pub uses: Arc<Mutex<Vec<Use>>>,
    /// The API behind it, unless the test brought its own.
    pub api: Option<Api>,
}

/// A key for [`HOST`], and the ordinary API that answers there.
pub fn setup() -> Setup {
    let api = api();
    let mut setup = with_upstream(&api.root, api.address);
    setup.api = Some(api);
    setup
}

/// A key for [`HOST`], and whatever answers at `address`.
pub fn with_upstream(root: &CertificateDer<'static>, address: SocketAddr) -> Setup {
    lend(HOST, KeyKind::Sent, REAL, root, address)
}

/// The same for any host and key. `other.test` leads to the same address.
pub fn lend(
    host: &str,
    kind: KeyKind,
    value: &str,
    root: &CertificateDer<'static>,
    address: SocketAddr,
) -> Setup {
    let key = Key { name: "EXAMPLE_KEY".into(), sites: vec![Site::new(host)], kind, which: None };
    let loan = Loan::new(key, Value::new(value.into())).unwrap();
    let uses = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&uses);
    let on_use = Arc::new(move |one| sink.lock().unwrap().push(one));
    let world = Outside {
        more_roots: vec![root.clone()],
        addresses: HashMap::from([
            (format!("{host}:443"), address),
            ("other.test:443".to_owned(), address),
        ]),
    };
    let proxy = Proxy::start(vec![loan.clone()], on_use, world).unwrap();
    let trusted = trusted(&proxy);
    Setup { loan, proxy, trusted, uses, api: None }
}

fn trusted(proxy: &Proxy) -> NamedTempFile {
    let mut file = NamedTempFile::new().unwrap();
    file.write_all(proxy.trusted().as_bytes()).unwrap();
    file
}

impl Setup {
    pub fn use_proxy(&mut self, proxy: Proxy) {
        self.trusted = trusted(&proxy);
        self.proxy = proxy;
    }

    /// Runs a program with everything a run gives it.
    pub fn run(&self, program: &str, args: &[&str]) -> Option<Output> {
        let mut command = bare(program);
        command.envs(session_environment(
            std::slice::from_ref(&self.loan),
            &self.proxy.url(),
            self.trusted.path(),
        ));
        let output = command.args(args).output();
        if output.is_err() {
            println!("{program} is not here, skipped");
        }
        output.ok()
    }

    pub fn curl(&self, args: &[&str]) -> String {
        let args = [&["-sS", "--max-time", "20", "-i"], args].concat();
        let output = self.run("curl", &args).unwrap_or_else(|| panic!("this test needs curl"));
        let text = [output.stdout, output.stderr].concat();
        String::from_utf8_lossy(&text).into_owned()
    }

    /// Everything the ordinary API was sent.
    pub fn heard(&self) -> String {
        self.api.as_ref().unwrap().heard.lock().unwrap().join("\n")
    }

    /// Waits for the `n`th use of a key: rv tells about it after the answer.
    pub fn used(&self, n: usize) -> Use {
        for _ in 0..500 {
            if let Some(one) = self.uses.lock().unwrap().get(n) {
                return one.clone();
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        panic!("no use {n}: {:?}", self.uses.lock().unwrap());
    }
}

/// A program without this machine's own proxy settings.
pub fn bare(program: &str) -> Command {
    let mut command = Command::new(program);
    for (name, _) in std::env::vars() {
        let lower = name.to_ascii_lowercase();
        if lower.contains("proxy") || lower.contains("cert") || lower.contains("ca_bundle") {
            command.env_remove(name);
        }
    }
    command
}
