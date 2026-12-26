//! A home of its own, a store in memory, and an app to talk through.

#![allow(dead_code, unreachable_pub)]

pub mod site;

use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use rmcp::model::{
    CallToolRequest, CallToolRequestParams, ClientCapabilities, ClientConfig, ClientRequest,
    ElicitRequestParams, ElicitResult, ElicitationAction, Implementation, JsonObject,
    ProgressNotificationParam, ProgressToken,
};
use rmcp::service::{
    NotificationContext, PeerRequestOptions, RequestContext, RequestHandle, RunningService,
};
use rmcp::{ClientHandler, ErrorData, RoleClient, ServiceExt as _};
use rv_core::{App, Paths, Result};
use rv_keys::store::{self, Store};
use rv_keys::{Key, KeyKind, Site, Value};
use rv_log::{Entry, Log};
use rv_mcp::{Around, Catalog, How, Server, Servers, Vault};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::task::JoinHandle;

#[derive(Default)]
struct InMemory(Mutex<HashMap<String, String>>);

impl Store for InMemory {
    fn put(&self, name: &str, value: &Value) -> Result<()> {
        self.0.lock().unwrap().insert(name.into(), value.expose().into());
        Ok(())
    }
    fn get(&self, name: &str) -> Result<Option<Value>> {
        Ok(self.0.lock().unwrap().get(name).cloned().map(Value::new))
    }
    fn forget(&self, name: &str) -> Result<()> {
        self.0.lock().unwrap().remove(name);
        Ok(())
    }
    fn called(&self) -> &'static str {
        "This test"
    }
}

pub struct World {
    home: tempfile::TempDir,
    store: Arc<InMemory>,
}

impl World {
    pub fn new() -> Self {
        Self { home: tempfile::tempdir().unwrap(), store: Arc::default() }
    }

    pub fn paths(&self) -> Paths {
        Paths::at(self.home.path().join(".rv2"), self.home.path())
    }

    pub fn folder(&self) -> PathBuf {
        self.paths().servers()
    }

    pub fn servers(&self) -> Servers {
        Servers::at(self.folder())
    }

    pub fn vault(&self) -> Vault {
        Vault::with_store(&self.paths(), Arc::<InMemory>::clone(&self.store))
    }

    pub fn around(&self) -> Around {
        Around::new(&self.paths(), self.vault(), Arc::new(|_| {}))
    }

    pub fn key(&self, name: &str, host: &str, value: &str) {
        let key = Key {
            name: name.into(),
            sites: vec![Site::new(host)],
            kind: KeyKind::Sent,
            which: None,
        };
        store::add(&self.paths().keys(), &*self.store, &key, &Value::new(value.into())).unwrap();
    }

    /// The example next to the tests, as a server's program.
    pub fn program(&self, name: &str, words: &[&str]) -> Server {
        let mut program = std::env::current_exe().unwrap();
        program.pop();
        program.set_file_name("examples");
        let how = How::Program {
            program: program.join("acme").to_str().unwrap().to_owned(),
            arguments: words.iter().map(|word| (*word).to_owned()).collect(),
            variables: BTreeMap::from([(
                "ACME_FOLDER".to_owned(),
                self.folder().to_str().unwrap().to_owned(),
            )]),
            folder: None,
        };
        std::fs::create_dir_all(self.folder()).unwrap();
        Server::new(name, how)
    }

    pub fn address(&self, name: &str, url: &str) -> Server {
        Server::new(name, How::Address { url: url.to_owned(), headers: BTreeMap::new() })
    }

    /// Adds a server as `rv mcp add` does.
    pub fn add(&self, server: &Server) {
        let (server, around) = (server.clone(), self.around());
        let looked = std::thread::spawn(move || (rv_mcp::look(&server, &around), server));
        let (offer, server) = looked.join().unwrap();
        rv_mcp::offer::save(&self.folder(), &server.name, &Catalog::new(offer.unwrap())).unwrap();
        self.servers().put(&server).unwrap();
        assert_eq!(self.running(), 0);
    }

    pub fn catalog(&self, name: &str) -> Catalog {
        rv_mcp::offer::load(&self.folder(), name).unwrap().unwrap()
    }

    /// How many of the example's programs run.
    pub fn running(&self) -> usize {
        let files = std::fs::read_dir(self.folder()).into_iter().flatten().flatten();
        let names = files.map(|file| file.file_name().to_string_lossy().into_owned());
        let runs = |name: &String| {
            // One that was killed leaves its file.
            let check = |id| std::process::Command::new("kill").args(["-0", id]).output().unwrap();
            name.strip_prefix("runs-").is_some_and(|id| check(id).status.success())
        };
        names.filter(runs).count()
    }

    pub fn log(&self) -> Vec<Entry> {
        Log::at(self.paths().log()).entries().unwrap().map(Result::unwrap).collect()
    }

    pub async fn open(&self, app: App) -> Talk {
        self.open_as(app, Asked::Cannot).await
    }

    pub async fn open_as(&self, app: App, asked: Asked) -> Talk {
        let (mine, rv) = tokio::io::duplex(1 << 16);
        let (paths, around) = (self.paths(), self.around());
        let rv = tokio::spawn(async move {
            rv_mcp::serve_over(app, &paths, around, tokio::io::split(rv)).await.unwrap();
        });
        let talk = Talk::over(mine, asked).await;
        *talk.rv.lock().unwrap() = Some(rv);
        talk
    }
}

/// What the app does when a server asks something.
#[derive(Clone, Copy)]
pub enum Asked {
    Cannot,
    Answers(&'static str),
}

#[derive(Clone)]
struct Person {
    asked: Asked,
    tools: Arc<AtomicUsize>,
    progress: Arc<Mutex<Vec<(ProgressToken, f64)>>>,
}

impl ClientHandler for Person {
    fn get_info(&self) -> ClientConfig {
        let can = match self.asked {
            Asked::Cannot => ClientCapabilities::default(),
            Asked::Answers(_) => ClientCapabilities::builder().enable_elicitation().build(),
        };
        ClientConfig::new(can, Implementation::new("an-app", "1"))
    }

    async fn create_elicitation(
        &self,
        _: ElicitRequestParams,
        _: RequestContext<RoleClient>,
    ) -> std::result::Result<ElicitResult, ErrorData> {
        let Asked::Answers(size) = self.asked else { panic!("asked an app that cannot ask") };
        let answer = serde_json::json!({ "size": size });
        Ok(ElicitResult::new(ElicitationAction::Accept).with_content(answer))
    }

    async fn on_progress(
        &self,
        params: ProgressNotificationParam,
        _: NotificationContext<RoleClient>,
    ) {
        self.progress.lock().unwrap().push((params.progress_token, params.progress));
    }

    async fn on_tool_list_changed(&self, _: NotificationContext<RoleClient>) {
        self.tools.fetch_add(1, Ordering::Relaxed);
    }
}

/// An open app.
#[derive(Clone)]
pub struct Talk {
    service: Arc<RunningService<RoleClient, Person>>,
    person: Person,
    rv: Arc<Mutex<Option<JoinHandle<()>>>>,
}

impl Talk {
    /// An app that reaches rv this way.
    pub async fn over(way: impl AsyncRead + AsyncWrite + Send + 'static, asked: Asked) -> Self {
        let person = Person { asked, tools: Arc::default(), progress: Arc::default() };
        let service = person.clone().serve(tokio::io::split(way)).await.unwrap();
        Self { service: Arc::new(service), person, rv: Arc::default() }
    }

    pub fn about(&self) -> String {
        self.service.peer().peer_info().unwrap().instructions.clone().unwrap()
    }

    pub async fn tools(&self) -> Vec<String> {
        let tools = self.service.peer().list_all_tools().await.unwrap();
        tools.into_iter().map(|tool| tool.name.to_string()).collect()
    }

    pub fn heard_of_tools(&self) -> usize {
        self.person.tools.load(Ordering::Relaxed)
    }

    pub fn progress(&self) -> Vec<(ProgressToken, f64)> {
        self.person.progress.lock().unwrap().clone()
    }

    fn params(name: &str, arguments: serde_json::Value) -> CallToolRequestParams {
        let arguments: JsonObject = serde_json::from_value(arguments).unwrap();
        CallToolRequestParams::new(name.to_owned()).with_arguments(arguments)
    }

    /// The text of the answer, or of the error.
    pub async fn call(
        &self,
        name: &str,
        arguments: serde_json::Value,
    ) -> std::result::Result<String, String> {
        let answer = self.service.peer().call_tool(Self::params(name, arguments)).await;
        let answer = answer.map_err(|why| why.to_string())?;
        let texts = answer.content.iter().filter_map(|part| Some(part.as_text()?.text.clone()));
        let text = texts.collect::<Vec<_>>().join("\n");
        if answer.is_error == Some(true) { Err(text) } else { Ok(text) }
    }

    /// Begins a call and does not wait for it.
    pub async fn start(
        &self,
        name: &str,
        arguments: serde_json::Value,
    ) -> RequestHandle<RoleClient> {
        let call = CallToolRequest::new(Self::params(name, arguments));
        let request = ClientRequest::CallToolRequest(call);
        let options = PeerRequestOptions::no_options();
        self.service.peer().send_cancellable_request(request, options).await.unwrap()
    }

    /// Closes the app, and waits until rv is gone.
    pub async fn close(self) {
        self.service.cancellation_token().cancel();
        let rv = self.rv.lock().unwrap().take().unwrap();
        tokio::time::timeout(Duration::from_secs(12), rv).await.unwrap().unwrap();
    }
}

/// Waits until something is so.
pub async fn eventually(is_so: impl Fn() -> bool) {
    let begun = Instant::now();
    while !is_so() {
        assert!(begun.elapsed() < Duration::from_secs(10), "it never happened");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}
