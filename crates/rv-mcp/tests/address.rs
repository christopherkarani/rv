//! Servers that have an address: keys in headers, and signing in.

#![allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing, missing_docs)]

mod world;

use std::time::Duration;

use rv_core::App;
use rv_keys::Value;
use rv_mcp::{How, NoSignIn, Server, Stop, Trouble};
use serde_json::json;
use world::World;
use world::site::{KEY, Site, browser};

/// Longer than anything here takes.
const LONG: Duration = Duration::from_secs(10);

/// A server that wants a key in a header.
fn keyed(world: &World, site: &Site, path: &str) -> Server {
    let mut server = world.address("acme", &format!("{}{path}", site.base));
    let How::Address { headers, .. } = &mut server.how else { panic!() };
    headers.insert("X-Api-Key".into(), "${ACME_KEY}".into());
    server.own = vec!["ACME_KEY".into()];
    server
}

fn keep(world: &World, server: &Server, value: &str) {
    let value = Value::new(value.into());
    world.vault().keep_own(&server.name, &server.how, "ACME_KEY", &value).unwrap();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_key_travels_in_the_header_and_never_comes_back() {
    let world = World::new();
    let site = Site::open("");
    let server = keyed(&world, &site, "/keyed");
    keep(&world, &server, KEY);
    world.add(&server);
    assert_eq!(world.catalog("acme").accepted.title.as_deref(), Some("Acme"));
    let app = world.open(App::Claude).await;
    let shown = app.call("acme__headers", json!({})).await.unwrap();
    assert!(shown.contains("x-api-key") && !shown.contains(KEY), "{shown}");
    app.close().await;
}

/// The server has no copy: what a person does in `rv keys` counts at the next
/// call of an agent that is open.
#[tokio::test(flavor = "multi_thread")]
async fn a_key_that_was_swapped_or_removed_is_so_at_the_next_call() {
    let world = World::new();
    let site = Site::open("");
    let mut server = Server { own: Vec::new(), ..keyed(&world, &site, "/keyed") };
    let values = [("ACME_KEY".to_owned(), Value::new(KEY.into()))];
    world.vault().keep(&mut server, &values).unwrap();
    assert!(server.keys == ["ACME_KEY"] && server.own.is_empty());
    world.add(&server);
    let app = world.open(App::Claude).await;
    let call = || app.call("acme__headers", json!({}));
    assert!(call().await.unwrap().contains("x-api-key"));

    let put = |value: &str| {
        let key = world.vault().key("ACME_KEY").unwrap().unwrap();
        let (folder, store) = (world.paths().keys(), world.vault().store().unwrap());
        rv_keys::store::add(&folder, &*store, &key, &Value::new(value.into())).unwrap();
    };
    put("acme_live_wrongwrongwrong1234");
    assert!(call().await.unwrap_err().contains("mcp fix acme"));
    put(KEY);
    assert!(call().await.unwrap().contains("x-api-key"));
    let store = world.vault().store().unwrap();
    rv_keys::store::forget(&world.paths().keys(), &*store, "ACME_KEY").unwrap();
    let shown = call().await.unwrap_err();
    assert!(shown.contains("ACME_KEY") && shown.contains("mcp fix acme"), "{shown}");
    app.close().await;
}

#[test]
fn a_wrong_key_is_named_as_the_reason() {
    let world = World::new();
    let site = Site::open("");
    let server = keyed(&world, &site, "/keyed");
    keep(&world, &server, "acme_live_wrongwrongwrong1234");
    assert_eq!(rv_mcp::look(&server, &world.around()), Err(Trouble::KeyRefused));
}

#[test]
fn a_key_goes_to_nobody_else() {
    let world = World::new();
    let other = Site::open("");
    let site = Site::open(&other.base);
    let moved = keyed(&world, &site, "/moved");
    keep(&world, &moved, KEY);
    assert_eq!(rv_mcp::look(&moved, &world.around()).unwrap().tools.len(), 1);
    let away = keyed(&world, &site, "/away");
    assert!(rv_mcp::look(&away, &world.around()).is_err());
    assert!(other.paths().is_empty(), "{:?}", other.paths());
}

fn signed_in(world: &World, site: &Site) -> Server {
    let mut server = world.address("acme", &format!("{}/mcp", site.base));
    server.signs_in = true;
    let issuer = site.base.replace(':', "%3A").replace('/', "%2F");
    let mut page = None;
    let done =
        rv_mcp::sign_in("acme", &server.how, &world.vault(), LONG, &Stop::default(), |url| {
            page = Some(browser(url, |state| format!("code=the-code&state={state}&iss={issuer}")));
        });
    assert_eq!(done.unwrap(), Ok(()));
    assert!(page.unwrap().join().unwrap().contains("Signed in"));
    server
}

#[test]
fn signing_in_opens_the_server() {
    let world = World::new();
    let site = Site::open("");
    let mut server = world.address("acme", &format!("{}/mcp", site.base));
    assert_eq!(rv_mcp::look(&server, &world.around()), Err(Trouble::SignIn));
    server.signs_in = true;
    assert_eq!(rv_mcp::look(&server, &world.around()), Err(Trouble::SignIn));

    let server = signed_in(&world, &site);
    assert_eq!(rv_mcp::look(&server, &world.around()).unwrap().tools.len(), 1);
    assert!(world.vault().is_signed_in(&server).unwrap());
    // The service hears of the end, and only the one that gave it out.
    let other = Site::open("");
    let moved = Server { how: world.address("acme", &format!("{}/mcp", other.base)).how, ..server };
    assert!(!rv_mcp::sign_out(&moved, &world.vault()) && other.paths().is_empty());
    let server = Server { how: world.address("acme", &format!("{}/mcp", site.base)).how, ..moved };
    assert!(rv_mcp::sign_out(&server, &world.vault()));
    let ended = site.book.lock().unwrap().ended.clone();
    assert!(ended.len() == 2 && ended[0].contains("token=refresh-0-"), "{ended:?}");
    world.vault().forget(&server).unwrap();
    assert!(!rv_mcp::sign_out(&server, &world.vault()));
    assert_eq!(rv_mcp::look(&server, &world.around()), Err(Trouble::SignIn));
}

#[test]
fn a_person_can_stop_waiting() {
    let world = World::new();
    let site = Site::open("");
    let how = world.address("acme", &format!("{}/mcp", site.base)).how;
    let (stop, began) = (Stop::default(), std::time::Instant::now());
    let done = rv_mcp::sign_in("acme", &how, &world.vault(), LONG, &stop, |_| {
        let stop = stop.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            stop.now();
        });
    });
    assert_eq!(done.unwrap(), Err(NoSignIn::Stopped));
    assert!(began.elapsed() < Duration::from_secs(5));
}

/// The site takes each refresh token once, and ends the old sign-in when it
/// gives a new one. Two apps that both handed in the same one would both be
/// signed out, and two that each got one of their own would end each other's.
#[tokio::test(flavor = "multi_thread")]
async fn two_apps_renew_one_sign_in_in_turn() {
    let world = World::new();
    let site = Site::open("");
    site.book.lock().unwrap().lasts = 1;
    let server = tokio::task::block_in_place(|| signed_in(&world, &site));
    world.add(&server);
    // Signing in looks at the server too, and may have had to renew already.
    let before = {
        let mut book = site.book.lock().unwrap();
        book.lasts = 3600;
        book.refreshed
    };
    tokio::time::sleep(Duration::from_millis(1200)).await;
    let (a, b) = (world.open(App::Claude).await, world.open(App::Cursor).await);
    let both_work = async || {
        let (from_a, from_b) =
            tokio::join!(a.call("acme__headers", json!({})), b.call("acme__headers", json!({})));
        assert!(from_a.is_ok() && from_b.is_ok(), "{from_a:?} {from_b:?}");
        let book = site.book.lock().unwrap();
        (book.refreshed - before, book.reused)
    };
    assert_eq!(both_work().await, (1, 0));
    // The service ends it before its time, and both apps are refused.
    site.book.lock().unwrap().access = "ended".into();
    assert_eq!(both_work().await, (2, 0));
    a.close().await;
    b.close().await;
}

#[test]
fn a_closed_page_is_not_a_failure() {
    let world = World::new();
    let site = Site::open("");
    let how = world.address("acme", &format!("{}/mcp", site.base)).how;
    let sign_in = |most: Duration, open: &dyn Fn(&str)| {
        rv_mcp::sign_in("acme", &how, &world.vault(), most, &Stop::default(), open).unwrap()
    };
    let no = |state: &str| format!("error=access_denied&state={state}");
    let closed = sign_in(Duration::from_secs(10), &|url| drop(browser(url, no)));
    assert_eq!(closed, Err(NoSignIn::Closed));
    // An answer to somebody else's question.
    let forged = |_: &str| "code=the-code&state=forged".to_owned();
    let forged = sign_in(Duration::from_secs(10), &|url| drop(browser(url, forged)));
    assert!(matches!(forged, Err(NoSignIn::Other(_))), "{forged:?}");
    assert_eq!(sign_in(Duration::from_millis(100), &|_| ()), Err(NoSignIn::Waited));
    let plain = world.address("acme", &format!("{}/keyed", site.base)).how;
    let none = rv_mcp::sign_in("x", &plain, &world.vault(), LONG, &Stop::default(), |_| ());
    assert!(none.unwrap().is_err());
}
