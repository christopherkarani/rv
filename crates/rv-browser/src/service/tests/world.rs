//! A small web of one's own: a shop on localhost, and a site that signs in
//! through a company's login page.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread;

use base64::Engine as _;
use base64::prelude::BASE64_STANDARD;
use rcgen::{CertificateParams, KeyPair, PublicKeyData as _};
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::{ServerConfig, ServerConnection, StreamOwned};
use rv_keys::proxy::{Outside, Proxy};
use rv_keys::{Key, KeyKind, Loan};
use sha2::{Digest as _, Sha256};

const SHOP: &str = "<title>Shop</title><h1>Pricing</h1><label>Name <input id=n></label>
    <select aria-label=Plan><option>Free<option>Team</select>
    <button onclick=\"document.title='hi '+n.value;console.log('clicked',n.value)\">Buy</button>
    <script>console.warn('w1')</script>";
const COMPANY: &str = "<title>Company login</title><form action=/ok><input name=u aria-label=Email>
    <input name=p type=password aria-label=Password><button>Go</button></form>";
const SIGN_IN: &str =
    "<title>Sign in</title><a href='https://sso.corp.test/'>With your company</a>";
const HOME: &str = "<title>Home</title><h1>Signed in here</h1>
    <script>localStorage.tok=localStorage.tok||'LOCALSECRET';
    indexedDB.open('fb',1).onupgradeneeded=e=>{e.target.result.createObjectStore('u',{keyPath:'k'})
    .put({k:'a',d:new Date(5)})}</script>";

pub(super) const SITE: &str = "staging.shop.test";

pub(super) struct World {
    root: PathBuf,
    secure: u16,
    certificate: CertificateDer<'static>,
    /// `localhost:PORT`
    pub(super) shop: String,
    /// The hash of the key that the secure sites answer with.
    pub(super) hash: String,
    /// The cookies of every request to the company's page.
    pub(super) company: Arc<Mutex<Vec<String>>>,
}

impl World {
    pub(super) fn new(root: PathBuf) -> Self {
        let company = Arc::<Mutex<Vec<String>>>::default();
        let key = KeyPair::generate().unwrap();
        let hash = BASE64_STANDARD.encode(Sha256::digest(key.subject_public_key_info()));
        let names = vec![SITE.to_owned(), "sso.corp.test".to_owned()];
        let leaf = CertificateParams::new(names).unwrap().self_signed(&key).unwrap();
        let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
        let config = ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![leaf.der().clone()],
                PrivateKeyDer::try_from(key.serialize_der()).unwrap(),
            )
            .unwrap();
        let config = Arc::new(config);

        let seen = Arc::clone(&company);
        let plain = serve(move |stream| answer(stream, &seen));
        let seen = Arc::clone(&company);
        let secure = serve(move |stream| {
            let tls = ServerConnection::new(Arc::clone(&config)).unwrap();
            answer(StreamOwned::new(tls, stream), &seen);
        });

        let world = Self {
            root,
            secure,
            certificate: leaf.der().clone(),
            shop: format!("localhost:{plain}"),
            hash,
            company,
        };
        world.chromium(&format!("--host-resolver-rules=MAP *.test 127.0.0.1:{secure}"));
        world
    }

    /// Puts Chromium in place, with one more word.
    fn chromium(&self, word: &str) {
        let bin = self.root.join("opt/rv/browser/bin");
        std::fs::create_dir_all(&bin).unwrap();
        let chromium = std::env::var("RV_CHROMIUM").expect("RV_CHROMIUM names a Chromium");
        let wrapper = format!("#!/bin/sh\nexec '{chromium}' '{word}' \"$@\"\n");
        std::fs::write(bin.join("chromium"), wrapper).unwrap();
        // Chromium runs as another user, who must get there.
        for folder in [self.root.clone(), bin.join("chromium")] {
            std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
    }

    /// The proxy that lends a key for [`SITE`], and Chromium behind it, as in
    /// a box: there, `msb` gives the password.
    pub(super) fn through_the_proxy(&self) -> Proxy {
        let key = Key {
            name: "SHOP_KEY".to_owned(),
            sites: vec![rv_keys::Site::new(SITE)],
            kind: KeyKind::Sent,
            which: None,
        };
        let value = rv_keys::Value::new("shop_live_51H8abcdefGHIJKL".to_owned());
        let outside = Outside {
            more_roots: vec![self.certificate.clone()],
            addresses: [(format!("{SITE}:443"), ([127, 0, 0, 1], self.secure).into())].into(),
        };
        let loans = vec![Loan::new(key, value).unwrap()];
        let proxy = Proxy::start(loans, Arc::new(|_| {}), outside).unwrap();
        let welcome = BASE64_STANDARD.encode(format!("rv:{}", proxy.password()));
        let address = proxy.address();
        let door = serve(move |mut browser| {
            let mut proxy = TcpStream::connect(address).unwrap();
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                let mut byte = [0];
                if !matches!(browser.read(&mut byte), Ok(1)) {
                    return;
                }
                head.push(byte[0]);
            }
            head.truncate(head.len() - 2);
            proxy.write_all(&head).unwrap();
            write!(proxy, "Proxy-Authorization: Basic {welcome}\r\n\r\n").unwrap();
            let (mut from, mut to) = (proxy.try_clone().unwrap(), browser.try_clone().unwrap());
            thread::spawn(move || std::io::copy(&mut from, &mut to));
            let _ = std::io::copy(&mut browser, &mut proxy);
        });
        self.chromium(&format!("--proxy-server=http://127.0.0.1:{door}"));
        proxy
    }

    pub(super) fn command(&self) -> std::process::Command {
        super::command(&self.root)
    }
}

fn serve(answer: impl Fn(TcpStream) + Send + Sync + 'static) -> u16 {
    let door = TcpListener::bind("127.0.0.1:0").unwrap();
    let (port, answer) = (door.local_addr().unwrap().port(), Arc::new(answer));
    thread::spawn(move || {
        for stream in door.incoming().flatten() {
            let answer = Arc::clone(&answer);
            thread::spawn(move || answer(stream));
        }
    });
    port
}

fn answer(mut stream: impl Read + Write, company: &Mutex<Vec<String>>) {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        let mut byte = [0];
        if !matches!(stream.read(&mut byte), Ok(1)) {
            return;
        }
        head.push(byte[0]);
    }
    let head = String::from_utf8(head).unwrap();
    let path = head.split(' ').nth(1).unwrap_or_default();
    let header = |name: &str| {
        let find = |line: &str| {
            let (is, value) = line.split_once(": ")?;
            is.eq_ignore_ascii_case(name).then(|| value.to_owned())
        };
        head.lines().find_map(find).unwrap_or_default()
    };
    let (host, cookies) = (header("host"), header("cookie"));
    let to = |place: &str| format!("Location: https://{SITE}{place}\r\n");
    let (heads, body) = if host.starts_with("sso.") {
        company.lock().unwrap().push(cookies);
        if path.starts_with("/ok") {
            let cookie = "Set-Cookie: sso=COMPANYSECRET; Secure; HttpOnly; Path=/\r\n";
            (format!("{cookie}{}", to("/cb")), "")
        } else {
            (String::new(), COMPANY)
        }
    } else if host.starts_with("staging.") && path == "/cb" {
        let cookies = "Set-Cookie: sid=SITESECRET; Secure; HttpOnly; Path=/\r\n\
                       Set-Cookie: wide=W; Secure; Domain=shop.test; Path=/; Max-Age=9999\r\n";
        (format!("{cookies}{}", to("/home")), "")
    } else if host.starts_with("staging.") {
        (String::new(), if cookies.contains("sid=SITESECRET") { HOME } else { SIGN_IN })
    } else {
        (String::new(), SHOP)
    };
    let status = if heads.contains("Location") { "302 Found" } else { "200 OK" };
    let _ = write!(
        stream,
        "HTTP/1.1 {status}\r\n{heads}Content-Type: text/html\r\nContent-Length: {}\r\n\
         Connection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.flush();
}
