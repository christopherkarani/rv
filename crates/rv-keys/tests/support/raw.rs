//! Both ends of the proxy at the level of bytes: an API that answers whatever
//! the test says, and a program that writes whatever it likes.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine as _;
use rustls::pki_types::pem::PemObject as _;
use rustls::pki_types::{CertificateDer, ServerName};
use rustls::{ClientConnection, ServerConnection, StreamOwned};
use rv_keys::proxy::Proxy;

use super::{HOST, certified};

pub type Theirs = StreamOwned<ServerConnection, TcpStream>;
pub type Ours = StreamOwned<ClientConnection, TcpStream>;

pub struct Raw {
    pub address: SocketAddr,
    pub root: CertificateDer<'static>,
    /// Every request head, and what else `answer` puts here.
    pub heard: Arc<Mutex<Vec<String>>>,
}

impl Raw {
    pub fn heard(&self) -> String {
        self.heard.lock().unwrap().join("\n---\n")
    }
}

/// An API for [`HOST`] that reads a request's head and lets `answer` do the
/// rest, over and over until the connection ends.
pub fn upstream(answer: impl Fn(&str, &mut Theirs) + Send + Sync + 'static) -> Raw {
    let (config, root) = certified(HOST);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let (hears, answer) = (Arc::clone(&heard), Arc::new(answer));
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let (config, hears) = (Arc::clone(&config), Arc::clone(&hears));
            let answer = Arc::clone(&answer);
            std::thread::spawn(move || {
                let stream = stream.unwrap();
                stream.set_nodelay(true).unwrap();
                let mut stream = StreamOwned::new(ServerConnection::new(config).unwrap(), stream);
                while let Some(head) = head(&mut stream) {
                    hears.lock().unwrap().push(head.clone());
                    answer(&head, &mut stream);
                    if stream.flush().is_err() {
                        break;
                    }
                }
            });
        }
    });
    Raw { address, root, heard }
}

/// One that answers every request with the same bytes. `{key}` in them
/// becomes what stood in the `authorization` header.
pub fn says(answer: &'static str) -> Raw {
    upstream(move |head, stream| {
        body(head, stream);
        let _ = stream.write_all(answer.replace("{key}", bearer(head)).as_bytes());
    })
}

/// The key in `authorization: Bearer <key>`.
pub fn bearer(head: &str) -> &str {
    let line = head.lines().find_map(|line| line.strip_prefix("authorization: Bearer "));
    line.unwrap_or("nothing")
}

/// Reads up to the empty line after the headers. `None` at the end.
pub fn head(stream: &mut impl Read) -> Option<String> {
    let mut head = Vec::new();
    let mut byte = [0];
    while !head.ends_with(b"\r\n\r\n") {
        match stream.read(&mut byte) {
            Ok(1) => head.push(byte[0]),
            _ => return None,
        }
    }
    Some(String::from_utf8_lossy(&head).into_owned())
}

/// Reads the body that belongs to a head. Chunks come as they are.
pub fn body(head: &str, stream: &mut impl Read) -> String {
    let mut body = Vec::new();
    let mut byte = [0];
    if head.contains("transfer-encoding: chunked") {
        while !body.ends_with(b"0\r\n\r\n") && stream.read_exact(&mut byte).is_ok() {
            body.push(byte[0]);
        }
    } else if let Some(long) = head.lines().find_map(|l| l.strip_prefix("content-length: ")) {
        body.resize(long.parse().unwrap(), 0);
        let _ = stream.read_exact(&mut body);
    }
    String::from_utf8_lossy(&body).into_owned()
}

/// A connection to the proxy that asked for a tunnel to `to`.
pub fn tunnel(proxy: &Proxy, to: &str) -> TcpStream {
    let mut stream = TcpStream::connect(proxy.address()).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    stream.set_nodelay(true).unwrap();
    let password = format!("rv:{}", proxy.password());
    let welcome = base64::engine::general_purpose::STANDARD.encode(password);
    let ask = format!("CONNECT {to} HTTP/1.1\r\nProxy-Authorization: Basic {welcome}\r\n\r\n");
    stream.write_all(ask.as_bytes()).unwrap();
    let answer = head(&mut stream).unwrap();
    assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
    stream
}

/// TLS inside such a tunnel, asking for `name`, trusting only `roots`.
pub fn greet(stream: TcpStream, name: &str, roots: &str) -> std::io::Result<Ours> {
    let mut store = rustls::RootCertStore::empty();
    for root in CertificateDer::pem_slice_iter(roots.as_bytes()) {
        store.add(root.unwrap()).unwrap();
    }
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_root_certificates(store)
        .with_no_client_auth();
    let name = ServerName::try_from(name.to_owned()).unwrap();
    let client = ClientConnection::new(Arc::new(config), name).unwrap();
    let mut stream = StreamOwned::new(client, stream);
    while stream.conn.is_handshaking() {
        stream.conn.complete_io(&mut stream.sock)?;
    }
    Ok(stream)
}

/// The usual way in: a tunnel to [`HOST`] that rv opens.
pub fn program(proxy: &Proxy) -> Ours {
    let own = proxy.trusted().rfind("-----BEGIN").unwrap();
    greet(tunnel(proxy, &format!("{HOST}:443")), HOST, &proxy.trusted()[own..]).unwrap()
}

/// Writes these bytes and reads until the other side is done.
pub fn send(stream: &mut (impl Read + Write), bytes: &[u8]) -> String {
    let _ = stream.write_all(bytes).and_then(|()| stream.flush());
    let mut answer = Vec::new();
    let mut piece = [0; 16 * 1024];
    while let Ok(read @ 1..) = stream.read(&mut piece) {
        answer.extend_from_slice(&piece[..read]);
    }
    String::from_utf8_lossy(&answer).into_owned()
}
