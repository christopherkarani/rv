//! What a server says to an app without being asked: how far it is, that its
//! tools changed, a question for the person.
//!
//! rv passes it on to the app that is being served. Without an app, while a
//! person adds the server, there is nobody to ask.

#![expect(deprecated, reason = "servers still use sampling, roots and logging")]

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use rmcp::model::{
    ClientCapabilities, ClientConfig, CreateMessageRequestParams, CreateMessageResult,
    ElicitRequestParams, ElicitResult, ElicitationAction, Implementation, ListRootsResult,
    LoggingMessageNotificationParam, ProgressNotificationParam, ProgressToken, ProtocolVersion,
    ServerNotification,
};
use rmcp::service::{NotificationContext, RequestContext};
use rmcp::{ClientHandler, ErrorData, Peer, RoleClient, RoleServer, ServiceError};
use tokio::sync::mpsc::UnboundedSender;

/// rv, as a server sees it.
#[derive(Clone, Default)]
pub(crate) struct Relay {
    /// The app, when there is one.
    app: Option<Peer<RoleServer>>,
    /// What the app can do for a server.
    can: ClientCapabilities,
    /// Whether it speaks the newer protocol: it only answers questions that
    /// come as the answer to a call of its own.
    pub(crate) is_modern: bool,
    /// Told when what the server offers changed.
    changed: Option<UnboundedSender<String>>,
    server: String,
    /// The app's name for each call's progress, by rv's.
    progress: Arc<Mutex<HashMap<ProgressToken, ProgressToken>>>,
}

impl Relay {
    pub(crate) fn new(
        server: &str,
        app: &RequestContext<RoleServer>,
        changed: UnboundedSender<String>,
    ) -> Self {
        let theirs = app.client_capabilities().unwrap_or_default();
        let mut can = ClientCapabilities::default();
        can.elicitation = theirs.elicitation;
        can.sampling = theirs.sampling;
        can.roots = theirs.roots;
        let version = app.protocol_version();
        Self {
            app: Some(app.peer.clone()),
            can,
            is_modern: version.is_some_and(|version| version >= ProtocolVersion::NO_INITIALIZE),
            changed: Some(changed),
            server: server.to_owned(),
            progress: Arc::default(),
        }
    }

    /// Progress on rv's call is progress on the app's.
    pub(crate) fn follow(&self, mine: &ProgressToken, theirs: ProgressToken) {
        let mut progress = self.progress.lock().unwrap_or_else(PoisonError::into_inner);
        progress.insert(mine.clone(), theirs);
    }

    pub(crate) fn unfollow(&self, mine: &ProgressToken) {
        self.progress.lock().unwrap_or_else(PoisonError::into_inner).remove(mine);
    }

    fn has_changed(&self) {
        if let Some(changed) = &self.changed {
            let _ = changed.send(self.server.clone());
        }
    }

    fn askable(&self) -> Result<&Peer<RoleServer>, ErrorData> {
        let app = self.app.as_ref().filter(|_| !self.is_modern);
        app.ok_or_else(|| ErrorData::invalid_request("There is nobody to ask here.", None))
    }
}

fn passed_on(why: ServiceError) -> ErrorData {
    match why {
        ServiceError::McpError(said) => said,
        why => ErrorData::internal_error(why.to_string(), None),
    }
}

impl ClientHandler for Relay {
    fn get_info(&self) -> ClientConfig {
        ClientConfig::new(self.can.clone(), Implementation::new("rv", env!("CARGO_PKG_VERSION")))
    }

    async fn create_message(
        &self,
        params: CreateMessageRequestParams,
        _: RequestContext<RoleClient>,
    ) -> Result<CreateMessageResult, ErrorData> {
        self.askable()?.create_message(params).await.map_err(passed_on)
    }

    async fn list_roots(
        &self,
        _: RequestContext<RoleClient>,
    ) -> Result<ListRootsResult, ErrorData> {
        self.askable()?.list_roots().await.map_err(passed_on)
    }

    async fn create_elicitation(
        &self,
        params: ElicitRequestParams,
        _: RequestContext<RoleClient>,
    ) -> Result<ElicitResult, ErrorData> {
        match self.askable() {
            Ok(app) => app.create_elicitation(params).await.map_err(passed_on),
            Err(_) => Ok(ElicitResult::new(ElicitationAction::Decline)),
        }
    }

    async fn on_progress(
        &self,
        mut params: ProgressNotificationParam,
        _: NotificationContext<RoleClient>,
    ) {
        let theirs = {
            let progress = self.progress.lock().unwrap_or_else(PoisonError::into_inner);
            progress.get(&params.progress_token).cloned()
        };
        if let (Some(app), Some(theirs)) = (&self.app, theirs) {
            params.progress_token = theirs;
            let _ = app.notify_progress(params).await;
        }
    }

    async fn on_logging_message(
        &self,
        params: LoggingMessageNotificationParam,
        _: NotificationContext<RoleClient>,
    ) {
        if let Some(app) = &self.app {
            let said = rmcp::model::LoggingMessageNotification::new(params);
            let _ =
                app.send_notification(ServerNotification::LoggingMessageNotification(said)).await;
        }
    }

    async fn on_tool_list_changed(&self, _: NotificationContext<RoleClient>) {
        self.has_changed();
    }

    async fn on_prompt_list_changed(&self, _: NotificationContext<RoleClient>) {
        self.has_changed();
    }

    async fn on_resource_list_changed(&self, _: NotificationContext<RoleClient>) {
        self.has_changed();
    }
}
