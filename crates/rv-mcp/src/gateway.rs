//! `rv mcp serve <app>`: what an app starts instead of all its servers.

use std::borrow::Cow;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rmcp::model::{
    CallToolRequest, CallToolRequestParams, CallToolResponse, CallToolResult, ClientRequest,
    CompleteRequest, CompleteRequestParams, CompleteResult, ContentBlock, GetPromptRequest,
    GetPromptRequestParams, GetPromptResponse, Implementation, JsonObject, ListPromptsResult,
    ListResourceTemplatesResult, ListResourcesResult, ListToolsResult, PaginatedRequestParams,
    ReadResourceRequest, ReadResourceRequestParams, ReadResourceResponse, Reference,
    ServerCapabilities, ServerConfig, ServerResult, SubscriptionFilter, Tool,
};
use rmcp::service::{RequestContext, SubscriptionContext, SubscriptionSink};
use rmcp::transport::IntoTransport;
use rmcp::{ErrorData, Peer, RoleServer, ServerHandler, ServiceError, ServiceExt as _};
use rv_core::{App, Error, Paths, Result};
use rv_log::{Entry, Event, Log};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::Mutex as Turn;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

use crate::link::{Around, Link};
use crate::relay::Relay;
use crate::trouble::Trouble;
use crate::vault::Since;
use crate::view::{At, Boxed, FIND, Place, Served, Stamp, USE, View};
use crate::{Servers, activity, offer, open};

/// How soon an app hears that a person turned a server on or off.
const LOOK: Duration = Duration::from_secs(1);

/// Serves one app until it closes, over this process's input and output.
///
/// # Errors
///
/// When rv cannot start. An app that goes away is the usual end.
pub fn serve(app: App, paths: &Paths, around: Around) -> Result<()> {
    crate::runtime()?.block_on(serve_over(app, paths, around, rmcp::transport::stdio()))
}

/// The same over any transport, for tests.
///
/// # Errors
///
/// As [`serve`].
#[doc(hidden)]
pub async fn serve_over<T, E, A>(app: App, paths: &Paths, around: Around, over: T) -> Result<()>
where
    T: IntoTransport<RoleServer, E, A>,
    E: std::error::Error + Send + Sync + 'static,
{
    // Before the app is there, so that none is missed.
    let mut stop = stops().map_err(Error::file("Starting", &paths.binary()))?;
    answer(app, None, paths, around, over, async move {
        let _ = stop.recv().await;
    })
    .await;
    Ok(())
}

/// Answers one app until it leaves or `stop` comes. `project` is the one whose
/// box the app is in, for an app in a box.
pub(crate) async fn answer<T, E, A>(
    app: App,
    project: Option<&Path>,
    paths: &Paths,
    around: Around,
    over: T,
    stop: impl Future<Output = ()>,
) where
    T: IntoTransport<RoleServer, E, A>,
    E: std::error::Error + Send + Sync + 'static,
{
    let (changed, hears) = unbounded_channel();
    let gateway = Gateway::new(app, project, paths, around, changed);
    let served = async {
        // An app that closes before it said hello wanted nothing.
        let Ok(service) = gateway.clone().serve(over).await else { return };
        let _open = open::begin(
            gateway.0.servers.folder(),
            app,
            gateway.0.cwd.as_deref(),
            gateway.0.project.is_some(),
        );
        let watch = tokio::spawn(gateway.clone().watch(service.peer().clone(), hears));
        let _ = service.waiting().await;
        watch.abort();
    };
    tokio::select! {
        () = served => {}
        () = stop => {}
    }
    gateway.close().await;
}

/// Told when the system or the app wants this process to end.
fn stops() -> std::io::Result<UnboundedReceiver<()>> {
    let (send, receive) = unbounded_channel();
    for kind in [SignalKind::terminate(), SignalKind::interrupt(), SignalKind::hangup()] {
        let (mut arriving, send) = (signal(kind)?, send.clone());
        tokio::spawn(
            async move { while arriving.recv().await.is_some() && send.send(()).is_ok() {} },
        );
    }
    Ok(receive)
}

/// One server's connection, or the place for it. Whoever comes while it is
/// being made waits for it instead of making another.
type Seat = Arc<Turn<Option<Sits>>>;
/// A server as it was when it was connected to, with the keys it had then.
type Sits = (Served, Since, Arc<Link>);

#[derive(Clone)]
struct Gateway(Arc<Inner>);

struct Inner {
    app: App,
    /// The project whose box the app is in.
    project: Option<PathBuf>,
    servers: Servers,
    around: Around,
    log: Log,
    cwd: Option<PathBuf>,
    view: Mutex<Arc<View>>,
    seats: Mutex<HashMap<String, Seat>>,
    /// Apps of the newer protocol that asked to be told of changes.
    listeners: Mutex<Vec<SubscriptionSink>>,
    changed: UnboundedSender<String>,
}

/// Why a request was not answered.
enum No {
    /// The server cannot be used.
    Trouble(Trouble),
    /// The same of one that runs in the box.
    InBox(Trouble),
    /// The server answered, and the answer is an error.
    Said(ErrorData),
    /// The app does not want the answer any more.
    GivenUp,
}

impl Gateway {
    fn new(
        app: App,
        project: Option<&Path>,
        paths: &Paths,
        around: Around,
        changed: UnboundedSender<String>,
    ) -> Self {
        let servers = Servers::at(&around.folder);
        let view = read(app, project, &around, &servers);
        let project = project.map(Path::to_owned);
        Self(Arc::new(Inner {
            app,
            servers,
            around,
            log: Log::at(paths.log()),
            cwd: project.clone().or_else(|| std::env::current_dir().ok()),
            project,
            view: Mutex::new(Arc::new(view)),
            seats: Mutex::default(),
            listeners: Mutex::default(),
            changed,
        }))
    }

    fn view(&self) -> Arc<View> {
        Arc::clone(&self.0.view.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Looks after what changes while the app is open: the person's list of
    /// servers, and what each server offers.
    async fn watch(self, app: Peer<RoleServer>, mut hears: UnboundedReceiver<String>) {
        let mut stamp = Stamp::of(&self.0.servers);
        // Whatever changed since the view was read.
        self.look(&app).await;
        loop {
            tokio::select! {
                () = tokio::time::sleep(LOOK) => {}
                name = hears.recv() => match name {
                    Some(name) => self.ask_again(&name).await,
                    None => return,
                },
            }
            let now = Stamp::of(&self.0.servers);
            if now != stamp {
                stamp = now;
                self.look(&app).await;
            }
        }
    }

    /// Reads the view again, ends what is off now, and tells the app.
    async fn look(&self, app: &Peer<RoleServer>) {
        let inner = &self.0;
        let new = read(inner.app, inner.project.as_deref(), &inner.around, &inner.servers);
        let new = Arc::new(new);
        let old = {
            let mut view = self.0.view.lock().unwrap_or_else(PoisonError::into_inner);
            std::mem::replace(&mut *view, Arc::clone(&new))
        };
        let seats: Vec<(String, Seat)> = {
            let seats = self.0.seats.lock().unwrap_or_else(PoisonError::into_inner);
            seats.iter().map(|(name, seat)| (name.clone(), Arc::clone(seat))).collect()
        };
        for (name, seat) in seats {
            // One that is being made right now is looked at when it is asked.
            let Ok(mut seat) = seat.try_lock() else { continue };
            let is_wanted =
                |(was, ..): &Sits| new.server(&name).is_some_and(|now| was.is_same(now));
            if !seat.as_ref().is_some_and(is_wanted) {
                end(seat.take());
            }
        }
        let tools = old.listed() != new.listed();
        let prompts = old.prompts != new.prompts;
        let documents = old.resources != new.resources || old.templates != new.templates;
        if tools || prompts || documents {
            self.tell(app, tools, prompts, documents).await;
        }
    }

    async fn tell(&self, app: &Peer<RoleServer>, tools: bool, prompts: bool, documents: bool) {
        if tools {
            let _ = app.notify_tool_list_changed().await;
        }
        if prompts {
            let _ = app.notify_prompt_list_changed().await;
        }
        if documents {
            let _ = app.notify_resource_list_changed().await;
        }
        let listeners = self.0.listeners.lock().unwrap_or_else(PoisonError::into_inner).clone();
        for sink in listeners {
            if tools {
                let _ = sink.notify_tool_list_changed().await;
            }
            if prompts {
                let _ = sink.notify_prompt_list_changed().await;
            }
            if documents {
                let _ = sink.notify_resource_list_changed().await;
            }
        }
    }

    /// Writes down what a running server offers now.
    async fn ask_again(&self, name: &str) {
        let seat = {
            let seats = self.0.seats.lock().unwrap_or_else(PoisonError::into_inner);
            seats.get(name).cloned()
        };
        let Some(seat) = seat else { return };
        // What one in a box offers says nothing about the one on this
        // computer.
        let link = seat.lock().await.as_ref().and_then(|(server, _, link)| {
            matches!(server.at, At::Here(_)).then(|| Arc::clone(link))
        });
        if let Some(link) = link
            && let Ok(offer) = link.offer().await
        {
            // What cannot be written down now is heard again next time.
            let _ = offer::hear(self.0.servers.folder(), name, offer);
        }
    }

    /// The connection to a server, made now when there is none.
    async fn link(
        &self,
        server: &Served,
        app: &RequestContext<RoleServer>,
    ) -> std::result::Result<Arc<Link>, Trouble> {
        let seat = {
            let mut seats = self.0.seats.lock().unwrap_or_else(PoisonError::into_inner);
            Arc::clone(seats.entry(server.name.clone()).or_default())
        };
        let mut seat = seat.lock().await;
        let since = match &server.at {
            At::Here(server) => self.0.around.vault.since(server),
            At::InBox(_) | At::Browser => Since::default(),
        };
        if let Some((was, then, link)) = &*seat
            && !link.is_closed()
            && was.is_same(server)
            && *then == since
        {
            return Ok(Arc::clone(link));
        }
        end(seat.take());
        let known = offer::load(self.0.servers.folder(), &server.name).ok().flatten();
        let no_greeting = known.is_some_and(|known| known.now().no_greeting);
        let relay = Relay::new(&server.name, app, self.0.changed.clone());
        let around = &self.0.around;
        let link = match &server.at {
            At::Here(server) => Link::open(server, around, relay, no_greeting).await?,
            At::InBox(words) => Link::open_in_box(words, around, relay, no_greeting).await?,
            At::Browser => Link::open_browser(self.0.app, around, relay).await?,
        };
        let link = Arc::new(link);
        *seat = Some((server.clone(), since, Arc::clone(&link)));
        // It may offer something else than last time.
        let _ = self.0.changed.send(server.name.clone());
        Ok(link)
    }

    /// Sends one request to the server it is for.
    async fn ask(
        &self,
        name: &str,
        request: ClientRequest,
        app: &RequestContext<RoleServer>,
    ) -> std::result::Result<(ServerResult, Arc<Link>), No> {
        let view = self.view();
        let Some(server) = view.server(name) else {
            return Err(No::Trouble(Trouble::Other("it is off.".to_owned())));
        };
        let folder = self.0.servers.folder();
        // The person's list is about the servers of this computer.
        let is_here = matches!(server.at, At::Here(_));
        let trouble = |why: Trouble| {
            if is_here {
                activity::failed(folder, name, &why);
                return No::Trouble(why);
            }
            No::InBox(why)
        };
        let link = tokio::select! {
            link = self.link(server, app) => link.map_err(trouble)?,
            () = app.ct.cancelled() => return Err(No::GivenUp),
        };
        let answer = link.send(request, app.meta.get_progress_token(), app.ct.cancelled()).await;
        if answer.is_ok() && is_here {
            activity::works(folder, name);
        }
        match answer {
            Ok(answer) => Ok((answer, link)),
            Err(ServiceError::McpError(said)) => Err(No::Said(link.scrub_error(said))),
            Err(ServiceError::Cancelled { .. }) => Err(No::GivenUp),
            Err(why) => Err(trouble(link.trouble(&why).await)),
        }
    }

    /// Calls a tool, and writes down that it was called.
    async fn call(
        &self,
        place: &Place,
        params: CallToolRequestParams,
        app: &RequestContext<RoleServer>,
    ) -> std::result::Result<CallToolResponse, ErrorData> {
        let going =
            activity::begin(self.0.servers.folder(), &place.server, &place.name, self.0.app);
        let begun = Instant::now();
        let answer = self.answer(place, params, app).await;
        let failed = match &answer {
            Ok(CallToolResponse::Complete(result)) => result.is_error == Some(true),
            Ok(_) => false,
            Err(_) => true,
        };
        drop(going);
        let millis = u64::try_from(begun.elapsed().as_millis()).unwrap_or(u64::MAX);
        let (server, tool) = (place.server.clone(), place.name.clone());
        self.write_down(Event::Served { app: self.0.app, server, tool, failed, millis });
        answer
    }

    async fn answer(
        &self,
        place: &Place,
        mut params: CallToolRequestParams,
        app: &RequestContext<RoleServer>,
    ) -> std::result::Result<CallToolResponse, ErrorData> {
        params.name = Cow::Owned(place.name.clone());
        // What the app tells its own servers is nobody else's.
        params.meta = None;
        let request = ClientRequest::CallToolRequest(CallToolRequest::new(params.clone()));
        let (answer, link) = match self.ask(&place.server, request, app).await {
            Ok(answered) => answered,
            Err(No::Said(said)) => return Err(said),
            Err(No::GivenUp) => return Ok(sorry("The call was given up.")),
            Err(No::Trouble(why)) => return Ok(sorry(&words(&place.server, &why))),
            Err(No::InBox(why)) => return Ok(sorry(&words_in_box(&place.server, &why))),
        };
        let result = match answer {
            ServerResult::CallToolResult(result) => result,
            // The server wants to know something first.
            ServerResult::InputRequiredResult(asks) if link.service().service().is_modern => {
                return Ok(CallToolResponse::InputRequired(link.scrub(asks)?));
            }
            // An older app is asked in the older way, and the answers go into
            // a call that starts again.
            ServerResult::InputRequiredResult(_) => match link.service().call_tool(params).await {
                Ok(result) => result,
                Err(ServiceError::McpError(said)) => return Err(link.scrub_error(said)),
                Err(why) => {
                    let why = link.trouble(&why).await;
                    return Ok(sorry(&words(&place.server, &why)));
                }
            },
            ServerResult::EmptyResult(_) => CallToolResult::success(Vec::new()),
            _ => return Ok(sorry(&format!("{} gave an answer rv cannot read.", place.server))),
        };
        Ok(CallToolResponse::Complete(link.scrub(result)?))
    }

    fn write_down(&self, event: Event) {
        let at = Timestamp::now();
        let entry = Entry {
            id: rv_core::new_id(at),
            at,
            host: self.0.app.host(),
            session: None,
            cwd: self.0.cwd.clone(),
            in_box: None,
            event,
        };
        let _ = self.0.log.add(&entry);
    }

    /// Ends all servers at once, so that the app does not wait for each.
    async fn close(self) {
        let seats: Vec<Seat> = {
            let mut seats = self.0.seats.lock().unwrap_or_else(PoisonError::into_inner);
            seats.drain().map(|(_, seat)| seat).collect()
        };
        let mut ends = tokio::task::JoinSet::new();
        for seat in seats {
            ends.spawn(async move {
                let link = seat.lock().await.take();
                if let Some((.., link)) = link {
                    link.stop().await;
                }
            });
        }
        while ends.join_next().await.is_some() {}
    }
}

/// What the app gets to see now.
fn read(app: App, project: Option<&Path>, around: &Around, servers: &Servers) -> View {
    let about = around.inside.as_ref().map(|inside| inside.browser.about());
    let boxed = project.map(|project| Boxed { project, browser: about.as_deref() });
    View::read(app, boxed, servers)
}

/// Ends a connection without waiting for it.
fn end(link: Option<Sits>) {
    if let Some((.., link)) = link {
        tokio::spawn(async move { link.stop().await });
    }
}

/// What an agent reads when a server cannot be used, with what helps.
fn words(server: &str, why: &Trouble) -> String {
    format!(
        "{server} {why} This is not something you can fix. Tell the person to run this in a \
         terminal: {} mcp fix {server}",
        rv_core::paths::COMMAND_NAME
    )
}

/// The same about one that runs in the box, which rv has nothing to fix for.
fn words_in_box(server: &str, why: &Trouble) -> String {
    if let Trouble::Coming { .. } = why {
        return format!("The browser {why}");
    }
    format!(
        "{server} {why} It runs in this box. If it goes on, tell the person: a new box may help."
    )
}

/// An error that the model reads, instead of one that only the app sees.
fn sorry(text: &str) -> CallToolResponse {
    CallToolResponse::Complete(CallToolResult::error(vec![ContentBlock::text(text)]))
}

fn unknown_tool(name: &str) -> ErrorData {
    ErrorData::invalid_params(format!("There is no tool called {name}."), None)
}

impl No {
    fn into_error(self, server: &str) -> ErrorData {
        match self {
            Self::Said(said) => said,
            Self::GivenUp => ErrorData::internal_error("The request was given up.", None),
            Self::Trouble(why) => ErrorData::internal_error(words(server, &why), None),
            Self::InBox(why) => ErrorData::internal_error(words_in_box(server, &why), None),
        }
    }
}

/// Why a call that rv made again brought nothing.
async fn why_not(link: &Link, why: ServiceError) -> No {
    match why {
        ServiceError::McpError(said) => No::Said(link.scrub_error(said)),
        why => No::Trouble(link.trouble(&why).await),
    }
}

type Answer<T> = std::result::Result<T, ErrorData>;

impl ServerHandler for Gateway {
    fn get_info(&self) -> ServerConfig {
        let can = ServerCapabilities::builder()
            .enable_tools()
            .enable_tool_list_changed()
            .enable_prompts()
            .enable_prompts_list_changed()
            .enable_resources()
            .enable_resources_list_changed()
            .enable_completions()
            .build();
        ServerConfig::new(can)
            .with_server_info(Implementation::new("rv", env!("CARGO_PKG_VERSION")))
            .with_instructions(self.view().about())
    }

    async fn list_tools(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Answer<ListToolsResult> {
        Ok(ListToolsResult::with_all_items(self.view().listed()))
    }

    fn get_tool(&self, name: &str) -> Option<Tool> {
        self.view().listed().into_iter().find(|tool| tool.name == name)
    }

    async fn call_tool(
        &self,
        mut params: CallToolRequestParams,
        app: RequestContext<RoleServer>,
    ) -> Answer<CallToolResponse> {
        let view = self.view();
        if view.is_folded && params.name == FIND {
            let words = params.arguments.as_ref().and_then(|all| all.get("words")?.as_str());
            let found = view.find(words.unwrap_or_default()).to_string();
            let found = CallToolResult::success(vec![ContentBlock::text(found)]);
            return Ok(CallToolResponse::Complete(found));
        }
        if view.is_folded && params.name == USE {
            let mut all: JsonObject = params.arguments.take().unwrap_or_default();
            let name = all.get("name").and_then(|name| name.as_str()).unwrap_or_default();
            params.name = Cow::Owned(name.to_owned());
            params.arguments = all.shift_remove("arguments").and_then(|value| match value {
                serde_json::Value::Object(all) => Some(all),
                _ => None,
            });
        }
        match view.tool(&params.name) {
            Some(place) => self.call(place, params, &app).await,
            None => Err(unknown_tool(&params.name)),
        }
    }

    async fn list_prompts(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Answer<ListPromptsResult> {
        Ok(ListPromptsResult::with_all_items(self.view().prompts.clone()))
    }

    async fn get_prompt(
        &self,
        mut params: GetPromptRequestParams,
        app: RequestContext<RoleServer>,
    ) -> Answer<GetPromptResponse> {
        let view = self.view();
        let place = view.prompt(&params.name).ok_or_else(|| {
            ErrorData::invalid_params(format!("There is no prompt called {}.", params.name), None)
        })?;
        params.name.clone_from(&place.name);
        params.meta = None;
        let request = ClientRequest::GetPromptRequest(GetPromptRequest::new(params.clone()));
        let answer = self.ask(&place.server, request, &app).await;
        let (answer, link) = answer.map_err(|no| no.into_error(&place.server))?;
        match answer {
            ServerResult::GetPromptResult(result) => {
                Ok(GetPromptResponse::Complete(link.scrub(result)?))
            }
            ServerResult::InputRequiredResult(asks) if link.service().service().is_modern => {
                Ok(GetPromptResponse::InputRequired(link.scrub(asks)?))
            }
            ServerResult::InputRequiredResult(_) => {
                let result = match link.service().get_prompt(params).await {
                    Ok(result) => result,
                    Err(why) => return Err(why_not(&link, why).await.into_error(&place.server)),
                };
                Ok(GetPromptResponse::Complete(link.scrub(result)?))
            }
            _ => Err(unreadable(&place.server)),
        }
    }

    async fn list_resources(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Answer<ListResourcesResult> {
        Ok(ListResourcesResult::with_all_items(self.view().resources.clone()))
    }

    async fn list_resource_templates(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Answer<ListResourceTemplatesResult> {
        Ok(ListResourceTemplatesResult::with_all_items(self.view().templates.clone()))
    }

    async fn read_resource(
        &self,
        mut params: ReadResourceRequestParams,
        app: RequestContext<RoleServer>,
    ) -> Answer<ReadResourceResponse> {
        let view = self.view();
        let server = view.document(&params.uri).ok_or_else(|| {
            ErrorData::resource_not_found(format!("No server has {}.", params.uri), None)
        })?;
        params.meta = None;
        let request = ClientRequest::ReadResourceRequest(ReadResourceRequest::new(params.clone()));
        let answer = self.ask(server, request, &app).await;
        let (answer, link) = answer.map_err(|no| no.into_error(server))?;
        match answer {
            ServerResult::ReadResourceResult(result) => {
                Ok(ReadResourceResponse::Complete(link.scrub(result)?))
            }
            ServerResult::InputRequiredResult(asks) if link.service().service().is_modern => {
                Ok(ReadResourceResponse::InputRequired(link.scrub(asks)?))
            }
            ServerResult::InputRequiredResult(_) => {
                let result = match link.service().read_resource(params).await {
                    Ok(result) => result,
                    Err(why) => return Err(why_not(&link, why).await.into_error(server)),
                };
                Ok(ReadResourceResponse::Complete(link.scrub(result)?))
            }
            _ => Err(unreadable(server)),
        }
    }

    async fn complete(
        &self,
        mut params: CompleteRequestParams,
        app: RequestContext<RoleServer>,
    ) -> Answer<CompleteResult> {
        let view = self.view();
        let server = match &mut params.r#ref {
            Reference::Prompt(prompt) => view.prompt(&prompt.name).map(|place| {
                prompt.name.clone_from(&place.name);
                place.server.as_str()
            }),
            Reference::Resource(document) => view.document(&document.uri),
            _ => None,
        };
        let Some(server) = server else { return Ok(CompleteResult::default()) };
        params.meta = None;
        let request = ClientRequest::CompleteRequest(CompleteRequest::new(params));
        // Only a help while typing: without an answer there is none.
        match self.ask(server, request, &app).await {
            Ok((ServerResult::CompleteResult(result), link)) => link.scrub(result),
            _ => Ok(CompleteResult::default()),
        }
    }

    fn accepted_subscription_filter(&self, _: &SubscriptionFilter) -> Option<SubscriptionFilter> {
        let all = SubscriptionFilter::builder().tools_list_changed().prompts_list_changed();
        Some(all.resources_list_changed().build())
    }

    async fn listen(&self, app: SubscriptionContext) -> Answer<()> {
        let mine = app.sink().id().clone();
        let listeners = || self.0.listeners.lock().unwrap_or_else(PoisonError::into_inner);
        listeners().push(app.sink().clone());
        app.cancelled().await;
        listeners().retain(|sink| *sink.id() != mine);
        Ok(())
    }
}

fn unreadable(server: &str) -> ErrorData {
    ErrorData::internal_error(format!("{server} gave an answer rv cannot read."), None)
}
