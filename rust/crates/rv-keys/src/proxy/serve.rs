//! Connections: who may use the proxy, which ones are opened, and the swap.

use std::convert::Infallible;
use std::io;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll, ready};
use std::time::Duration;

use base64::Engine as _;
use http_body_util::combinators::UnsyncBoxBody;
use http_body_util::{BodyExt as _, Full};
use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1::SendRequest;
use hyper::header::{self, HeaderValue};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use rustls::pki_types::ServerName;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt as _, ReadBuf};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio_rustls::{LazyConfigAcceptor, TlsConnector};

use super::{Failure, Shared, Use};
use crate::scrub::Scrubber;
use crate::{Loan, swap};

/// How long a client may take to say which host it wants, and a host to
/// answer a connection.
const PATIENCE: Duration = Duration::from_secs(20);

type Answer = Response<UnsyncBoxBody<Bytes, hyper::Error>>;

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

/// One connection from a program: it must sign in, then asks for a tunnel.
async fn client(stream: TcpStream, shared: Arc<Shared>) {
    let service = service_fn(move |mut request: Request<Incoming>| {
        let shared = Arc::clone(&shared);
        async move {
            let welcome = request.headers().get(header::PROXY_AUTHORIZATION);
            if !welcome.is_some_and(|sent| same(sent.as_bytes(), shared.welcome.as_bytes())) {
                let mut answer =
                    say(StatusCode::PROXY_AUTHENTICATION_REQUIRED, "This proxy serves one rv run.");
                let ask = HeaderValue::from_static("Basic realm=\"rv\"");
                answer.headers_mut().insert(header::PROXY_AUTHENTICATE, ask);
                return Ok::<_, Infallible>(answer);
            }
            if request.method() != Method::CONNECT {
                // Lane C: plain http:// requests, and the base-address door
                // for programs that cannot trust a run's certificate.
                return Ok(say(StatusCode::NOT_IMPLEMENTED, "Use https."));
            }
            let Some(wanted) = request.uri().authority().map(ToString::to_string) else {
                return Ok(say(StatusCode::BAD_REQUEST, "No host."));
            };
            let upgrade = hyper::upgrade::on(&mut request);
            tokio::spawn(async move {
                if let Ok(open) = upgrade.await {
                    // A failure here ends the connection; the program sees
                    // it as the network failing.
                    let _ = tunnel(TokioIo::new(open), &wanted, shared).await;
                }
            });
            Ok(say(StatusCode::OK, ""))
        }
    });
    let _ = hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .serve_connection(TokioIo::new(stream), service)
        .with_upgrades()
        .await;
}

/// Passes a tunnel through, or opens it when a lent key belongs to its host.
async fn tunnel<S>(inside: S, wanted: &str, shared: Arc<Shared>) -> Result<(), Failure>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (named, port) = wanted.rsplit_once(':').ok_or("no port")?;
    let port: u16 = port.parse()?;
    let keys_use_port = shared.loans.iter().flat_map(|l| &l.key.sites).any(|s| s.port == port);
    if !keys_use_port {
        return pass(inside, &[], wanted, &shared).await;
    }

    // A box asks by address, so the name comes from the TLS greeting. The
    // greeting is recorded, to be replayed if the tunnel is only passed on.
    let recorder = Recorder { inside, heard: Vec::new(), recording: true };
    let mut acceptor = LazyConfigAcceptor::new(rustls::server::Acceptor::default(), recorder);
    let greeting = tokio::time::timeout(PATIENCE, &mut acceptor).await?;
    let Ok(greeting) = greeting else {
        // Not TLS. A key never travels that way.
        let io = acceptor.take_io().ok_or("gone")?;
        return pass(io.inside, &io.heard, wanted, &shared).await;
    };
    let host = greeting.client_hello().server_name().unwrap_or(named).to_ascii_lowercase();
    let loans: Vec<Loan> = shared
        .loans
        .iter()
        .filter(|l| l.key.sites.iter().any(|s| s.host == host && s.port == port))
        .cloned()
        .collect();
    if loans.is_empty() {
        let io = greeting.io;
        return pass(io.inside, &io.heard, wanted, &shared).await;
    }

    let mut greeting = greeting;
    greeting.io.stop_recording();
    let inside = greeting.into_stream(shared.authority.answer_as(&host)?).await?;
    let one =
        Arc::new(Opened { host, wanted: wanted.to_owned(), loans, shared, open: Mutex::default() });
    let service = service_fn(move |request| {
        let one = Arc::clone(&one);
        async move { Ok::<_, Infallible>(one.answer(request).await) }
    });
    hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .serve_connection(TokioIo::new(inside), service)
        .await?;
    Ok(())
}

async fn pass<S>(mut inside: S, heard: &[u8], wanted: &str, shared: &Shared) -> Result<(), Failure>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let mut outside = connect(wanted, shared).await?;
    outside.write_all(heard).await?;
    tokio::io::copy_bidirectional(&mut inside, &mut outside).await?;
    Ok(())
}

async fn connect(wanted: &str, shared: &Shared) -> Result<TcpStream, Failure> {
    let elsewhere = shared.addresses.get(wanted);
    let connecting = async {
        match elsewhere {
            Some(address) => TcpStream::connect(address).await,
            None => TcpStream::connect(wanted).await,
        }
    };
    let stream = tokio::time::timeout(PATIENCE, connecting).await??;
    stream.set_nodelay(true)?;
    Ok(stream)
}

/// A tunnel to a key's own host.
struct Opened {
    host: String,
    wanted: String,
    loans: Vec<Loan>,
    shared: Arc<Shared>,
    open: Mutex<Option<SendRequest<Incoming>>>,
}

impl Opened {
    async fn answer(&self, mut request: Request<Incoming>) -> Answer {
        // The host inside must be the host outside, or a shared front end
        // could hand the key to someone else's site.
        let named = request.headers().get(header::HOST).and_then(|h| h.to_str().ok());
        let named = named.map(|h| h.rsplit_once(':').map_or(h, |(host, _)| host));
        if !named.is_some_and(|h| h.eq_ignore_ascii_case(&self.host)) {
            return say(StatusCode::MISDIRECTED_REQUEST, "The Host header names another host.");
        }
        let loans: Vec<&Loan> = self.loans.iter().collect();
        let mut used = Use {
            method: request.method().to_string(),
            path: request.uri().path().to_owned(),
            host: self.host.clone(),
            keys: swap::request(&mut request, &loans),
            status: None,
            scrubbed: 0,
        };
        // rv must be able to read the answer to scrub it.
        request.headers_mut().insert(header::ACCEPT_ENCODING, HeaderValue::from_static("identity"));

        let mut answer = match self.ask(request).await {
            Ok(answer) => answer,
            Err(why) => {
                (self.shared.on_use)(used);
                let text = format!("rv could not reach {}: {why}\n", self.host);
                return say(StatusCode::BAD_GATEWAY, &text);
            }
        };
        used.status = Some(answer.status().as_u16());
        let packed = answer.headers().get(header::CONTENT_ENCODING);
        if packed.is_some_and(|how| how.as_bytes() != b"identity") {
            (self.shared.on_use)(used);
            return say(
                StatusCode::BAD_GATEWAY,
                "The answer came compressed although rv asked for plain text, so rv could not \
                 check it for your key and did not pass it on.\n",
            );
        }
        let mut scrubber = Scrubber::new(&self.loans);
        for (_, value) in answer.headers_mut().iter_mut() {
            let clean = scrubber.whole(value.as_bytes());
            if clean != value.as_bytes()
                && let Ok(clean) = HeaderValue::from_bytes(&clean)
            {
                *value = clean;
            }
        }
        let on_use = Arc::clone(&self.shared.on_use);
        answer.map(|body| Scrubbed { body, scrubber, done: Some((used, on_use)) }.boxed_unsync())
    }

    /// Sends one request, over the connection the last one left open or a
    /// new one. The system's own certificate check decides whether the far
    /// end is who it says.
    async fn ask(&self, request: Request<Incoming>) -> Result<Response<Incoming>, Failure> {
        let mut open = self.open.lock().await;
        let mut kept = open.take();
        let still_open = match &mut kept {
            Some(send) => send.ready().await.is_ok(),
            None => false,
        };
        let mut send = match kept {
            Some(send) if still_open => send,
            _ => self.dial().await?,
        };
        let answer = send.send_request(request).await?;
        *open = Some(send);
        Ok(answer)
    }

    async fn dial(&self) -> Result<SendRequest<Incoming>, Failure> {
        let stream = connect(&self.wanted, &self.shared).await?;
        let name = ServerName::try_from(self.host.clone())?;
        let connector = TlsConnector::from(Arc::clone(&self.shared.outside));
        let stream = tokio::time::timeout(PATIENCE, connector.connect(name, stream)).await??;
        let (send, connection) =
            hyper::client::conn::http1::handshake(TokioIo::new(stream)).await?;
        tokio::spawn(connection);
        Ok(send)
    }
}

/// An answer's body with real values taken out as it streams.
struct Scrubbed {
    body: Incoming,
    scrubber: Scrubber,
    done: Option<(Use, super::OnUse)>,
}

impl Body for Scrubbed {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        loop {
            match ready!(Pin::new(&mut self.body).poll_frame(cx)) {
                Some(Ok(frame)) => match frame.into_data() {
                    Ok(data) => {
                        let clean = self.scrubber.next(&data);
                        if !clean.is_empty() {
                            return Poll::Ready(Some(Ok(Frame::data(clean.into()))));
                        }
                    }
                    Err(other) => return Poll::Ready(Some(Ok(other))),
                },
                Some(Err(e)) => return Poll::Ready(Some(Err(e))),
                None => {
                    let rest = self.scrubber.finish();
                    if rest.is_empty() {
                        return Poll::Ready(None);
                    }
                    return Poll::Ready(Some(Ok(Frame::data(rest.into()))));
                }
            }
        }
    }

    fn size_hint(&self) -> SizeHint {
        // Replacements are as long as what they replace. Only bytes that are
        // held back differ, and they were already counted as passed on.
        let held = self.scrubber.held() as u64;
        let inner = self.body.size_hint();
        let mut hint = SizeHint::new();
        hint.set_lower(inner.lower() + held);
        if let Some(upper) = inner.upper() {
            hint.set_upper(upper + held);
        }
        hint
    }

    fn is_end_stream(&self) -> bool {
        self.body.is_end_stream() && self.scrubber.held() == 0
    }
}

impl Drop for Scrubbed {
    fn drop(&mut self) {
        if let Some((mut used, on_use)) = self.done.take() {
            used.scrubbed = self.scrubber.found;
            on_use(used);
        }
    }
}

fn say(status: StatusCode, text: &str) -> Answer {
    let body = Full::new(Bytes::copy_from_slice(text.as_bytes()));
    let mut answer = Response::new(body.map_err(|never| match never {}).boxed_unsync());
    *answer.status_mut() = status;
    answer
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
