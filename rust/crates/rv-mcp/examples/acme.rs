//! A small MCP server for the tests: a program like those that people add.
//!
//! It writes down in `ACME_FOLDER` that it runs, so that a test can see when
//! it started and that it ended.

#![allow(clippy::unwrap_used, clippy::panic, missing_docs)]

use std::borrow::Cow;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use rmcp::model::{
    CallToolRequestParams, CallToolResponse, CallToolResult, ContentBlock, ElicitRequestParams,
    ElicitationSchema, Implementation, ListToolsResult, PaginatedRequestParams,
    ProgressNotificationParam, ProtocolVersion, ServerCapabilities, ServerConfig, Tool,
};
use rmcp::service::RequestContext;
use rmcp::{ErrorData, RoleServer, ServerHandler, ServiceExt as _};
use serde_json::{Map, json};

#[derive(Clone, Default)]
struct Acme {
    more: Arc<AtomicBool>,
    modern: bool,
}

fn folder() -> PathBuf {
    std::env::var_os("ACME_FOLDER").unwrap().into()
}

fn say(text: impl Into<String>) -> CallToolResponse {
    CallToolResponse::Complete(CallToolResult::success(vec![ContentBlock::text(text)]))
}

impl ServerHandler for Acme {
    fn get_info(&self) -> ServerConfig {
        let can = ServerCapabilities::builder().enable_tools().enable_tool_list_changed().build();
        ServerConfig::new(can)
            .with_server_info(Implementation::new("acme", "1.0"))
            .with_instructions("Acme sells anvils.")
    }

    fn supported_protocol_versions(&self) -> Cow<'static, [ProtocolVersion]> {
        if self.modern {
            vec![ProtocolVersion::V_2026_07_28].into()
        } else {
            vec![ProtocolVersion::V_2025_06_18].into()
        }
    }

    async fn list_tools(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, ErrorData> {
        let mut names = vec!["echo", "variable", "slow", "ask", "crash", "grow"];
        if self.more.load(Ordering::Relaxed) {
            names.push("grown");
        }
        let tool = |name: &str| Tool::new(name.to_owned(), format!("Does {name}"), Map::new());
        Ok(ListToolsResult::with_all_items(names.into_iter().map(tool).collect()))
    }

    async fn call_tool(
        &self,
        call: CallToolRequestParams,
        app: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, ErrorData> {
        let all = call.arguments.unwrap_or_default();
        let text = all.get("text").and_then(|text| text.as_str()).unwrap_or_default().to_owned();
        Ok(match call.name.as_ref() {
            "echo" => say(text),
            "variable" => say(std::env::var(&text).unwrap_or_default()),
            "slow" => {
                if let Some(token) = app.meta.get_progress_token() {
                    let half = ProgressNotificationParam::new(token, 0.5);
                    app.peer.notify_progress(half).await.unwrap();
                }
                tokio::select! {
                    () = app.ct.cancelled() => {
                        std::fs::write(folder().join("cancelled"), "").unwrap();
                        say("cancelled")
                    }
                    () = tokio::time::sleep(Duration::from_secs(20)) => say("done"),
                }
            }
            "ask" => {
                let schema = ElicitationSchema::builder().required_string("size").build().unwrap();
                let asks = ElicitRequestParams::FormElicitationParams {
                    meta: None,
                    message: "Which size?".to_owned(),
                    requested_schema: schema,
                };
                let answer = app.peer.create_elicitation(asks).await;
                say(format!("{}", json!(answer.map(|answer| answer.content).ok())))
            }
            "crash" => {
                eprintln!("Loading…\nError: out of anvils\n    at main (acme.js:3)");
                std::process::exit(3);
            }
            "grow" => {
                self.more.store(true, Ordering::Relaxed);
                app.peer.notify_tool_list_changed().await.unwrap();
                say("grown")
            }
            _ => return Err(ErrorData::invalid_params("no such tool", None)),
        })
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let mut words = std::env::args().skip(1);
    let word = words.next().unwrap_or_default();
    if word == "broken" {
        eprintln!("npm warn old thing\nError: ACME_KEY {} is wrong", words.next().unwrap());
        return;
    }
    let mine = folder().join(format!("runs-{}", std::process::id()));
    std::fs::write(&mine, "").unwrap();
    let acme = Acme { modern: word == "modern", ..Acme::default() };
    let service = acme.serve(rmcp::transport::stdio()).await;
    if let Ok(service) = service {
        let _ = service.waiting().await;
    }
    if word == "stays" {
        std::future::pending::<()>().await;
    }
    let _ = std::fs::remove_file(mine);
}
