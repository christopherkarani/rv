//! An app on one side, servers on the other, and rv between them.

#![allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing, missing_docs)]

mod world;

use std::time::Duration;

use rmcp::model::{ElicitationAction, ProgressNotificationParam, ProgressToken};
use rv_core::App;
use rv_keys::Value;
use rv_log::Event;
use rv_mcp::{Server, Trouble};
use serde_json::json;
use world::{Asked, World, eventually};

#[tokio::test(flavor = "multi_thread")]
async fn a_program_runs_only_while_it_is_used() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    world.add(&world.program("other", &[]));
    let app = world.open(App::Claude).await;
    let names = app.tools().await;
    assert!(names.contains(&"acme__echo".to_owned()) && names.contains(&"other__echo".to_owned()));
    assert!(app.about().contains("Acme sells anvils."), "{}", app.about());
    assert_eq!(world.running(), 0);

    assert_eq!(app.call("acme__echo", json!({"text": "hello"})).await, Ok("hello".to_owned()));
    assert_eq!(app.call("acme__echo", json!({"text": "again"})).await, Ok("again".to_owned()));
    assert_eq!(world.running(), 1);
    assert_eq!(rv_mcp::activity::last(&world.folder(), "acme").unwrap().tool, "echo");

    app.close().await;
    assert_eq!(world.running(), 0);
    let served: Vec<_> = world.log().into_iter().rev().map(|entry| entry.event).collect();
    let Event::Served { app, server, tool, failed, .. } = &served[0] else { panic!("{served:?}") };
    assert_eq!(
        (*app, server.as_str(), tool.as_str(), *failed),
        (App::Claude, "acme", "echo", false)
    );
    assert_eq!(served.len(), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn many_first_calls_start_one_program() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    let app = world.open(App::Codex).await;
    let calls = (0..8).map(|n| {
        let app = app.clone();
        tokio::spawn(async move {
            app.call("acme__echo", json!({"text": n.to_string()})).await == Ok(n.to_string())
        })
    });
    for call in calls.collect::<Vec<_>>() {
        assert!(call.await.unwrap());
    }
    assert_eq!(world.running(), 1);
    app.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_person_turns_it_off_while_the_app_is_open() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    let app = world.open(App::Claude).await;
    app.call("acme__echo", json!({})).await.unwrap();
    world.servers().edit("acme", |acme| acme.on = false).unwrap();
    eventually(|| app.heard_of_tools() == 1 && world.running() == 0).await;
    assert!(app.tools().await.is_empty());
    assert!(app.call("acme__echo", json!({})).await.unwrap_err().contains("no tool called"));
    world.servers().edit("acme", |acme| acme.on = true).unwrap();
    eventually(|| app.heard_of_tools() == 2).await;
    assert_eq!(app.call("acme__echo", json!({"text": "back"})).await, Ok("back".to_owned()));
    app.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_new_tool_waits_for_the_person() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    let app = world.open(App::Claude).await;
    app.call("acme__grow", json!({})).await.unwrap();
    let folder = world.folder();
    let changes = || rv_mcp::offer::load(&folder, "acme").unwrap().unwrap().changes().len();
    eventually(|| changes() == 1).await;
    assert!(!app.tools().await.contains(&"acme__grown".to_owned()));
    rv_mcp::offer::accept(&folder, "acme").unwrap();
    eventually(|| app.heard_of_tools() == 1).await;
    assert!(app.tools().await.contains(&"acme__grown".to_owned()));
    app.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_program_that_ends_says_why_and_starts_again() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    let app = world.open(App::Claude).await;
    let said = app.call("acme__crash", json!({})).await.unwrap_err();
    assert!(said.contains("acme stopped. It said: Error: out of anvils"), "{said}");
    assert!(said.contains("rv2 mcp fix acme"), "{said}");
    assert_eq!(app.call("acme__echo", json!({"text": "up"})).await, Ok("up".to_owned()));
    app.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn progress_and_giving_up_reach_the_server() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    let app = world.open(App::Claude).await;
    let handle = app.start("acme__slow", json!({})).await;
    let token = handle.progress_token.clone();
    eventually(|| app.progress() == [(token.clone(), 0.5)]).await;
    handle.cancel(None).await.unwrap();
    eventually(|| world.folder().join("cancelled").exists()).await;
    let _: Vec<(ProgressToken, f64)> = app.progress();
    let _ = ProgressNotificationParam::new(token, 0.0);
    app.close().await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_can_ask_the_person_through_the_app() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    let app = world.open_as(App::Claude, Asked::Answers("XL")).await;
    assert_eq!(app.call("acme__ask", json!({})).await, Ok(r#"{"size":"XL"}"#.to_owned()));
    app.close().await;
    // An app that cannot ask, and says so.
    let app = world.open(App::Claude).await;
    assert_eq!(app.call("acme__ask", json!({})).await, Ok("null".to_owned()));
    app.close().await;
    let _ = ElicitationAction::Accept;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_without_a_greeting_works_and_is_remembered() {
    let world = World::new();
    world.add(&world.program("acme", &["modern"]));
    assert!(world.catalog("acme").accepted.no_greeting);
    let app = world.open(App::Claude).await;
    assert_eq!(app.call("acme__echo", json!({"text": "new"})).await, Ok("new".to_owned()));
    app.close().await;
}

/// Made up here, and nobody's.
const VALUE: &str = "acme_live_9Kd2LmXz7TnRk4Ws8YbQ";

#[tokio::test(flavor = "multi_thread")]
async fn a_program_gets_a_stand_in_and_the_agent_nothing() {
    let world = World::new();
    world.key("ACME_KEY", "api.acme.test", VALUE);
    let mut acme = world.program("acme", &[]);
    acme.keys = vec!["ACME_KEY".into()];
    world.add(&acme);
    let app = world.open(App::Claude).await;
    let held = app.call("acme__variable", json!({"text": "ACME_KEY"})).await.unwrap();
    assert!(held.starts_with("acme_live_") && held.len() == VALUE.len() && held != VALUE, "{held}");
    assert!(
        app.call("acme__variable", json!({"text": "HTTPS_PROXY"}))
            .await
            .unwrap()
            .contains("127.0.0.1")
    );
    // The program found it somewhere else and shows it to the agent.
    let shown = app.call("acme__echo", json!({"text": format!("key={VALUE}")})).await.unwrap();
    assert!(!shown.contains(VALUE) && shown.starts_with("key=acme_live_"), "{shown}");
    app.close().await;
    let left = std::fs::read_dir(world.folder().join("run")).unwrap().count();
    assert_eq!(left, 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_value_of_its_own_is_given_to_that_server_alone() {
    let world = World::new();
    let mut acme = world.program("acme", &[]);
    acme.own = vec!["ACME_SECRET".into()];
    world.vault().keep_own("acme", &acme.how, "ACME_SECRET", &Value::new(VALUE.into())).unwrap();
    world.add(&acme);
    let app = world.open(App::Claude).await;
    let shown = app.call("acme__variable", json!({"text": "ACME_SECRET"})).await.unwrap();
    assert!(!shown.contains(VALUE) && shown.len() == VALUE.len(), "{shown}");
    app.close().await;
    let text = std::fs::read_to_string(world.servers().file()).unwrap();
    assert!(text.contains("ACME_SECRET") && !text.contains(VALUE), "{text}");
}

#[test]
fn what_is_wrong_is_said_plainly() {
    let world = World::new();
    let look = |server: &Server| rv_mcp::look(server, &world.around()).unwrap_err();
    let mut missing = world.program("missing", &[]);
    if let rv_mcp::How::Program { program, .. } = &mut missing.how {
        *program = "no-such-program-of-acme".into();
    }
    assert_eq!(look(&missing), Trouble::NotInstalled("no-such-program-of-acme".into()));

    let mut broken = world.program("broken", &["broken", "${ACME_KEY}"]);
    broken.own = vec!["ACME_KEY".into()];
    world.vault().keep_own("broken", &broken.how, "ACME_KEY", &Value::new(VALUE.into())).unwrap();
    let said = match look(&broken) {
        Trouble::Stopped(Some(said)) => said,
        other => panic!("{other:?}"),
    };
    assert!(said.starts_with("Error: ACME_KEY acme_live_") && !said.contains(VALUE), "{said}");

    let mut no_key = world.program("acme", &[]);
    no_key.own = vec!["ACME_KEY".into()];
    assert!(matches!(look(&no_key), Trouble::NoKey(_)));
    let closed = world.address("closed", "http://127.0.0.1:9/mcp");
    assert_eq!(look(&closed), Trouble::Unreachable("127.0.0.1:9".into()));
    let open = world.address("open", "http://acme.test/mcp");
    assert!(look(&open).to_string().contains("everybody on the way"));
}

/// Some programs run on when nobody talks to them any more, and `npx` starts
/// another program that does the work.
#[test]
fn no_program_is_left_behind() {
    let world = World::new();
    let mut server = world.program("stays", &[]);
    if let rv_mcp::How::Program { program, arguments, .. } = &mut server.how {
        *arguments = vec!["-c".into(), format!("'{program}' stays; true")];
        *program = "/bin/sh".into();
    }
    rv_mcp::look(&server, &world.around()).unwrap();
    assert_eq!(world.running(), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_app_that_leaves_at_once_is_no_error() {
    let world = World::new();
    let (app, rv) = tokio::io::duplex(1024);
    drop(app);
    let paths = world.paths();
    let serve = rv_mcp::serve_over(App::Claude, &paths, world.around(), tokio::io::split(rv));
    tokio::time::timeout(Duration::from_secs(5), serve).await.unwrap().unwrap();
}
