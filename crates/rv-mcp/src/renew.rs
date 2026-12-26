//! An address with a sign-in that several apps use at the same time.
//!
//! The library renews a sign-in for itself: each app that finds it run out
//! asks for a new one, even when another app got one in the same second. Many
//! services end the old one at that moment, so the apps kept throwing each
//! other out. Here an app looks first whether there is a new one already.

use std::collections::HashMap;
use std::pin::Pin;
use std::sync::Arc;

use futures_core::Stream;
use jiff::Timestamp;
use reqwest::header::{HeaderName, HeaderValue};
use rmcp::model::ClientJsonRpcMessage;
use rmcp::transport::auth::{AuthError, AuthorizationManager};
use rmcp::transport::streamable_http_client::{
    StreamableHttpClient, StreamableHttpError, StreamableHttpPostResponse,
    StreamableHttpResponseLimits,
};
use sse_stream::{Error as SseError, Sse};
use tokio::sync::Mutex;

use crate::vault::SignIn;

type Failed = StreamableHttpError<reqwest::Error>;
type Events = Pin<Box<dyn Stream<Item = Result<Sse, SseError>> + Send>>;
type Headers = HashMap<HeaderName, HeaderValue>;

/// Sends the sign-in that is kept now with every request.
#[derive(Clone)]
pub(crate) struct Renewing {
    client: reqwest::Client,
    manager: Arc<Mutex<AuthorizationManager>>,
    kept: SignIn,
}

impl Renewing {
    /// The manager knows the service, and keeps what it gets in `kept`.
    pub(crate) fn new(
        client: reqwest::Client,
        manager: AuthorizationManager,
        kept: SignIn,
    ) -> Self {
        Self { client, manager: Arc::new(Mutex::new(manager)), kept }
    }

    /// Sends a request. One whose sign-in is refused goes once more, with a
    /// new sign-in.
    async fn send<T, F>(
        &self,
        given: Option<String>,
        request: impl Fn(Option<String>) -> F + Send + Sync,
    ) -> Result<T, Failed>
    where
        F: Future<Output = Result<T, Failed>> + Send,
    {
        if given.is_some() {
            return request(given).await;
        }
        // Without a sign-in, the service says what it wants.
        let Some(token) = self.token(None).await? else { return request(None).await };
        match request(Some(token.clone())).await {
            Err(Failed::AuthRequired(asked)) => match self.token(Some(&token)).await? {
                Some(new) => request(Some(new)).await,
                None => Err(Failed::AuthRequired(asked)),
            },
            answer => answer,
        }
    }

    /// What to send, but not the one that was refused. `None` when the person
    /// has to sign in.
    async fn token(&self, refused: Option<&str>) -> Result<Option<String>, AuthError> {
        match self.find(refused).await {
            Ok(token) => Ok(Some(token)),
            Err(AuthError::AuthorizationRequired | AuthError::TokenRefreshRejected(_)) => Ok(None),
            Err(why) => Err(why),
        }
    }

    async fn find(&self, refused: Option<&str>) -> Result<String, AuthError> {
        if let Some(token) = self.good(refused).await? {
            return Ok(token);
        }
        let manager = self.manager.lock().await;
        let _turn = self.kept.turn().await?;
        // Whoever had the turn before may have renewed it.
        if let Some(token) = self.good(refused).await? {
            return Ok(token);
        }
        manager.refresh_token().await?;
        Ok(self.kept.token().await?.access_token)
    }

    /// The kept one, if it can still be used.
    async fn good(&self, refused: Option<&str>) -> Result<Option<String>, AuthError> {
        let token = self.kept.token().await?;
        let is_good =
            !token.has_run_out(Timestamp::now()) && refused != Some(token.access_token.as_str());
        Ok(is_good.then_some(token.access_token))
    }
}

impl StreamableHttpClient for Renewing {
    type Error = reqwest::Error;

    async fn post_message(
        &self,
        uri: Arc<str>,
        message: ClientJsonRpcMessage,
        session: Option<Arc<str>>,
        token: Option<String>,
        headers: Headers,
    ) -> Result<StreamableHttpPostResponse, Failed> {
        let limits = StreamableHttpResponseLimits::default();
        self.post_message_with_response_limits(uri, message, session, token, headers, limits).await
    }

    async fn post_message_with_response_limits(
        &self,
        uri: Arc<str>,
        message: ClientJsonRpcMessage,
        session: Option<Arc<str>>,
        token: Option<String>,
        headers: Headers,
        limits: StreamableHttpResponseLimits,
    ) -> Result<StreamableHttpPostResponse, Failed> {
        self.send(token, |token| {
            self.client.post_message_with_response_limits(
                uri.clone(),
                message.clone(),
                session.clone(),
                token,
                headers.clone(),
                limits,
            )
        })
        .await
    }

    async fn delete_session(
        &self,
        uri: Arc<str>,
        session: Arc<str>,
        token: Option<String>,
        headers: Headers,
    ) -> Result<(), Failed> {
        self.send(token, |token| {
            self.client.delete_session(uri.clone(), session.clone(), token, headers.clone())
        })
        .await
    }

    async fn get_stream(
        &self,
        uri: Arc<str>,
        session: Option<Arc<str>>,
        last: Option<String>,
        token: Option<String>,
        headers: Headers,
    ) -> Result<Events, Failed> {
        let most = StreamableHttpResponseLimits::default().max_sse_event_size;
        self.get_stream_with_max_sse_event_size(uri, session, last, token, headers, most).await
    }

    async fn get_stream_with_max_sse_event_size(
        &self,
        uri: Arc<str>,
        session: Option<Arc<str>>,
        last: Option<String>,
        token: Option<String>,
        headers: Headers,
        most: usize,
    ) -> Result<Events, Failed> {
        self.send(token, |token| {
            let (uri, session, last) = (uri.clone(), session.clone(), last.clone());
            let headers = headers.clone();
            self.client.get_stream_with_max_sse_event_size(uri, session, last, token, headers, most)
        })
        .await
    }
}
