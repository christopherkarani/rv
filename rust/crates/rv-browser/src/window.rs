//! The page that `rv browser` opens in the person's own browser: the screen
//! of the box's browser, and their hands on it.
//!
//! Every program and every web page on this computer can reach the port it is
//! on, so:
//! - The address that rv opens ends in a key after `#`, which no server sees
//!   and which works once. The page gets a second key for it, and keeps that
//!   in its own tab.
//! - Each request names that second key in a header, which a page of another
//!   site cannot send. The `Host` must be this address, so that nobody can
//!   point a name of their own at it.
//! - The page can say what a person does there, and nothing else. It cannot
//!   sign in to a site or sign out of one: a person types that.

use std::collections::HashMap;
use std::convert::Infallible;
use std::net::{Ipv4Addr, SocketAddr};
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll};
use std::time::Duration;

use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt as _, Full, Limited};
use hyper::body::{Body, Bytes, Frame, Incoming};
use hyper::header::{self, HeaderName, HeaderValue};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use rv_core::{Error, Result};
use serde_json::Value;
use tokio::net::TcpListener;
use tokio::runtime::{Handle, Runtime};
use tokio::sync::{Semaphore, mpsc};

/// A page that loads again is back sooner than this. A closed one is not.
const GRACE: Duration = Duration::from_secs(3);
const LAST_WORDS: Duration = Duration::from_millis(200);
const MOST_CONNECTIONS: usize = 64;
const MOST_AT_ONCE: usize = 1024 * 1024;
const MOST_MESSAGES: usize = 256;
/// Lines that may wait for a page. One that stops reading loses its screen.
const WAITING: usize = 64;

/// What a person can do on the page.
const MAY_SAY: [&str; 12] = [
    "seen", "take", "give", "done", "cancel", "mouse", "wheel", "key", "text", "open", "back",
    "answer",
];
/// What the page shows, by the first word of a line.
const SHOWN: [&str; 9] =
    ["frame", "state", "row", "point", "dialog", "error", "unsigned", "shared", "unshared"];

/// Something happened in the window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// The page is there and shows the screen.
    Opened,
    /// The last page is closed, and none came back.
    Closed,
    /// The person did something: one line for the box.
    Said(Vec<u8>),
}

/// The window. Dropping it ends its pages.
pub struct Window {
    inner: Arc<Inner>,
    runtime: Option<Runtime>,
}

struct Inner {
    address: SocketAddr,
    state: Mutex<State>,
    tells: Box<dyn Fn(Event) + Send + Sync>,
}

struct State {
    /// The one that works once.
    key: Option<String>,
    session: String,
    pages: HashMap<u64, mpsc::Sender<Bytes>>,
    /// How many pages there ever were.
    last: u64,
    /// The newest of each, for a page that comes later.
    newest: [Option<Bytes>; 2],
}

impl Window {
    /// Opens a port for it. `tells` hears what happens, from another thread.
    ///
    /// # Errors
    ///
    /// When there is no port to be had.
    pub fn open(tells: impl Fn(Event) + Send + Sync + 'static) -> Result<Self> {
        let failed = |why: &dyn std::fmt::Display| {
            Error::NotHere(format!("rv could not open a port for the window: {why}."))
        };
        let mut runtime = tokio::runtime::Builder::new_multi_thread();
        let runtime = runtime.worker_threads(1).enable_all().thread_name("rv-window").build();
        let runtime = runtime.map_err(|why| failed(&why))?;
        let door = runtime.block_on(TcpListener::bind((Ipv4Addr::LOCALHOST, 0)));
        let door = door.map_err(|why| failed(&why))?;
        let address = door.local_addr().map_err(|why| failed(&why))?;
        let state = State {
            key: Some(key().map_err(|why| failed(&why))?),
            session: key().map_err(|why| failed(&why))?,
            pages: HashMap::new(),
            last: 0,
            newest: [None, None],
        };
        let inner = Arc::new(Inner { address, state: Mutex::new(state), tells: Box::new(tells) });
        runtime.spawn(accept(door, Arc::clone(&inner)));
        Ok(Self { inner, runtime: Some(runtime) })
    }

    /// The address to open. It works once.
    #[must_use]
    pub fn address(&self) -> String {
        let key = self.inner.state().key.clone().unwrap_or_default();
        format!("http://{}/#{key}", self.inner.address)
    }

    /// Shows a line that the box said.
    pub fn show(&self, line: &[u8]) {
        let is = |kind: &str| line.starts_with(format!("{{\"{kind}\"").as_bytes());
        if !SHOWN.iter().any(|kind| is(kind)) {
            return;
        }
        let line = Bytes::copy_from_slice(line);
        let mut state = self.inner.state();
        let [old_state, old_frame] = &mut state.newest;
        if is("state") {
            *old_state = Some(line.clone());
        } else if is("frame") {
            *old_frame = Some(line.clone());
        }
        // A page that is full or gone is let go.
        state.pages.retain(|_, page| page.try_send(line.clone()).is_ok());
    }
}

impl std::fmt::Debug for Window {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Window").field("at", &self.inner.address).finish_non_exhaustive()
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        let had_pages = !std::mem::take(&mut self.inner.state().pages).is_empty();
        let Some(runtime) = self.runtime.take() else { return };
        if had_pages {
            // For the last line, which tells the person that it is over.
            runtime.block_on(async { tokio::time::sleep(LAST_WORDS).await });
        }
        runtime.shutdown_background();
    }
}

type Answer = Response<BoxBody<Bytes, Infallible>>;

async fn accept(door: TcpListener, inner: Arc<Inner>) {
    let places = Arc::new(Semaphore::new(MOST_CONNECTIONS));
    loop {
        let Ok((stream, _)) = door.accept().await else {
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        let Ok(place) = Arc::clone(&places).try_acquire_owned() else { continue };
        let inner = Arc::clone(&inner);
        tokio::spawn(async move {
            let service = service_fn(|request| {
                let inner = Arc::clone(&inner);
                async move { Ok::<_, Infallible>(inner.answer(request).await) }
            });
            let _ = hyper::server::conn::http1::Builder::new()
                .serve_connection(TokioIo::new(stream), service)
                .await;
            drop(place);
        });
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn answer(self: &Arc<Self>, request: Request<Incoming>) -> Answer {
        let here = self.address.to_string();
        let one = |name: HeaderName| {
            let mut all = request.headers().get_all(name).iter();
            let first = all.next().map(|value| value.to_str().unwrap_or_default().to_owned());
            // Said twice, it could mean either.
            if all.next().is_some() { Some(String::new()) } else { first }
        };
        let is_ours = one(header::ORIGIN).is_none_or(|from| from == format!("http://{here}"));
        if one(header::HOST).as_deref() != Some(&*here) || !is_ours {
            return empty(StatusCode::FORBIDDEN);
        }
        let session = one(SESSION).unwrap_or_default();
        let is_theirs = is_same(&session, &self.state().session);
        let (what, path) = (request.method().clone(), request.uri().path().to_owned());
        match (what, &*path) {
            (Method::GET, "/") => page(),
            (Method::POST, "/start") => {
                let given = body(request).await.unwrap_or_default();
                let mut state = self.state();
                let fits = |key: &mut String| is_same(key, &String::from_utf8_lossy(&given));
                match state.key.take_if(fits) {
                    Some(_) => reply("text/plain", state.session.clone().into()),
                    None => empty(StatusCode::FORBIDDEN),
                }
            }
            (Method::GET, "/screen") if is_theirs => self.watch(),
            (Method::POST, "/say") if is_theirs => {
                for line in said(&body(request).await.unwrap_or_default()) {
                    (self.tells)(Event::Said(line));
                }
                empty(StatusCode::NO_CONTENT)
            }
            (_, "/screen" | "/say") => empty(StatusCode::FORBIDDEN),
            _ => empty(StatusCode::NOT_FOUND),
        }
    }

    /// An answer that goes on for as long as the page is open.
    fn watch(self: &Arc<Self>) -> Answer {
        let (send, lines) = mpsc::channel(WAITING);
        let id = {
            let mut state = self.state();
            // Before any newer picture can go out, or the old one would stay.
            for line in state.newest.iter().flatten() {
                let _ = send.try_send(line.clone());
            }
            state.last += 1;
            let id = state.last;
            state.pages.insert(id, send);
            id
        };
        if id == 1 {
            (self.tells)(Event::Opened);
        }
        let open = Open { inner: Arc::clone(self), id, runtime: Handle::current() };
        let lines = Lines { lines, _open: open };
        with(Response::new(lines.boxed()), "application/x-ndjson")
    }
}

/// The lines for one page.
struct Lines {
    lines: mpsc::Receiver<Bytes>,
    _open: Open,
}

impl Body for Lines {
    type Data = Bytes;
    type Error = Infallible;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        context: &mut Context<'_>,
    ) -> Poll<Option<std::result::Result<Frame<Bytes>, Infallible>>> {
        self.lines.poll_recv(context).map(|line| line.map(|line| Ok(Frame::data(line))))
    }
}

/// Dropped when the page is gone.
struct Open {
    inner: Arc<Inner>,
    id: u64,
    runtime: Handle,
}

impl Drop for Open {
    fn drop(&mut self) {
        let (inner, id) = (Arc::clone(&self.inner), self.id);
        inner.state().pages.remove(&id);
        self.runtime.spawn(async move {
            tokio::time::sleep(GRACE).await;
            let is_over = {
                let state = inner.state();
                state.pages.is_empty() && state.last == id
            };
            if is_over {
                (inner.tells)(Event::Closed);
            }
        });
    }
}

const SESSION: HeaderName = HeaderName::from_static("x-rv-session");

/// The messages of one post, a line each. What a person cannot do there is
/// left out.
fn said(body: &[u8]) -> Vec<Vec<u8>> {
    let all: Vec<Value> = serde_json::from_slice(body).unwrap_or_default();
    let may = |message: &Value| {
        let does = message.get("do").and_then(Value::as_str);
        does.is_some_and(|does| MAY_SAY.contains(&does))
    };
    all.iter().take(MOST_MESSAGES).filter(|one| may(one)).map(crate::lines::line).collect()
}

async fn body(request: Request<Incoming>) -> Option<Bytes> {
    let body = Limited::new(request.into_body(), MOST_AT_ONCE).collect().await;
    body.ok().map(http_body_util::Collected::to_bytes)
}

fn empty(status: StatusCode) -> Answer {
    let mut answer = with(Response::new(Full::default().boxed()), "text/plain");
    *answer.status_mut() = status;
    answer
}

fn reply(kind: &'static str, body: Bytes) -> Answer {
    with(Response::new(Full::new(body).boxed()), kind)
}

fn with(mut answer: Answer, kind: &'static str) -> Answer {
    let heads = answer.headers_mut();
    for (name, value) in [
        (header::CONTENT_TYPE, kind),
        (header::CACHE_CONTROL, "no-store"),
        (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
        (header::REFERRER_POLICY, "no-referrer"),
        (header::X_FRAME_OPTIONS, "DENY"),
        (HeaderName::from_static("cross-origin-resource-policy"), "same-origin"),
    ] {
        heads.insert(name, HeaderValue::from_static(value));
    }
    answer
}

/// The page itself. What the box says is shown as text, never as markup.
fn page() -> Answer {
    let Ok(nonce) = key() else { return empty(StatusCode::INTERNAL_SERVER_ERROR) };
    let policy = format!(
        "default-src 'none'; script-src 'nonce-{nonce}'; style-src 'nonce-{nonce}'; img-src data:; \
         connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    );
    let html = include_str!("../page/window.html")
        .replace("NONCE", &nonce)
        .replace("/* window.css */", include_str!("../page/window.css"))
        .replace("/* window.js */", include_str!("../page/window.js"))
        .replace("COMMAND", rv_core::paths::COMMAND_NAME);
    let mut answer = reply("text/html; charset=utf-8", html.into());
    if let Ok(policy) = HeaderValue::from_str(&policy) {
        answer.headers_mut().insert(header::CONTENT_SECURITY_POLICY, policy);
        return answer;
    }
    empty(StatusCode::INTERNAL_SERVER_ERROR)
}

fn key() -> std::result::Result<String, getrandom::Error> {
    let mut bytes = [0_u8; 24];
    getrandom::fill(&mut bytes)?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// Whether two keys are the same, in a time that says nothing about them.
fn is_same(one: &str, other: &str) -> bool {
    let differ = one.bytes().zip(other.bytes()).fold(0, |all, (a, b)| all | (a ^ b));
    !one.is_empty() && one.len() == other.len() && differ == 0
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead as _, BufReader, Write as _};
    use std::net::TcpStream;
    use std::sync::mpsc::channel;

    use super::*;

    /// One request, and all that comes back.
    fn ask(window: &Window, request: &str, body: &str) -> BufReader<TcpStream> {
        let mut to = TcpStream::connect(window.inner.address).unwrap();
        to.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let length = body.len();
        write!(to, "{request}\r\nContent-Length: {length}\r\nConnection: close\r\n\r\n{body}")
            .unwrap();
        BufReader::new(to)
    }

    fn status(answer: &mut impl std::io::BufRead) -> u16 {
        let mut line = String::new();
        answer.read_line(&mut line).unwrap();
        line.split(' ').nth(1).unwrap().parse().unwrap()
    }

    fn rest(mut answer: impl std::io::Read) -> String {
        let mut text = String::new();
        answer.read_to_string(&mut text).unwrap();
        text
    }

    #[test]
    fn only_the_page_that_rv_opened_gets_in() {
        let (send, happens) = channel();
        let window = Window::open(move |event| send.send(event).unwrap()).unwrap();
        let address = window.address();
        let (here, key) = address.strip_prefix("http://").unwrap().split_once("/#").unwrap();
        let state = b"{\"state\":{\"driver\":\"agent\",\"agent\":\"claude\"}}\n";
        window.show(state);
        window.show(b"{\"keep\":{\"login\":\"SECRET\"}}\n");

        let get = |path: &str, more: &str| {
            status(&mut ask(&window, &format!("GET {path} HTTP/1.1\r\n{more}"), ""))
        };
        let host = format!("Host: {here}");
        let mut answer = ask(&window, &format!("GET / HTTP/1.1\r\n{host}"), "");
        assert_eq!(status(&mut answer), 200);
        let page = rest(answer);
        assert!(page.contains("default-src 'none'") && page.contains("<header>"));
        assert!(!page.contains("NONCE") && !page.contains("/* window."), "{page}");
        assert!(page.contains("Type rv2 browser again"), "{page}");
        assert_eq!(get("/", "Host: rebound.example"), 403);
        assert_eq!(get("/", &format!("{host}\r\nHost: rebound.example")), 403);
        assert_eq!(get("/screen", &host), 403);
        assert_eq!(get("/screen", &format!("{host}\r\nX-Rv-Session: {key}")), 403);
        assert_eq!(get("/nothing", &host), 404);

        let start = |more: &str, key: &str| {
            ask(&window, &format!("POST /start HTTP/1.1\r\n{host}{more}"), key)
        };
        assert_eq!(status(&mut start("", &"0".repeat(key.len()))), 403);
        assert_eq!(status(&mut start("", "")), 403);
        assert_eq!(status(&mut start("\r\nOrigin: http://localhost:3000", key)), 403);
        let mut opened = start(&format!("\r\nOrigin: http://{here}"), key);
        assert_eq!(status(&mut opened), 200);
        let session = rest(opened).rsplit("\r\n").next().unwrap().to_owned();
        assert_eq!(session.len(), 48);
        assert_eq!(status(&mut start("", key)), 403);

        let mine = format!("{host}\r\nX-Rv-Session: {session}");
        let say = |heads: &str, body: &str| {
            status(&mut ask(&window, &format!("POST /say HTTP/1.1\r\n{heads}"), body))
        };
        let take = r#"[{"do":"take"},{"do":"share","site":"a.com"},{"do":"forget"},7]"#;
        assert_eq!(say(&host, take), 403);
        assert_eq!(say(&format!("{mine}\r\nOrigin: https://evil.example"), take), 403);
        assert!(happens.try_recv().is_err());
        assert_eq!(say(&mine, take), 204);
        assert_eq!(happens.recv().unwrap(), Event::Said(b"{\"do\":\"take\"}\n".to_vec()));

        // The screen starts with what is known, and goes on.
        let mut screen = ask(&window, &format!("GET /screen HTTP/1.1\r\n{mine}"), "");
        assert_eq!(status(&mut screen), 200);
        assert_eq!(happens.recv().unwrap(), Event::Opened);
        let mut until = |wanted: &str| {
            let mut line = String::new();
            while !line.contains(wanted) {
                line.clear();
                assert_ne!(screen.read_line(&mut line).unwrap(), 0, "no {wanted}");
                assert!(!line.contains("SECRET"));
            }
        };
        until("claude");
        window.show(b"{\"frame\":\"abc\"}\n");
        until("abc");
        assert!(happens.try_recv().is_err());
        drop(screen);
        assert_eq!(happens.recv_timeout(Duration::from_secs(10)).unwrap(), Event::Closed);
    }

    /// The key that works once is not the only thing between the page and a
    /// stranger: a stranger who guesses gets no hint of how near they are.
    #[test]
    fn keys_are_compared_whole() {
        assert!(is_same("abc", "abc"));
        for (one, other) in [("", ""), ("abc", "ab"), ("abc", "abd"), ("abc", "")] {
            assert!(!is_same(one, other));
        }
        assert_ne!(key().unwrap(), key().unwrap());
    }
}
