//! The one way out for a program that holds stand-ins.
//!
//! It is an ordinary HTTP proxy on this machine, started by `rv run` or by a
//! box and gone when they end. A connection to a host that no lent key
//! belongs to is passed through untouched and unread. A connection to a key's
//! own host is opened, the stand-in in the request becomes the real value,
//! and the value is taken out of the answer.
//!
//! The real value leaves only over a connection whose certificate the system
//! trusts for that exact host, so a program that connects elsewhere and
//! claims to be talking to `api.stripe.com` gets an error, not the key.

use std::collections::HashMap;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use rustls::pki_types::CertificateDer;
use rv_core::{Error, Result};
use tokio::sync::oneshot;

use crate::Loan;
use crate::authority::Authority;

mod serve;

/// One use of a key, for the log.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Use {
    /// The names of the keys swapped in.
    pub keys: Vec<String>,
    /// Where the request went.
    pub host: String,
    /// `GET`, `POST`, …
    pub method: String,
    /// The path, without the query: a query can hold a key.
    pub path: String,
    /// What the API answered. `None` when it was never reached.
    pub status: Option<u16>,
    /// How many times the answer held the real value.
    pub scrubbed: usize,
}

/// Told about every use of a key.
pub type OnUse = Arc<dyn Fn(Use) + Send + Sync>;

/// What a test changes about the world outside. Everywhere else, the default.
#[derive(Debug, Default)]
pub struct Outside {
    /// Certificates to trust besides the system's.
    pub more_roots: Vec<CertificateDer<'static>>,
    /// Hosts to connect to somewhere else than where their name leads.
    pub addresses: HashMap<String, SocketAddr>,
}

/// A running proxy. Dropping it closes every connection.
pub struct Proxy {
    address: SocketAddr,
    password: String,
    bundle: String,
    stop: Option<oneshot::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

/// What the connections share.
struct Shared {
    loans: Vec<Loan>,
    authority: Authority,
    outside: Arc<rustls::ClientConfig>,
    addresses: HashMap<String, SocketAddr>,
    /// The full `Proxy-Authorization` value a client must send.
    welcome: String,
    on_use: OnUse,
}

impl Proxy {
    /// Starts a proxy on a free port of this machine, for these loans.
    ///
    /// # Errors
    ///
    /// When the port, the random password or the run's certificate cannot be
    /// made.
    pub fn start(loans: Vec<Loan>, on_use: OnUse, world: Outside) -> Result<Self> {
        let failed = |what: &str, why: &dyn std::fmt::Display| {
            Error::NotHere(format!("rv could not {what}: {why}"))
        };
        let hosts = loans.iter().flat_map(|l| &l.key.sites).map(|s| s.host.clone());
        let authority =
            Authority::new(hosts).map_err(|e| failed("make this run's certificate", &e))?;
        let (outside, bundle) = trusted(world.more_roots, &authority.certificate)
            .map_err(|e| failed("set up secure connections", &e))?;
        let password = password().map_err(|e| failed("make a password", &e))?;
        let welcome = serve::basic("rv", &password);
        let shared = Arc::new(Shared {
            loans,
            authority,
            outside,
            addresses: world.addresses,
            welcome,
            on_use,
        });

        let listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .and_then(|l| l.set_nonblocking(true).map(|()| l))
            .map_err(|e| failed("open a port", &e))?;
        let address = listener.local_addr().map_err(|e| failed("open a port", &e))?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("rv-proxy")
            .build()
            .map_err(|e| failed("start its proxy", &e))?;
        let (stop, stopped) = oneshot::channel();
        let thread = std::thread::Builder::new()
            .name("rv-proxy".to_owned())
            .spawn(move || {
                runtime.block_on(async move {
                    tokio::select! {
                        () = serve::accept(listener, shared) => {}
                        _ = stopped => {}
                    }
                });
                runtime.shutdown_background();
            })
            .map_err(|e| failed("start its proxy", &e))?;
        Ok(Self { address, password, bundle, stop: Some(stop), thread: Some(thread) })
    }

    /// Where it listens. Always `127.0.0.1`.
    #[must_use]
    pub const fn address(&self) -> SocketAddr {
        self.address
    }

    /// The address with this run's password, for `HTTPS_PROXY`.
    #[must_use]
    pub fn url(&self) -> String {
        format!("http://rv:{}@{}", self.password, self.address)
    }

    /// This run's password, for a box that connects on the agent's behalf.
    #[must_use]
    pub fn password(&self) -> &str {
        &self.password
    }

    /// Every certificate a program inside the run should trust, as PEM: the
    /// system's, and this run's own.
    #[must_use]
    pub fn trusted(&self) -> &str {
        &self.bundle
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

type Failure = Box<dyn std::error::Error + Send + Sync>;

fn trusted(
    more: Vec<CertificateDer<'static>>,
    own: &str,
) -> std::result::Result<(Arc<rustls::ClientConfig>, String), Failure> {
    use base64::Engine as _;

    let mut roots = rustls::RootCertStore::empty();
    let mut bundle = String::new();
    for certificate in rustls_native_certs::load_native_certs().certs.into_iter().chain(more) {
        let encoded = base64::engine::general_purpose::STANDARD.encode(&certificate);
        if roots.add(certificate).is_ok() {
            bundle.push_str("-----BEGIN CERTIFICATE-----\n");
            for (i, c) in encoded.chars().enumerate() {
                if i > 0 && i % 64 == 0 {
                    bundle.push('\n');
                }
                bundle.push(c);
            }
            bundle.push_str("\n-----END CERTIFICATE-----\n");
        }
    }
    bundle.push_str(own);
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let mut config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()?
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok((Arc::new(config), bundle))
}

fn password() -> std::result::Result<String, getrandom::Error> {
    let mut bytes = [0_u8; 24];
    getrandom::fill(&mut bytes)?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}
