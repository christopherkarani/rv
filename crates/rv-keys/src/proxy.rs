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
//!
//! There are two doors. Most programs come through the first: they take the
//! proxy and the run's certificate from their environment. The second is a
//! plain address on this machine, `http://127.0.0.1:PORT/<password>/<host>/…`,
//! for programs that ask the system which certificates to trust, as those
//! written in Go do on a Mac. Both lead to the same code.

use std::collections::HashMap;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use rustls::pki_types::CertificateDer;
use rv_core::{Error, Result};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::oneshot;

use crate::authority::Authority;
use crate::follow::Lent;
use crate::{Lending, Site, trust};

mod connect;
mod names;
mod serve;
mod socket;
mod upstream;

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
    /// Why rv kept the keys to itself, when it did.
    pub refused: Option<String>,
}

/// Told about every use of a key.
pub type OnUse = Arc<dyn Fn(Use) + Send + Sync>;

/// Told the host of every connection that a box opens through the proxy,
/// with a key or without one.
pub type OnReach = Arc<dyn Fn(&str) + Send + Sync>;

/// A connection from a box to a [`Room`].
pub type Visitor = Box<dyn Stream>;

/// What goes both ways.
pub trait Stream: AsyncRead + AsyncWrite + Send + Unpin {}

impl<S: AsyncRead + AsyncWrite + Send + Unpin> Stream for S {}

/// Who answers at a name that leads to rv itself. It must not wait: the
/// visitor is its own from then on.
pub type Room = Arc<dyn Fn(Visitor) + Send + Sync>;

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
    names: Option<SocketAddr>,
    password: String,
    bundle: String,
    /// Of the key it answers with, when it lends any.
    hash: Option<String>,
    stop: Option<oneshot::Sender<()>>,
    thread: Option<std::thread::JoinHandle<()>>,
}

/// What the connections share.
struct Shared {
    lent: Lent,
    authority: Authority,
    outside: Arc<rustls::ClientConfig>,
    addresses: HashMap<String, SocketAddr>,
    /// For a box: the names it asked for.
    names: Option<names::Names>,
    /// Where the proxy itself listens.
    address: SocketAddr,
    password: String,
    /// The full `Proxy-Authorization` value a client must send.
    welcome: String,
    on_use: OnUse,
    on_reach: Option<OnReach>,
}

impl Proxy {
    /// Starts a proxy on a free port of this machine, for these loans.
    ///
    /// # Errors
    ///
    /// When the port, the random password or the run's certificate cannot be
    /// made.
    pub fn start(loans: impl Into<Lending>, on_use: OnUse, world: Outside) -> Result<Self> {
        Self::begin(loans.into(), on_use, world, None, None)
    }

    /// The same for a box. It also answers the box's questions for names, at
    /// [`Proxy::names`], and leads to the internet only: never to this
    /// computer or its network. The names in `rooms` lead to rv itself.
    ///
    /// # Errors
    ///
    /// As [`Proxy::start`].
    pub fn start_for_box(
        loans: impl Into<Lending>,
        on_use: OnUse,
        world: Outside,
        rooms: HashMap<String, Room>,
    ) -> Result<Self> {
        Self::begin(loans.into(), on_use, world, Some(rooms), None)
    }

    /// As [`Proxy::start_for_box`], and `on_reach` hears the host of each
    /// connection the box opens, so that rv can say which sites it reached.
    ///
    /// # Errors
    ///
    /// As [`Proxy::start`].
    pub fn start_for_box_reaching(
        loans: impl Into<Lending>,
        on_use: OnUse,
        world: Outside,
        rooms: HashMap<String, Room>,
        on_reach: OnReach,
    ) -> Result<Self> {
        Self::begin(loans.into(), on_use, world, Some(rooms), Some(on_reach))
    }

    fn begin(
        lending: Lending,
        on_use: OnUse,
        world: Outside,
        rooms: Option<HashMap<String, Room>>,
        on_reach: Option<OnReach>,
    ) -> Result<Self> {
        let failed = |what: &str, why: &dyn std::fmt::Display| {
            Error::NotHere(format!("rv could not {what}: {why}"))
        };
        let loans = lending.loans();
        let lends = !loans.is_empty();
        let hosts = loans.iter().flat_map(|l| &l.key.sites).map(|s| s.host.clone());
        let authority =
            Authority::new(hosts).map_err(|e| failed("make this run's certificate", &e))?;
        let hash = lends.then(|| authority.hash());
        let (outside, bundle) = trusted(world.more_roots, &authority.certificate)
            .map_err(|e| failed("set up secure connections", &e))?;
        let password = password().map_err(|e| failed("make a password", &e))?;
        let listener = std::net::TcpListener::bind((Ipv4Addr::LOCALHOST, 0))
            .and_then(|l| l.set_nonblocking(true).map(|()| l))
            .map_err(|e| failed("open a port", &e))?;
        let address = listener.local_addr().map_err(|e| failed("open a port", &e))?;
        let asked = rooms.is_some().then(names::listen).transpose();
        let asked = asked.map_err(|e| failed("open a port for names", &e))?;
        let names = asked.as_ref().and_then(|(udp, _)| udp.local_addr().ok());
        let shared = Arc::new(Shared {
            lent: lending.into(),
            authority,
            outside,
            addresses: world.addresses,
            names: rooms.map(names::Names::new),
            address,
            password: password.clone(),
            welcome: serve::basic("rv", &password),
            on_use,
            on_reach,
        });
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
                    let for_names = Arc::clone(&shared);
                    let answers = async move {
                        if let (Some(asked), Some(names)) = (asked, &for_names.names) {
                            let _ = names::serve(asked, names).await;
                        }
                        std::future::pending::<()>().await;
                    };
                    tokio::select! {
                        () = serve::accept(listener, shared) => {}
                        () = answers => {}
                        _ = stopped => {}
                    }
                });
                runtime.shutdown_background();
            })
            .map_err(|e| failed("start its proxy", &e))?;
        let (stop, thread) = (Some(stop), Some(thread));
        Ok(Self { address, names, password, bundle, hash, stop, thread })
    }

    /// Where it listens. Always `127.0.0.1`.
    #[must_use]
    pub const fn address(&self) -> SocketAddr {
        self.address
    }

    /// Where a box asks for names, over UDP and TCP. `None` for `rv run`,
    /// whose program asks the system.
    #[must_use]
    pub const fn names(&self) -> Option<SocketAddr> {
        self.names
    }

    /// The address with this run's password, for `HTTPS_PROXY`.
    #[must_use]
    pub fn url(&self) -> String {
        format!("http://rv:{}@{}", self.password, self.address)
    }

    /// The second door to a site: a plain address that works without this
    /// run's certificate, and only for sites a lent key belongs to.
    #[must_use]
    pub fn door(&self, site: &Site) -> String {
        format!("http://{}/{}/{site}", self.address, self.password)
    }

    /// This run's password, for a box that connects on the agent's behalf.
    #[must_use]
    pub fn password(&self) -> &str {
        &self.password
    }

    /// The hash of the public key that the proxy answers with at the sites of
    /// lent keys, for Chromium, which has a list of certificates of its own.
    #[must_use]
    pub fn own_key_hash(&self) -> Option<&str> {
        self.hash.as_deref()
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

/// What rv trusts for its own connections, and the certificates file for the
/// program. The two differ on purpose: see [`trust`].
fn trusted(
    more: Vec<CertificateDer<'static>>,
    own: &str,
) -> std::result::Result<(Arc<rustls::ClientConfig>, String), Failure> {
    let mut trusted = trust::by_this_computer()?;
    trusted.extend(more);
    let mut roots = rustls::RootCertStore::empty();
    trusted.retain(|certificate| roots.add(certificate.clone()).is_ok());
    if roots.is_empty() {
        return Err("this computer has no list of certificates to trust".into());
    }
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let mut config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()?
        .with_root_certificates(roots)
        .with_no_client_auth();
    config.alpn_protocols = vec![b"http/1.1".to_vec()];

    let theirs = trust::by_the_environment();
    trusted.extend(
        theirs.into_iter().filter(|c| rustls::RootCertStore::empty().add(c.clone()).is_ok()),
    );
    trusted.sort_by(|a, b| a.as_ref().cmp(b.as_ref()));
    trusted.dedup();
    Ok((Arc::new(config), trust::as_text(&trusted) + own))
}

fn password() -> std::result::Result<String, getrandom::Error> {
    let mut bytes = [0_u8; 24];
    getrandom::fill(&mut bytes)?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}
