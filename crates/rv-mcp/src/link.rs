//! A connection to one server: its program, or its address.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::ffi::OsString;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, Once, OnceLock, PoisonError};
use std::time::Duration;

use reqwest::header::{HeaderName, HeaderValue};
use reqwest::redirect::Policy;
use rmcp::model::{
    CancelledNotificationParam, ClientRequest, ProgressToken, ProtocolVersion, ServerResult,
};
use rmcp::service::{
    ClientInitializeError, ClientLifecycleMode, PeerRequestOptions, RunningService,
    serve_client_with_lifecycle,
};
use rmcp::transport::auth::{AuthError, AuthorizationManager};
use rmcp::transport::streamable_http_client::StreamableHttpClientTransportConfig;
use rmcp::transport::{IntoTransport, StreamableHttpClientTransport, TokioChildProcess};
use rmcp::{ErrorData, RoleClient, ServiceError};
use rustix::process::Pid;
use rv_core::{App, Paths};
use rv_keys::proxy::OnUse;
use rv_keys::scrub::Scrubber;
use rv_keys::{Session, Value};
use tokio::io::{AsyncBufReadExt as _, BufReader};
use tokio::net::UnixStream;
use tokio::process::{ChildStderr, Command};
use tokio::task::JoinHandle;

use crate::clean::clean;
use crate::relay::Relay;
use crate::renew::Renewing;
use crate::trouble::{Trouble, tidy};
use crate::vault::Lent;
use crate::{How, Inside, NotHere, Offer, Server, Vault, servers};

/// `npx` may have to download the program first.
const TO_START: Duration = Duration::from_secs(120);
/// An address is there or it is not.
const TO_ANSWER: Duration = Duration::from_secs(30);
/// The library waits 3 seconds, asks the program to end, waits 3 more and
/// kills it.
const TO_END: Duration = Duration::from_secs(8);
const A_MOMENT: Duration = Duration::from_millis(10);

/// What every connection needs from rv.
#[derive(Clone)]
pub struct Around {
    /// Where values come from.
    pub vault: Vault,
    /// `Paths::servers()`.
    pub folder: PathBuf,
    /// Told when a program used one of rv's keys.
    pub on_use: OnUse,
    /// For the apps in a box.
    pub inside: Option<Inside>,
}

impl Around {
    /// For the rv that is installed.
    #[must_use]
    pub fn new(paths: &Paths, vault: Vault, on_use: OnUse) -> Self {
        Self { vault, folder: paths.servers(), on_use, inside: None }
    }
}

/// A server that answers.
pub(crate) struct Link {
    service: RunningService<RoleClient, Relay>,
    scrubber: Scrubber,
    /// Keeps the stand-ins working for as long as the program runs.
    _session: Option<Session>,
    said: Said,
    has_key: bool,
    host: String,
    no_greeting: bool,
}

impl std::fmt::Debug for Link {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Link").field("host", &self.host).finish_non_exhaustive()
    }
}

impl Link {
    /// Starts the program or calls the address, and greets the server.
    /// `no_greeting` is whether it wanted none last time.
    pub(crate) async fn open(
        server: &Server,
        around: &Around,
        relay: Relay,
        no_greeting: bool,
    ) -> Result<Self, Trouble> {
        let first = Self::start(server, around, relay.clone(), no_greeting).await;
        match first {
            // It may speak only the other of the two ways to begin.
            Err((Trouble::Other(_), true)) => {
                let second = Self::start(server, around, relay, !no_greeting).await;
                second.or(first).map_err(|(trouble, _)| trouble)
            }
            first => first.map_err(|(trouble, _)| trouble),
        }
    }

    /// Runs a server's program in the box of the app. It gets no key of rv's.
    pub(crate) async fn open_in_box(
        words: &[String],
        around: &Around,
        relay: Relay,
        no_greeting: bool,
    ) -> Result<Self, Trouble> {
        let words: Vec<&str> = words.iter().map(String::as_str).collect();
        let inside = browser_of(around).await?;
        let command = (inside.run)(&words);
        let said = Said::default();
        let transport = said.start(command.into())?;
        let greeted = greet(relay, transport, no_greeting, TO_START).await;
        Self::without_key(greeted, said, no_greeting).await
    }

    /// Connects an app to the browser of its box.
    pub(crate) async fn open_browser(
        app: App,
        around: &Around,
        relay: Relay,
    ) -> Result<Self, Trouble> {
        let browser = browser_of(around).await?.browser.clone();
        // It may still be starting.
        let stream = tokio::task::spawn_blocking(move || browser.connect(app.word())).await;
        let other = |why: &dyn std::fmt::Display| Trouble::Other(why.to_string());
        let stream = stream.map_err(|why| other(&why))?.map_err(|why| other(&why))?;
        stream.set_nonblocking(true).map_err(|why| other(&why))?;
        let stream = UnixStream::from_std(stream).map_err(|why| other(&why))?;
        let greeted = greet(relay, tokio::io::split(stream), false, TO_ANSWER).await;
        Self::without_key(greeted, Said::default(), false).await
    }

    async fn without_key(
        greeted: Option<Greeted>,
        said: Said,
        no_greeting: bool,
    ) -> Result<Self, Trouble> {
        let scrubber = Scrubber::new(&[]);
        let service = match greeted {
            Some(Ok(service)) => service,
            Some(Err(why)) => {
                let trouble = said.with(Trouble::at_start(&why, false, ""), &scrubber).await;
                said.ended().await;
                return Err(trouble);
            }
            None => {
                said.ended().await;
                return Err(Trouble::Slow);
            }
        };
        let (host, has_key) = (String::new(), false);
        Ok(Self { service, scrubber, _session: None, said, has_key, host, no_greeting })
    }

    /// With the trouble, whether another way to begin may help.
    async fn start(
        server: &Server,
        around: &Around,
        relay: Relay,
        no_greeting: bool,
    ) -> Result<Self, (Trouble, bool)> {
        let (vault, asked) = (around.vault.clone(), server.clone());
        // The store may show a window and wait.
        let lent = tokio::task::spawn_blocking(move || vault.lend(&asked)).await;
        let lent = match lent {
            Ok(Ok(lent)) => lent,
            Ok(Err(why)) => return Err((Trouble::NoKey(why.to_string()), false)),
            Err(why) => return Err((Trouble::Other(why.to_string()), false)),
        };
        let has_key = !lent.keys.is_empty() || !lent.own.is_empty();
        let scrubber = Scrubber::new(&lent.hidden());
        let host = server.how.site().map(|site| site.to_string()).unwrap_or_default();
        let said = Said::default();
        let mut session = None;
        let greeted = match &server.how {
            How::Program { .. } => {
                let (command, held) =
                    program(server, around, lent).map_err(|trouble| (trouble, false))?;
                session = held;
                let transport = said.start(command).map_err(|trouble| (trouble, false))?;
                greet(relay, transport, no_greeting, TO_START).await
            }
            How::Address { url, headers } => {
                let values = lent.for_site(server);
                let values = values.map_err(|why| (Trouble::NoKey(why.to_string()), false))?;
                let config = address(url, headers, &values).map_err(|why| (why, false))?;
                let client = client().map_err(|why| (why, false))?;
                if server.signs_in {
                    let client = signed_in(server, around, client, &host)
                        .await
                        .map_err(|trouble| (trouble, false))?;
                    let transport = StreamableHttpClientTransport::with_client(client, config);
                    greet(relay, transport, no_greeting, TO_ANSWER).await
                } else {
                    let transport = StreamableHttpClientTransport::with_client(client, config);
                    greet(relay, transport, no_greeting, TO_ANSWER).await
                }
            }
        };
        let service = match greeted {
            Some(Ok(service)) => service,
            None => {
                said.ended().await;
                return Err((Trouble::Slow, false));
            }
            Some(Err(why)) => {
                let trouble = Trouble::at_start(&why, has_key, &host);
                let trouble = said.with(trouble, &scrubber).await;
                said.ended().await;
                return Err((trouble, is_about_the_greeting(&why)));
            }
        };
        Ok(Self { service, scrubber, _session: session, said, has_key, host, no_greeting })
    }

    /// Whether the server is gone.
    pub(crate) fn is_closed(&self) -> bool {
        self.service.is_closed() || self.service.peer().is_transport_closed()
    }

    pub(crate) fn service(&self) -> &RunningService<RoleClient, Relay> {
        &self.service
    }

    /// Everything the server says it has.
    pub(crate) async fn offer(&self) -> Result<Offer, Trouble> {
        let all = async {
            let info = self.service.peer().peer_info();
            let can = info.as_ref().map(|info| info.capabilities.clone()).unwrap_or_default();
            let mut offer = Offer { no_greeting: self.no_greeting, ..Offer::default() };
            if let Some(info) = info {
                let name = info.server_info.as_ref();
                offer.title = name.and_then(|name| name.title.clone());
                offer.about = info.instructions.clone();
            }
            // Some servers have tools and forget to say so.
            offer.tools = match self.service.peer().list_all_tools().await {
                Err(ServiceError::McpError(_)) if can.tools.is_none() => Vec::new(),
                tools => tools?,
            };
            if can.prompts.is_some() {
                offer.prompts = self.service.peer().list_all_prompts().await?;
            }
            if can.resources.is_some() {
                offer.resources = self.service.peer().list_all_resources().await?;
                // Optional even for a server that has documents.
                let templates = self.service.peer().list_all_resource_templates().await;
                offer.templates = templates.unwrap_or_default();
            }
            Ok(offer)
        };
        match tokio::time::timeout(TO_ANSWER, all).await {
            Ok(Ok(offer)) => Ok(offer),
            Ok(Err(why)) => Err(self.trouble(&why).await),
            Err(_) => Err(Trouble::Slow),
        }
    }

    /// Sends one request of an app. It can take as long as it takes, until
    /// the app gives up.
    pub(crate) async fn send(
        &self,
        request: ClientRequest,
        progress: Option<ProgressToken>,
        given_up: impl Future<Output = ()>,
    ) -> Result<ServerResult, ServiceError> {
        let peer = self.service.peer();
        let options = PeerRequestOptions::no_options();
        let handle = peer.send_cancellable_request(request, options).await?;
        let (id, mine) = (handle.id.clone(), handle.progress_token.clone());
        if let Some(theirs) = progress {
            self.service.service().follow(&mine, theirs);
        }
        let answer = tokio::select! {
            answer = handle.await_response() => answer,
            () = given_up => {
                let reason = Some("The app gave up on it.".to_owned());
                let _ = peer.notify_cancelled(CancelledNotificationParam::new(Some(id), reason)).await;
                Err(ServiceError::Cancelled { reason: None })
            }
        };
        self.service.service().unfollow(&mine);
        answer
    }

    /// An answer without the values that rv gave the server.
    pub(crate) fn scrub<T>(&self, answer: T) -> Result<T, ErrorData>
    where
        T: serde::Serialize + serde::de::DeserializeOwned,
    {
        if self.has_key { clean(answer, &self.scrubber) } else { Ok(answer) }
    }

    /// The same of an answer that is an error.
    pub(crate) fn scrub_error(&self, said: ErrorData) -> ErrorData {
        self.scrub(said).unwrap_or_else(|kept_back| kept_back)
    }

    /// Why a request failed.
    pub(crate) async fn trouble(&self, why: &ServiceError) -> Trouble {
        let trouble = Trouble::at_work(why, self.has_key, &self.host);
        self.said.with(trouble, &self.scrubber).await
    }

    /// Ends it, and its program with it. Whoever still waits for an answer
    /// hears that the server is gone.
    pub(crate) async fn stop(&self) {
        self.service.cancellation_token().cancel();
        let closed = async {
            while !self.service.peer().is_transport_closed() {
                tokio::time::sleep(A_MOMENT).await;
            }
        };
        let _ = tokio::time::timeout(TO_END, closed).await;
        self.said.ended().await;
    }
}

/// What is in the box, once its browser is there.
async fn browser_of(around: &Around) -> Result<&Inside, Trouble> {
    let none = || Trouble::Other("this box has no browser.".to_owned());
    let inside = around.inside.as_ref().ok_or_else(none)?;
    let waits = Arc::clone(&inside.waits);
    let waited = tokio::task::spawn_blocking(move || waits()).await;
    match waited.map_err(|why| Trouble::Other(why.to_string()))? {
        Ok(()) => Ok(inside),
        Err(NotHere::Yet(percent)) => Err(Trouble::Coming { percent }),
        Err(NotHere::Failed(why)) => Err(Trouble::Other(format!("rv could not get it: {why}."))),
    }
}

type Greeted = Result<RunningService<RoleClient, Relay>, ClientInitializeError>;

/// Greets a server, or gives up. `None` when it took too long.
async fn greet<T, E, A>(
    relay: Relay,
    transport: T,
    no_greeting: bool,
    most: Duration,
) -> Option<Greeted>
where
    T: IntoTransport<RoleClient, E, A>,
    E: std::error::Error + Send + Sync + 'static,
{
    let way = if no_greeting {
        let preferred_versions = vec![ProtocolVersion::V_2026_07_28];
        ClientLifecycleMode::Discover { preferred_versions }
    } else {
        ClientLifecycleMode::Initialize
    };
    let greeting = serve_client_with_lifecycle(relay, transport, way);
    tokio::time::timeout(most, greeting).await.ok()
}

/// Whether the server understood rv and did not like how it began.
fn is_about_the_greeting(why: &ClientInitializeError) -> bool {
    use ClientInitializeError as E;
    let refused = !why.is_authorization_required() && matches!(why, E::TransportError { .. });
    refused
        || matches!(
            why,
            E::JsonRpcError(_)
                | E::NoCompatibleProtocolVersion { .. }
                | E::ExpectedInitResult(_)
                | E::ResponseDecode { .. }
        )
}

/// The command for a server's program, and what lends it rv's keys.
fn program(
    server: &Server,
    around: &Around,
    lent: Lent,
) -> Result<(Command, Option<Session>), Trouble> {
    let How::Program { program, arguments, variables, folder } = &server.how else {
        return Err(Trouble::Other("It has no program.".to_owned()));
    };
    if let Some(folder) = folder.as_ref().filter(|folder| !folder.is_dir()) {
        return Err(Trouble::Other(format!("its folder {} is gone.", folder.display())));
    }
    let mut values: BTreeMap<String, String> = BTreeMap::new();
    values.extend(lent.own.iter().map(|(name, value)| (name.clone(), value.expose().to_owned())));
    values.extend(lent.keys.iter().map(|loan| (loan.key.name.clone(), loan.stand_in.clone())));

    let mut command = Command::new(program);
    command.args(arguments.iter().map(|word| fill(word, |name| values.get(name).cloned())));
    command.env("PATH", path(server.path.as_deref()));
    for (name, value) in &lent.own {
        command.env(name, value.expose());
    }
    let mut session = None;
    if !lent.keys.is_empty() {
        let folder = around.folder.join("run");
        let started = crate::files::make(&folder)
            .and_then(|()| around.vault.follow(lent.keys))
            .and_then(|keys| Session::start(keys, &folder, Arc::clone(&around.on_use)));
        let started = started.map_err(|why| Trouble::NoKey(why.to_string()))?;
        started.removed().iter().for_each(|name| _ = command.env_remove(name));
        command.envs(started.environment().iter().map(|(name, value)| (name, value)));
        session = Some(started);
    }
    for (name, value) in variables {
        command.env(name, fill(value, |name| values.get(name).cloned()));
    }
    if let Some(folder) = folder {
        command.current_dir(folder);
    }
    Ok((command, session))
}

/// Where programs are found: where the app looks, then where the person's
/// terminal did when the server was added.
fn path(then: Option<&str>) -> OsString {
    let now = std::env::var_os("PATH").unwrap_or_default();
    let mut all: Vec<PathBuf> = std::env::split_paths(&now).collect();
    for folder in std::env::split_paths(then.unwrap_or("")) {
        if folder.is_absolute() && !all.contains(&folder) {
            all.push(folder);
        }
    }
    std::env::join_paths(all).unwrap_or(now)
}

/// Puts values where `${NAME}` stands. One that has none stays.
fn fill(text: &str, value: impl Fn(&str) -> Option<String>) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some((before, after)) = rest.split_once("${") {
        out.push_str(before);
        let filled = after.split_once('}').and_then(|(name, end)| Some((value(name)?, end)));
        if let Some((value, end)) = filled {
            out.push_str(&value);
            rest = end;
        } else {
            out.push_str("${");
            rest = after;
        }
    }
    out + rest
}

/// What goes with every request to an address.
fn address(
    url: &str,
    headers: &BTreeMap<String, String>,
    values: &BTreeMap<String, Value>,
) -> Result<StreamableHttpClientTransportConfig, Trouble> {
    if !url.starts_with("https://") && !servers::is_here(url) {
        let why = "its address is http, so everybody on the way can read along.";
        return Err(Trouble::Other(why.to_owned()));
    }
    let given = |name: &str| values.get(name).map(|value| value.expose().to_owned());
    let encoded = |name: &str| given(name).map(|value| percent(&value));
    let mut all = HashMap::new();
    for (name, value) in headers {
        let value = fill(value, given);
        // A hole in it would only be refused, less clearly.
        if let Some((_, hole)) = value.split_once("${") {
            let name = hole.split('}').next().unwrap_or_default();
            return Err(Trouble::NoKey(format!("rv does not have {name}.")));
        }
        let mut value = HeaderValue::from_str(&value)
            .map_err(|_| Trouble::Other(format!("its header {name} cannot be sent.")))?;
        value.set_sensitive(true);
        let name = HeaderName::from_bytes(name.as_bytes())
            .map_err(|_| Trouble::Other(format!("it has no header called {name}.")))?;
        all.insert(name, value);
    }
    let url = fill(url, encoded);
    Ok(StreamableHttpClientTransportConfig::with_uri(url).custom_headers(all))
}

fn percent(value: &str) -> String {
    let mut out = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

/// The one crypto library that all of rv uses.
pub(crate) fn use_rvs_crypto() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let _ = rustls::crypto::aws_lc_rs::default_provider().install_default();
    });
}

/// A client that takes headers, and the keys in them, to nobody else.
pub(crate) fn client() -> Result<reqwest::Client, Trouble> {
    use_rvs_crypto();
    let policy = Policy::custom(|to| {
        let from = to.previous().last();
        let is_same = from.is_some_and(|from| from.origin() == to.url().origin());
        // Any other kind would turn the request into an empty one.
        let is_kept = matches!(to.status().as_u16(), 307 | 308);
        if is_same && is_kept && to.previous().len() < 10 { to.follow() } else { to.stop() }
    });
    let client = reqwest::Client::builder()
        .redirect(policy)
        .connect_timeout(Duration::from_secs(15))
        // The library's own setting: it leaves answers half read.
        .pool_max_idle_per_host(0)
        .build();
    client.map_err(|why| Trouble::Other(why.to_string()))
}

/// The same client with the person's sign-in, renewed when it is old.
async fn signed_in(
    server: &Server,
    around: &Around,
    client: reqwest::Client,
    host: &str,
) -> Result<Renewing, Trouble> {
    let trouble = |why: &AuthError| match why {
        AuthError::CredentialStoreError(why) => Trouble::NoKey(why.clone()),
        AuthError::DiscoveryRequestFailed { .. } | AuthError::HttpError(_) => {
            Trouble::Unreachable(host.to_owned())
        }
        _ => Trouble::SignIn,
    };
    let url = server.how.url().unwrap_or_default();
    let mut manager = AuthorizationManager::new(url).await.map_err(|why| trouble(&why))?;
    let kept = around.vault.sign_in(&server.name, &server.how);
    manager.set_credential_store(kept.clone());
    match manager.initialize_from_store().await {
        Ok(true) => Ok(Renewing::new(client, manager, kept)),
        Ok(false) => Err(Trouble::SignIn),
        Err(why) => Err(trouble(&why)),
    }
}

/// The program of a server, and the last lines that it wrote for people. They
/// usually say why it ended.
#[derive(Default)]
struct Said {
    lines: Arc<Mutex<VecDeque<String>>>,
    reader: Mutex<Option<JoinHandle<()>>>,
    /// The program and all that it started.
    group: OnceLock<Pid>,
}

impl Said {
    /// Starts the program and listens to what it complains about.
    fn start(&self, command: Command) -> Result<TokioChildProcess, Trouble> {
        let name = command.as_std().get_program().to_string_lossy().into_owned();
        let started =
            TokioChildProcess::builder(command).stderr(std::process::Stdio::piped()).spawn();
        let (transport, errors) = started.map_err(|why| match why.kind() {
            std::io::ErrorKind::NotFound => Trouble::NotInstalled(name),
            _ => {
                Trouble::Other(format!("{name} cannot be started: {}.", rv_core::error::said(&why)))
            }
        })?;
        if let Some(id) = transport.id().and_then(|id| Pid::from_raw(id.cast_signed())) {
            let _ = self.group.set(id);
        }
        if let Some(errors) = errors {
            let reader = tokio::spawn(listen(errors, Arc::clone(&self.lines)));
            *self.reader.lock().unwrap_or_else(PoisonError::into_inner) = Some(reader);
        }
        Ok(transport)
    }

    /// Waits until nothing of the program is left. The library ends it in a
    /// task of its own, and a rv that leaves before that leaves a program
    /// behind that nobody would ever end.
    async fn ended(&self) {
        let Some(group) = self.group.get() else { return };
        let gone = async {
            while rustix::process::test_kill_process_group(*group).is_ok() {
                tokio::time::sleep(A_MOMENT).await;
            }
        };
        let _ = tokio::time::timeout(TO_END, gone).await;
    }

    /// The trouble, with the program's own words when it has ended.
    async fn with(&self, trouble: Trouble, scrubber: &Scrubber) -> Trouble {
        if trouble != Trouble::Stopped(None) {
            return trouble;
        }
        let reader = self.reader.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(reader) = reader {
            // Its last words may still be on the way.
            let _ = tokio::time::timeout(Duration::from_millis(500), reader).await;
        }
        let lines = self.lines.lock().unwrap_or_else(PoisonError::into_inner);
        let is_error = |line: &&String| line.to_lowercase().contains("error");
        let line = lines.iter().rev().find(is_error).or_else(|| lines.back());
        let clean = line.map(|line| scrubber.clone().whole(line.as_bytes()));
        Trouble::Stopped(clean.map(|line| String::from_utf8_lossy(&line).into_owned()))
    }
}

async fn listen(errors: ChildStderr, to: Arc<Mutex<VecDeque<String>>>) {
    let mut lines = BufReader::new(errors).split(b'\n');
    while let Ok(Some(line)) = lines.next_segment().await {
        let line = tidy(&String::from_utf8_lossy(&line));
        // Where in its own code it failed helps nobody here.
        if line.is_empty() || line.starts_with("at ") {
            continue;
        }
        let mut kept = to.lock().unwrap_or_else(PoisonError::into_inner);
        if kept.len() == 30 {
            kept.pop_front();
        }
        kept.push_back(line);
    }
}

/// Connects to a server once and reads what it offers.
///
/// # Errors
///
/// The [`Trouble`] with it, when there is one.
pub fn look(server: &Server, around: &Around) -> Result<Offer, Trouble> {
    let known = crate::offer::load(&around.folder, &server.name).ok().flatten();
    let no_greeting = known.is_some_and(|known| known.now().no_greeting);
    crate::runtime().map_err(|why| Trouble::Other(why.to_string()))?.block_on(async {
        let link = Link::open(server, around, Relay::default(), no_greeting).await?;
        let offer = link.offer().await;
        link.stop().await;
        offer
    })
}
