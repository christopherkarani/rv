//! Connections from the program: who may use the proxy, and which way each one
//! goes.

use std::convert::Infallible;
use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll, ready};
use std::time::Duration;

use base64::Engine as _;
use hyper::body::Incoming;
use hyper::header::{self, HeaderValue};
use hyper::http::uri::PathAndQuery;
use hyper::service::service_fn;
use hyper::{Method, Request, StatusCode, Uri};
use hyper_util::rt::{TokioIo, TokioTimer};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt as _, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio::time::timeout;
use tokio_rustls::LazyConfigAcceptor;

use super::connect::{PATIENCE, connect};
use super::upstream::{Answer, MOST_HEADERS, Upstream, names_only, say};
use super::{Failure, Shared, Use};
use crate::Site;

/// The longest the start of a request may be, headers included.
const LONGEST_HEAD: usize = 64 * 1024;

/// How long a program may leave a connection open without asking anything.
const IDLE: Duration = Duration::from_secs(5 * 60);

/// The `Authorization` value for a name and password.
pub(super) fn basic(user: &str, password: &str) -> String {
    let text = format!("{user}:{password}");
    format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(text))
}

pub(super) async fn accept(listener: std::net::TcpListener, shared: Arc<Shared>) {
    let Ok(listener) = tokio::net::TcpListener::from_std(listener) else { return };
    loop {
        match listener.accept().await {
            Ok((stream, _)) => {
                // Small TLS records and delayed acknowledgements otherwise
                // cost 40 ms on every request.
                let _ = stream.set_nodelay(true);
                tokio::spawn(client(stream, Arc::clone(&shared)));
            }
            // Out of file handles, most likely. Give the others time to end.
            Err(_) => tokio::time::sleep(Duration::from_millis(50)).await,
        }
    }
}

/// How rv reads requests, from the program or inside a tunnel.
fn reader() -> hyper::server::conn::http1::Builder {
    let mut reader = hyper::server::conn::http1::Builder::new();
    reader
        .timer(TokioTimer::new())
        .header_read_timeout(IDLE)
        .max_headers(MOST_HEADERS)
        .max_header_size(LONGEST_HEAD);
    reader
}

/// One connection from a program.
async fn client(stream: TcpStream, shared: Arc<Shared>) {
    let last = Arc::new(Mutex::new(None));
    let service = service_fn(move |request| {
        let (shared, last) = (Arc::clone(&shared), Arc::clone(&last));
        async move { Ok::<_, Infallible>(front(request, shared, &last).await) }
    });
    let _ = reader().serve_connection(TokioIo::new(stream), service).with_upgrades().await;
}

/// Where the last request on a connection went. The next mostly goes there
/// too, and can use the same way.
type Last = Mutex<Option<Arc<Upstream>>>;

/// Decides what a request to the proxy itself is: the second door, a tunnel,
/// or one to pass on.
async fn front(mut request: Request<Incoming>, shared: Arc<Shared>, last: &Last) -> Answer {
    // Some programs send a request for this address through the proxy, too.
    let to_us = shared.address.to_string();
    if request.uri().authority().is_none_or(|a| a.as_str() == to_us)
        && request.method() != Method::CONNECT
    {
        let Some((site, rest)) = shared.behind_the_door(request.uri()) else {
            return say(StatusCode::NOT_FOUND, "This address serves one rv run.\n");
        };
        if !shared.lent.last().iter().any(|loan| loan.belongs_to(&site.0, site.1)) {
            let text = format!("rv: no key of this run belongs to {}.\n", site.0);
            return say(StatusCode::NOT_FOUND, &text);
        }
        *request.uri_mut() = rest.into();
        let door = format!("/{}/{}", shared.password, Site { host: site.0.clone(), port: site.1 });
        let mut answer = send(request, site, true, shared, last).await;
        keep_behind(&door, &to_us, &mut answer);
        return answer;
    }

    let welcome = request.headers().get(header::PROXY_AUTHORIZATION);
    if !welcome.is_some_and(|sent| same(sent.as_bytes(), shared.welcome.as_bytes())) {
        let text = "This proxy serves one rv run.\n";
        let mut answer = say(StatusCode::PROXY_AUTHENTICATION_REQUIRED, text);
        let ask = HeaderValue::from_static("Basic realm=\"rv\"");
        answer.headers_mut().insert(header::PROXY_AUTHENTICATE, ask);
        return answer;
    }
    if request.method() == Method::CONNECT {
        return open_tunnel(request, shared).await;
    }
    // `GET http://site/path`, from a program that sends everything here.
    // Without encryption no key goes along: [`Upstream`] sees to that. Some
    // send `https://` this way too.
    let secure = request.uri().scheme_str() == Some("https");
    let site = request.uri().host().map(|host| {
        let port = request.uri().port_u16().unwrap_or(if secure { 443 } else { 80 });
        (host.to_ascii_lowercase(), port)
    });
    match site {
        Some(site) => send(request, site, secure, shared, last).await,
        None => say(StatusCode::BAD_REQUEST, "rv: this request names no site.\n"),
    }
}

/// Turns a redirect within the site into one that goes through the same door,
/// for a program that cannot use the other one.
fn keep_behind(door: &str, to_us: &str, answer: &mut Answer) {
    let Some(to) = answer.headers().get(header::LOCATION).and_then(|v| v.to_str().ok()) else {
        return;
    };
    let site = door.rsplit('/').next().unwrap_or("");
    let within = to.strip_prefix("https://").and_then(|rest| rest.strip_prefix(site));
    let path = match within {
        Some(path) if path.is_empty() || path.starts_with(['/', '?']) => path,
        _ if to.starts_with('/') && !to.starts_with("//") => to,
        _ => return,
    };
    if let Ok(to) = HeaderValue::from_str(&format!("http://{to_us}{door}{path}")) {
        answer.headers_mut().insert(header::LOCATION, to);
    }
}

async fn send(
    request: Request<Incoming>,
    site: (String, u16),
    secure: bool,
    shared: Arc<Shared>,
    last: &Last,
) -> Answer {
    let mut last = last.lock().await;
    let upstream = match last.take() {
        Some(upstream) if upstream.is(&site.0, site.1, secure) => upstream,
        _ => {
            let wanted = format!("{}:{}", site.0, site.1);
            Arc::new(Upstream::new(site, wanted, secure, None, shared))
        }
    };
    *last = Some(Arc::clone(&upstream));
    drop(last);
    upstream.answer(request).await
}

impl Shared {
    /// Reads `/<password>/<host>/rest`, the second door. `None` when the
    /// password is wrong.
    fn behind_the_door(&self, uri: &Uri) -> Option<((String, u16), PathAndQuery)> {
        let text = uri.path_and_query()?.as_str().strip_prefix('/')?;
        let (password, text) = text.split_once('/')?;
        if !same(password.as_bytes(), self.password.as_bytes()) {
            return None;
        }
        let end = text.find(['/', '?']).unwrap_or(text.len());
        let (site, rest) = text.split_at(end);
        let (host, port) = match site.split_once(':') {
            None => (site, 443),
            Some((host, port)) => (host, port.parse().ok()?),
        };
        let slash = if rest.starts_with('/') { "" } else { "/" };
        Some(((host.to_ascii_lowercase(), port), format!("{slash}{rest}").parse().ok()?))
    }
}

/// `CONNECT host:port`. The way there is opened first, so that a program
/// hears about a site that does not answer as it would without rv.
async fn open_tunnel(mut request: Request<Incoming>, shared: Arc<Shared>) -> Answer {
    let wanted = request.uri().authority().map(ToString::to_string);
    let wanted = match &shared.names {
        Some(names) => wanted.map(|wanted| names.meant(&wanted)),
        None => wanted,
    };
    let Some((wanted, (named, port))) = wanted.and_then(|w| Some((w.clone(), place(&w)?))) else {
        return say(StatusCode::BAD_REQUEST, "rv: this names no site.\n");
    };
    if let Some(room) = shared.names.as_ref().and_then(|names| names.room(&named)).cloned() {
        let upgrade = hyper::upgrade::on(&mut request);
        tokio::spawn(async move {
            if let Ok(visitor) = upgrade.await {
                room(Box::new(TokioIo::new(visitor)));
            }
        });
        return say(StatusCode::OK, "");
    }
    let outside = match connect(&wanted, &shared).await {
        Ok(outside) => outside,
        Err(why) => {
            return say(StatusCode::BAD_GATEWAY, &format!("rv: No way to {named}: {why}.\n"));
        }
    };
    if let Some(on_reach) = &shared.on_reach {
        on_reach(&named);
    }
    let upgrade = hyper::upgrade::on(&mut request);
    tokio::spawn(async move {
        if let Ok(open) = upgrade.await {
            // A failure here ends the connection; the program sees it as the
            // network failing.
            let _ = tunnel(TokioIo::new(open), outside, wanted, (named, port), shared).await;
        }
    });
    say(StatusCode::OK, "")
}

fn place(wanted: &str) -> Option<(String, u16)> {
    let (host, port) = wanted.rsplit_once(':')?;
    Some((host.to_ascii_lowercase(), port.parse().ok()?))
}

/// Passes a tunnel through, or opens it when a lent key belongs to its host.
async fn tunnel<S>(
    inside: S,
    outside: TcpStream,
    wanted: String,
    (named, port): (String, u16),
    shared: Arc<Shared>,
) -> Result<(), Failure>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    if !shared.lent.last().iter().flat_map(|l| &l.key.sites).any(|s| s.port == port) {
        return pass(inside, outside, &[]).await;
    }

    // The name comes from the TLS greeting, because a program may ask by
    // address. The greeting is recorded, to be replayed if the tunnel is only
    // passed on.
    let recorder = Recorder { inside, heard: Vec::new(), recording: true };
    let mut acceptor = LazyConfigAcceptor::new(rustls::server::Acceptor::default(), recorder);
    let Ok(Ok(mut greeting)) = timeout(PATIENCE, &mut acceptor).await else {
        // Not TLS, or a program that waits to be greeted. A key never travels
        // that way.
        let io = acceptor.take_io().ok_or("gone")?;
        return pass(io.inside, outside, &io.heard).await;
    };
    let host = greeting.client_hello().server_name().unwrap_or(&named).to_ascii_lowercase();
    if !shared.lent.last().iter().any(|loan| loan.belongs_to(&host, port)) {
        let io = greeting.io;
        return pass(io.inside, outside, &io.heard).await;
    }

    greeting.io.stop_recording();
    let accepting = greeting.into_stream(shared.authority.answer_as(&host)?);
    let inside = match timeout(PATIENCE, accepting).await? {
        Ok(inside) => inside,
        Err(why) => {
            shared.not_trusted(&host, port, &why);
            return Err(why.into());
        }
    };
    let upstream = Upstream::new((host, port), wanted, true, Some(outside), shared);
    let upstream = Arc::new(upstream);
    let service = service_fn(move |request: Request<Incoming>| {
        let to = Arc::clone(&upstream);
        async move {
            if !names_only(request.uri(), request.headers(), &to.host, to.port) {
                let text = "rv: this request names another site than its connection.\n";
                return Ok::<_, Infallible>(say(StatusCode::MISDIRECTED_REQUEST, text));
            }
            Ok(to.answer(request).await)
        }
    });
    reader().serve_connection(TokioIo::new(inside), service).with_upgrades().await?;
    Ok(())
}

impl Shared {
    /// Tells the run that its program turned the run's certificate down. The
    /// program only says that the connection failed.
    fn not_trusted(&self, host: &str, port: u16, why: &io::Error) {
        let said_so = why.get_ref().and_then(|e| e.downcast_ref::<rustls::Error>());
        if !matches!(said_so, Some(rustls::Error::AlertReceived(_))) {
            return;
        }
        let lent = self.lent.last();
        let loans = lent.iter().filter(|loan| loan.belongs_to(host, port));
        (self.on_use)(Use {
            keys: loans.map(|loan| loan.key.name.clone()).collect(),
            host: host.to_owned(),
            method: "CONNECT".to_owned(),
            path: String::new(),
            status: None,
            scrubbed: 0,
            refused: Some(format!(
                "The program does not trust this run's certificate, so it could not talk to {host}."
            )),
        });
    }
}

async fn pass<S>(mut inside: S, mut outside: TcpStream, heard: &[u8]) -> Result<(), Failure>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    outside.write_all(heard).await?;
    tokio::io::copy_bidirectional(&mut inside, &mut outside).await?;
    Ok(())
}

/// Compares without telling how much was right.
fn same(left: &[u8], right: &[u8]) -> bool {
    left.len() == right.len() && left.iter().zip(right).fold(0, |all, (l, r)| all | (l ^ r)) == 0
}

/// A stream that remembers what it has read so far.
struct Recorder<S> {
    inside: S,
    heard: Vec<u8>,
    recording: bool,
}

impl<S> Recorder<S> {
    fn stop_recording(&mut self) {
        self.recording = false;
        self.heard = Vec::new();
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for Recorder<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buffer.filled().len();
        ready!(Pin::new(&mut self.inside).poll_read(cx, buffer))?;
        if self.recording {
            let heard = buffer.filled().get(before..).unwrap_or(&[]).to_vec();
            self.heard.extend(heard);
        }
        Poll::Ready(Ok(()))
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for Recorder<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        bytes: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inside).poll_write(cx, bytes)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inside).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inside).poll_shutdown(cx)
    }
}
