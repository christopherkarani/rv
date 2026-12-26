//! One request to a site, and its answer: the key goes in on the way out, and
//! comes out on the way back.

use std::pin::Pin;
use std::sync::{Arc, PoisonError};
use std::task::{Context, Poll, ready};

use http_body_util::combinators::UnsyncBoxBody;
use http_body_util::{BodyExt as _, Full, Limited};
use hyper::body::{Body, Bytes, Frame, Incoming, SizeHint};
use hyper::client::conn::http1::SendRequest;
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::http::request::Parts;
use hyper::http::uri::PathAndQuery;
use hyper::upgrade::OnUpgrade;
use hyper::{Method, Request, Response, StatusCode, Uri, Version};
use hyper_util::rt::TokioIo;
use rustls::pki_types::ServerName;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio::time::timeout;
use tokio_rustls::TlsConnector;

use super::connect::{PATIENCE, connect};
use super::{Failure, OnUse, Shared, Use, socket};
use crate::scrub::Scrubber;
use crate::{Loan, sign, swap};

/// A request's or an answer's body.
pub(super) type Whatever = UnsyncBoxBody<Bytes, hyper::Error>;
pub(super) type Answer = Response<Whatever>;

/// The largest body rv keeps in memory, which it does only to sign it.
const LARGEST_SIGNED: usize = 32 * 1024 * 1024;

/// The most headers in one message.
pub(super) const MOST_HEADERS: usize = 128;

/// Headers about one connection. Each side of rv has its own.
const HOP: [HeaderName; 11] = [
    header::CONNECTION,
    HeaderName::from_static("keep-alive"),
    HeaderName::from_static("proxy-connection"),
    header::PROXY_AUTHORIZATION,
    header::PROXY_AUTHENTICATE,
    header::TE,
    header::TRAILER,
    header::TRANSFER_ENCODING,
    header::UPGRADE,
    header::EXPECT,
    HeaderName::from_static("http2-settings"),
];

/// A site some program is talking to.
pub(super) struct Upstream {
    pub(super) host: String,
    pub(super) port: u16,
    /// Where to connect: the same, or an address a box asked for.
    wanted: String,
    /// Whether the connection is encrypted. Without that no key goes along.
    secure: bool,
    mine: std::sync::Mutex<Mine>,
    shared: Arc<Shared>,
    /// A connection that is open already, not yet encrypted.
    ready: Mutex<Option<TcpStream>>,
    /// The connection the last request left open.
    open: Mutex<Option<SendRequest<Whatever>>>,
}

/// The keys that belong to a site.
#[derive(Clone)]
struct Mine {
    /// All of the run's, to see when they are others.
    all: Arc<Vec<Loan>>,
    loans: Arc<Vec<Loan>>,
    scrubber: Scrubber,
}

impl Mine {
    fn of(all: Arc<Vec<Loan>>, host: &str, port: u16, secure: bool) -> Self {
        let mine = all.iter().filter(|loan| secure && loan.belongs_to(host, port));
        let loans: Arc<Vec<Loan>> = Arc::new(mine.cloned().collect());
        let scrubber = Scrubber::new(&*loans);
        Self { all, loans, scrubber }
    }
}

impl Upstream {
    pub(super) fn new(
        (host, port): (String, u16),
        wanted: String,
        secure: bool,
        ready: Option<TcpStream>,
        shared: Arc<Shared>,
    ) -> Self {
        let mine = std::sync::Mutex::new(Mine::of(shared.lent.last(), &host, port, secure));
        let (ready, open) = (Mutex::new(ready), Mutex::default());
        Self { host, port, wanted, secure, mine, shared, ready, open }
    }

    /// The site's keys as they are now: a person may have changed them since
    /// the last request. `None` when rv cannot tell.
    async fn mine(&self) -> Option<Mine> {
        let shared = Arc::clone(&self.shared);
        let all = if shared.lent.can_change() && self.secure {
            // The store may take its time.
            tokio::task::spawn_blocking(move || shared.lent.now()).await.ok()??
        } else {
            shared.lent.last()
        };
        let mut mine = self.mine.lock().unwrap_or_else(PoisonError::into_inner);
        if !Arc::ptr_eq(&all, &mine.all) {
            *mine = Mine::of(all, &self.host, self.port, self.secure);
        }
        Some(mine.clone())
    }

    /// Whether this is the same place.
    pub(super) fn is(&self, host: &str, port: u16, secure: bool) -> bool {
        self.host == host && self.port == port && self.secure == secure
    }

    /// Sends a request on, with the keys in it, and answers with what the site
    /// says, without them.
    pub(super) async fn answer(&self, mut request: Request<Incoming>) -> Answer {
        // CONNECT would open a tunnel rv cannot look into. The other two ask
        // the site to send everything back, the key included.
        if matches!(request.method().as_str(), "CONNECT" | "TRACE" | "TRACK") {
            return say(
                StatusCode::METHOD_NOT_ALLOWED,
                "rv does not pass this kind of request on.\n",
            );
        }
        let socket = asks_for_socket(request.headers()).then(|| hyper::upgrade::on(&mut request));
        let (mut parts, body) = request.into_parts();
        let empty = body.size_hint().exact() == Some(0);
        let Some(mine) = self.mine().await else {
            let why = "rv could not see which keys you have now, so it sent nothing.".to_owned();
            return self.refuse(StatusCode::BAD_GATEWAY, why, self.used(&parts));
        };
        self.tidy(&mut parts, empty, socket.is_some(), !mine.loans.is_empty());

        let mut used = self.used(&parts);
        used.keys = swap::request(&mut parts, &self.host, &mine.loans);
        let body = match self.signed(&mut parts, body, &mut used, &mine.loans).await {
            Ok(body) => body,
            Err((status, why)) => return self.refuse(status, why, used),
        };
        let answer = match self.ask(Request::from_parts(parts, body)).await {
            Ok(answer) => answer,
            Err(why) => {
                let why = self.unreachable(why.as_ref());
                return self.refuse(StatusCode::BAD_GATEWAY, why, used);
            }
        };
        used.status = Some(answer.status().as_u16());
        if let Some(why) = (!mine.loans.is_empty())
            .then(|| self.unreadable(&answer, used.method == "HEAD", socket.is_some()))
            .flatten()
        {
            return self.refuse(StatusCode::BAD_GATEWAY, why, used);
        }
        self.clean(answer, socket, used, mine)
    }

    /// What the log will hold. The path is as the program wrote it, with a
    /// stand-in where the key goes.
    fn used(&self, parts: &Parts) -> Use {
        Use {
            keys: Vec::new(),
            host: self.host.clone(),
            method: parts.method.to_string(),
            path: parts.uri.path().to_owned(),
            status: None,
            scrubbed: 0,
            refused: None,
        }
    }

    /// Writes the request the way rv sends it: to this site, over a
    /// connection of its own, asking for an answer rv can read.
    fn tidy(&self, parts: &mut Parts, empty: bool, socket: bool, lends: bool) {
        // `GET https://other.site/ HTTP/1.1` would ask this site for another.
        let origin = parts.uri.path_and_query().cloned();
        parts.uri = origin.unwrap_or(PathAndQuery::from_static("/")).into();
        parts.version = Version::HTTP_11;
        let headers = &mut parts.headers;
        drop_hop_headers(headers);
        // How long the body is comes from how it was read, not from what a
        // header says about it.
        headers.remove(header::CONTENT_LENGTH);
        if empty && [Method::POST, Method::PUT, Method::PATCH].contains(&parts.method) {
            headers.insert(header::CONTENT_LENGTH, HeaderValue::from_static("0"));
        }
        let usual = if self.secure { 443 } else { 80 };
        let host = if self.port == usual {
            HeaderValue::from_str(&self.host)
        } else {
            HeaderValue::from_str(&format!("{}:{}", self.host, self.port))
        };
        headers.remove(header::HOST);
        headers.extend(host.ok().map(|host| (header::HOST, host)));
        if lends {
            headers.insert(header::ACCEPT_ENCODING, HeaderValue::from_static("identity"));
            headers.remove(header::SEC_WEBSOCKET_EXTENSIONS);
        }
        if socket {
            headers.insert(header::CONNECTION, HeaderValue::from_static("Upgrade"));
            headers.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
        }
    }

    /// Signs the request again when a stand-in of an AWS key signed it.
    async fn signed(
        &self,
        parts: &mut Parts,
        body: Incoming,
        used: &mut Use,
        loans: &[Loan],
    ) -> Result<Whatever, (StatusCode, String)> {
        let no = |why: String| (StatusCode::FORBIDDEN, why);
        let Some(order) = sign::order(parts, &self.host, loans).map_err(no)? else {
            return Ok(Untrailed(body).boxed_unsync());
        };
        used.keys.push(order.key().to_owned());
        let host = parts.headers.get(header::HOST).and_then(|h| h.to_str().ok());
        let host = host.unwrap_or(&self.host).to_owned();
        if order.hash.is_some() {
            order.sign(parts, &host, b"").map_err(no)?;
            return Ok(Untrailed(body).boxed_unsync());
        }
        let whole = Limited::new(body, LARGEST_SIGNED).collect().await.map_err(|_| {
            let why = "This request is too large for rv to sign, or it broke off.".to_owned();
            (StatusCode::PAYLOAD_TOO_LARGE, why)
        })?;
        let whole = whole.to_bytes();
        order.sign(parts, &host, &whole).map_err(no)?;
        Ok(Full::new(whole).map_err(|never| match never {}).boxed_unsync())
    }

    /// Why rv cannot check an answer for the key, if it cannot.
    fn unreadable<B>(&self, answer: &Response<B>, bodiless: bool, socket: bool) -> Option<String> {
        if answer.status() == StatusCode::SWITCHING_PROTOCOLS {
            let to = answer.headers().get(header::UPGRADE).and_then(|v| v.to_str().ok());
            let is_socket = socket
                && to.is_some_and(|to| to.trim().eq_ignore_ascii_case("websocket"))
                && !answer.headers().contains_key(header::SEC_WEBSOCKET_EXTENSIONS);
            return (!is_socket)
                .then(|| format!("{} wants to go on in a way rv cannot read.", self.host));
        }
        let without = [StatusCode::NO_CONTENT, StatusCode::NOT_MODIFIED];
        if bodiless || without.contains(&answer.status()) {
            return None;
        }
        let plain = |name, word| {
            let all = answer.headers().get_all(name).iter();
            let mut words = all.flat_map(|v| v.as_bytes().split(|b| *b == b','));
            words.all(|w| w.trim_ascii().is_empty() || w.trim_ascii().eq_ignore_ascii_case(word))
        };
        let readable = plain(header::CONTENT_ENCODING, b"identity".as_slice())
            && plain(header::TRANSFER_ENCODING, b"chunked");
        (!readable).then(|| {
            "The answer came compressed although rv asked for plain text, so rv could not check \
             it for your key and did not pass it on."
                .to_owned()
        })
    }

    /// Takes the keys out of an answer, whose body goes on as it comes.
    fn clean(
        &self,
        mut answer: Response<Incoming>,
        socket: Option<OnUpgrade>,
        mut used: Use,
        mine: Mine,
    ) -> Answer {
        let switched = answer.status() == StatusCode::SWITCHING_PROTOCOLS;
        let api = switched.then(|| hyper::upgrade::on(&mut answer));
        let mut scrubber = mine.scrubber;
        let (mut parts, body) = answer.into_parts();
        // The words after the status number, which may hold anything.
        parts.extensions.clear();
        parts.version = Version::HTTP_11;
        drop_hop_headers(&mut parts.headers);
        for value in parts.headers.values_mut() {
            let clean = scrubber.whole(value.as_bytes());
            if clean != value.as_bytes()
                && let Ok(clean) = HeaderValue::from_bytes(&clean)
            {
                *value = clean;
            }
        }
        let on_use = Arc::clone(&self.shared.on_use);
        if let (Some(program), Some(api)) = (socket, api) {
            parts.headers.insert(header::CONNECTION, HeaderValue::from_static("Upgrade"));
            parts.headers.insert(header::UPGRADE, HeaderValue::from_static("websocket"));
            tokio::spawn(async move {
                used.scrubbed = socket::relay(program, api, scrubber).await.unwrap_or(0);
                on_use(used);
            });
            return Response::from_parts(parts, nothing());
        }
        if mine.loans.is_empty() {
            return Response::from_parts(parts, Untrailed(body).boxed_unsync());
        }
        let done = Some((used, on_use));
        Response::from_parts(parts, Scrubbed { body, scrubber, done }.boxed_unsync())
    }

    /// Sends one request, over the connection the last one left open or a
    /// new one. The system's own certificate check decides whether the far
    /// end is who it says.
    async fn ask(&self, mut request: Request<Whatever>) -> Result<Response<Incoming>, Failure> {
        let mut open = self.open.lock().await;
        if let Some(mut send) = open.take()
            && send.ready().await.is_ok()
        {
            match send.try_send_request(request).await {
                Ok(answer) => {
                    *open = Some(send);
                    return Ok(answer);
                }
                // The site hung up while the connection was idle. When none of
                // the request had left, it can go over a new one.
                Err(mut failed) => match failed.take_message() {
                    Some(unsent) => request = unsent,
                    None => return Err(failed.into_error().into()),
                },
            }
        }
        let mut send = self.dial().await?;
        let answer = send.send_request(request).await?;
        *open = Some(send);
        Ok(answer)
    }

    async fn dial(&self) -> Result<SendRequest<Whatever>, Failure> {
        let ready = self.ready.lock().await.take();
        let stream = match ready {
            Some(stream) => stream,
            None => connect(&self.wanted, &self.shared).await?,
        };
        if !self.secure {
            return speak(stream).await;
        }
        let name = ServerName::try_from(self.host.clone())?;
        let connector = TlsConnector::from(Arc::clone(&self.shared.outside));
        speak(timeout(PATIENCE, connector.connect(name, stream)).await??).await
    }

    /// Why the site gave no answer, in words.
    fn unreachable(&self, why: &(dyn std::error::Error + 'static)) -> String {
        let certificate = why
            .downcast_ref::<std::io::Error>()
            .and_then(|e| e.get_ref()?.downcast_ref::<rustls::Error>())
            .filter(|e| matches!(e, rustls::Error::InvalidCertificate(_)));
        match certificate {
            Some(e) => format!("{} could not prove who it is, so rv sent nothing: {e}.", self.host),
            None => format!("No answer from {}: {why}.", self.host),
        }
    }

    fn lends(&self) -> bool {
        !self.mine.lock().unwrap_or_else(PoisonError::into_inner).loans.is_empty()
    }

    fn refuse(&self, status: StatusCode, why: String, mut used: Use) -> Answer {
        let answer = say(status, &format!("rv: {why}\n"));
        if !used.keys.is_empty() || self.lends() {
            used.refused = Some(why);
            (self.shared.on_use)(used);
        }
        answer
    }
}

async fn speak(
    stream: impl AsyncRead + AsyncWrite + Unpin + Send + 'static,
) -> Result<SendRequest<Whatever>, Failure> {
    let (send, connection) = hyper::client::conn::http1::Builder::new()
        .max_headers(MOST_HEADERS)
        .handshake(TokioIo::new(stream))
        .await?;
    tokio::spawn(connection.with_upgrades());
    Ok(send)
}

/// `Connection: Upgrade` and `Upgrade: websocket`. Any other way to go on
/// would be one rv cannot read.
fn asks_for_socket(headers: &HeaderMap) -> bool {
    let has = |name, word: &str| {
        let all = headers.get_all(name).iter().filter_map(|v| v.to_str().ok());
        all.flat_map(|v| v.split(',')).any(|w| w.trim().eq_ignore_ascii_case(word))
    };
    has(header::CONNECTION, "upgrade") && has(header::UPGRADE, "websocket")
}

/// Takes out what belongs to one connection, and what `Connection` names.
fn drop_hop_headers(headers: &mut HeaderMap) {
    let named: Vec<HeaderName> = headers
        .get_all(header::CONNECTION)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(','))
        .filter_map(|name| name.trim().parse().ok())
        .collect();
    for name in HOP.iter().chain(&named) {
        headers.remove(name);
    }
}

/// Whether the request names this host and no other: once, in `Host`, and the
/// same in its address if it has a whole one. A shared front end could
/// otherwise hand the key to somebody else's site.
pub(super) fn names_only(uri: &Uri, headers: &HeaderMap, host: &str, port: u16) -> bool {
    let is = |text: &str| {
        let (name, at) = text.rsplit_once(':').unwrap_or((text, ""));
        name.eq_ignore_ascii_case(host) && (at.is_empty() || at.parse() == Ok(port))
    };
    let mut hosts = headers.get_all(header::HOST).iter();
    let (Some(first), None) = (hosts.next(), hosts.next()) else { return false };
    first.to_str().is_ok_and(is) && uri.authority().is_none_or(|a| is(a.as_str()))
}

/// A body without what may follow it. Trailers are headers that come after
/// the body, and nothing rv talks to needs them.
struct Untrailed(Incoming);

impl Body for Untrailed {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        loop {
            match ready!(Pin::new(&mut self.0).poll_frame(cx)) {
                Some(Ok(frame)) if !frame.is_data() => {}
                other => return Poll::Ready(other),
            }
        }
    }

    fn size_hint(&self) -> SizeHint {
        self.0.size_hint()
    }

    fn is_end_stream(&self) -> bool {
        self.0.is_end_stream()
    }
}

/// An answer's body with real values taken out as it streams.
struct Scrubbed {
    body: Incoming,
    scrubber: Scrubber,
    done: Option<(Use, OnUse)>,
}

impl Body for Scrubbed {
    type Data = Bytes;
    type Error = hyper::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<Frame<Bytes>, hyper::Error>>> {
        loop {
            let clean = match ready!(Pin::new(&mut self.body).poll_frame(cx)) {
                // Anything but data is a trailer. See [`Untrailed`].
                Some(Ok(frame)) => frame.into_data().map_or(Vec::new(), |d| self.scrubber.next(&d)),
                Some(Err(e)) => return Poll::Ready(Some(Err(e))),
                None => {
                    let rest = self.scrubber.finish();
                    let rest = (!rest.is_empty()).then(|| Ok(Frame::data(rest.into())));
                    return Poll::Ready(rest);
                }
            };
            if !clean.is_empty() {
                return Poll::Ready(Some(Ok(Frame::data(clean.into()))));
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

pub(super) fn say(status: StatusCode, text: &str) -> Answer {
    let body = Full::new(Bytes::copy_from_slice(text.as_bytes()));
    let mut answer = Response::new(body.map_err(|never| match never {}).boxed_unsync());
    *answer.status_mut() = status;
    answer
}

fn nothing() -> Whatever {
    Full::new(Bytes::new()).map_err(|never| match never {}).boxed_unsync()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_request_names_one_host() {
        let check = |uri: &str, hosts: &[&str]| {
            let mut headers = HeaderMap::new();
            for host in hosts {
                headers.append(header::HOST, host.parse().unwrap());
            }
            names_only(&uri.parse().unwrap(), &headers, "api.key.test", 443)
        };
        assert!(check("/x", &["api.key.test"]));
        assert!(check("/x", &["API.key.test:443"]));
        assert!(check("https://api.key.test/x", &["api.key.test"]));
        for (uri, hosts) in [
            ("/x", &[][..]),
            ("/x", &["evil.test"]),
            ("/x", &["api.key.test:444"]),
            ("/x", &["api.key.test:443x"]),
            ("/x", &["api.key.test", "evil.test"]),
            ("/x", &["api.key.test", "api.key.test"]),
            ("/x", &["api.key.test, evil.test"]),
            ("/x", &["evil.test@api.key.test"]),
            ("/x", &["api.key.test."]),
            ("https://evil.test/x", &["api.key.test"]),
            ("https://api.key.test@evil.test/x", &["api.key.test"]),
        ] {
            assert!(!check(uri, hosts), "{uri} {hosts:?}");
        }
    }
}
