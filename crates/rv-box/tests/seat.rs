//! Which open box has which seat.
//!
//! These tests stand alone because they let go of a seat and take it again. A
//! program that another test starts at that moment holds it a little longer.

#![allow(missing_docs, clippy::unwrap_used)]

use std::ffi::OsString;
use std::path::Path;

use rv_box::seat::Seat;
use rv_core::{Host, Paths};

fn number(seat: Option<&Seat>) -> u32 {
    seat.unwrap().number
}

#[test]
fn every_open_box_has_its_own_and_a_project_comes_back_to_it() {
    let home = tempfile::tempdir().unwrap();
    let paths = Paths::at(home.path().join(".rv"), home.path());
    let take = |project: &str| Seat::take(&paths, Host::Opencode, Path::new(project)).unwrap();
    let shop = take("/shop");
    let site = take("/site");
    assert_eq!([number(shop.as_ref()), number(site.as_ref())], [1, 2]);
    assert_eq!(number(take("/shop").as_ref()), 3);
    assert!(shop.unwrap().environment().is_empty());
    let said = format!("{:?}", site.as_ref().unwrap().environment());
    assert!(said.contains("opencode-2.db") && said.contains("state/opencode-2"), "{said}");
    drop(site);
    // The chats of a project are where they were, with others free too.
    assert_eq!(number(take("/site").as_ref()), 2);
    assert_eq!(number(take("/shop").as_ref()), 1);
    assert_eq!(number(take("/new").as_ref()), 1);
    assert!(Seat::take(&paths, Host::Claude, Path::new("/shop")).unwrap().is_none());
}

#[test]
fn codex_and_opencode_have_their_own() {
    let home = tempfile::tempdir().unwrap();
    let paths = Paths::at(home.path().join(".rv"), home.path());
    let take = |host, project: &str| Seat::take(&paths, host, Path::new(project)).unwrap();
    let opencode = take(Host::Opencode, "/shop");
    let first = take(Host::Codex, "/site");
    let second = take(Host::Codex, "/shop");
    assert_eq!([number(first.as_ref()), number(second.as_ref())], [1, 2]);
    assert!(first.as_ref().unwrap().environment().is_empty());
    let said = second.as_ref().unwrap().environment();
    let folder = OsString::from("/home/rv/.codex/seat-2");
    assert_eq!(said, [("CODEX_SQLITE_HOME".to_owned(), folder)]);
    drop((first, second));
    assert_eq!(number(take(Host::Codex, "/shop").as_ref()), 2);
    // The same project has another number with the other agent.
    assert_eq!(number(take(Host::Opencode, "/shop").as_ref()), 2);
    drop(opencode);
    assert_eq!(number(take(Host::Opencode, "/shop").as_ref()), 1);
}
