//! An agent in a box, and the servers outside of it. The box is played by this
//! test: it asks for the name and connects the way `msb` does.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod world;

use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use rv_core::App;
use rv_keys::Value;
use rv_keys::proxy::{Outside, Proxy};
use rv_log::Event;
use rv_mcp::{ForBox, ROOM};
use serde_json::json;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpStream, UdpSocket};
use world::{Asked, Talk, World, eventually};

const PROJECT: &str = "/home/ann/shop";
const VALUE: &str = "acme_live_0123456789abcdef";

fn boxed(world: &World) -> (ForBox, Proxy) {
    let paths = world.paths();
    let (servers, room) =
        ForBox::start(App::Claude, Path::new(PROJECT), &paths, world.around()).unwrap();
    let rooms = HashMap::from([(ROOM.to_owned(), room)]);
    let proxy = Proxy::start_for_box(Vec::new(), Arc::new(|_| {}), Outside::default(), rooms);
    (servers, proxy.unwrap())
}

/// The way from a program in the box to the servers.
async fn way(proxy: &Proxy) -> TcpStream {
    let mut question = vec![7, 9, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    for label in ROOM.split('.') {
        question.push(u8::try_from(label.len()).unwrap());
        question.extend(label.as_bytes());
    }
    question.extend([0, 0, 1, 0, 1]);
    let asks = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    asks.send_to(&question, proxy.names().unwrap()).await.unwrap();
    let mut said = [0; 512];
    let (length, _) = asks.recv_from(&mut said).await.unwrap();
    let [a, b, c, d] = *said[..length].last_chunk().unwrap();

    let mut stream = TcpStream::connect(proxy.address()).await.unwrap();
    let who = base64::engine::general_purpose::STANDARD.encode(format!("rv:{}", proxy.password()));
    let place = format!("{a}.{b}.{c}.{d}:80");
    let request = format!(
        "CONNECT {place} HTTP/1.1\r\nHost: {place}\r\nProxy-Authorization: Basic {who}\r\n\r\n"
    );
    stream.write_all(request.as_bytes()).await.unwrap();
    let mut answer = Vec::new();
    while !answer.ends_with(b"\r\n\r\n") {
        answer.push(stream.read_u8().await.unwrap());
    }
    assert!(answer.starts_with(b"HTTP/1.1 200"), "{}", String::from_utf8_lossy(&answer));
    stream
}

async fn over(blocking: impl FnOnce() + Send + 'static) {
    tokio::task::spawn_blocking(blocking).await.unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_boxed_agent_uses_the_servers_outside() {
    let world = World::new();
    let mut acme = world.program("acme", &[]);
    acme.own = vec!["ACME_KEY".into()];
    world.vault().keep_own("acme", &acme.how, "ACME_KEY", &Value::new(VALUE.into())).unwrap();
    world.add(&acme);
    let (servers, proxy) = boxed(&world);

    let app = Talk::over(way(&proxy).await, Asked::Cannot).await;
    assert!(app.about().contains("outside the box"), "{}", app.about());
    assert_eq!(app.call("acme__echo", json!({"text": "hi"})).await, Ok("hi".to_owned()));
    let shown = app.call("acme__variable", json!({"name": "ACME_KEY"})).await.unwrap();
    assert!(!shown.contains(VALUE), "{shown}");
    let log = world.log();
    let served = log.iter().find(|entry| matches!(entry.event, Event::Served { .. })).unwrap();
    assert_eq!(served.cwd.as_deref(), Some(Path::new(PROJECT)));

    // A second program of the same box has a gateway of its own.
    let other = Talk::over(way(&proxy).await, Asked::Cannot).await;
    assert_eq!(other.call("acme__echo", json!({"text": "two"})).await, Ok("two".to_owned()));
    assert_eq!(world.running(), 2);

    // The box is gone, and nothing of it stays behind.
    over(move || drop(servers)).await;
    assert_eq!(world.running(), 0);
    over(move || drop(proxy)).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn what_uses_this_computer_stays_out_until_a_person_says_so() {
    let world = World::new();
    world.add(&world.program("acme", &[]));
    world.add(&world.program("desktop-commander", &[]));
    let (servers, proxy) = boxed(&world);
    let app = Talk::over(way(&proxy).await, Asked::Cannot).await;
    let has = |tools: &[String]| tools.iter().any(|tool| tool.starts_with("desktop"));
    assert!(!has(&app.tools().await) && !app.about().contains("desktop"));
    let refused = app.call("desktop-commander__echo", json!({"text": "hi"})).await.unwrap_err();
    assert!(!refused.is_empty() && world.running() == 0);

    let let_in = |project: &'static str| {
        world.servers().edit("desktop-commander", |server| {
            server.boxes.insert(project.into(), true);
        })
    };
    let_in("/home/ann/blog").unwrap();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert!(!has(&app.tools().await), "that was for the boxes of another project");
    let_in(PROJECT).unwrap();
    eventually(|| app.heard_of_tools() > 0).await;
    assert!(has(&app.tools().await));
    over(move || drop((servers, proxy))).await;
}
