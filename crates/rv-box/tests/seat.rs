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
fn every_open_box_of_a_project_has_its_own() {
    let home = tempfile::tempdir().unwrap();
    let paths = Paths::at(home.path().join(".rv"), home.path());
    let take = |home: &str| Seat::take(&paths, Host::Opencode, Path::new(home)).unwrap();
    let shop = take("/homes/opencode/shop-1");
    let again = take("/homes/opencode/shop-1");
    assert_eq!([number(shop.as_ref()), number(again.as_ref())], [1, 2]);
    assert!(shop.as_ref().unwrap().environment().is_empty());
    let said = format!("{:?}", again.as_ref().unwrap().environment());
    assert!(said.contains("opencode-2.db") && said.contains("state/opencode-2"), "{said}");
    // Another project's home has seats of its own.
    assert_eq!(number(take("/homes/opencode/site-2").as_ref()), 1);
    drop(shop);
    assert_eq!(number(take("/homes/opencode/shop-1").as_ref()), 1);
    drop(again);
    assert_eq!(number(take("/homes/opencode/shop-1").as_ref()), 1);
    assert!(Seat::take(&paths, Host::Claude, Path::new("/homes/claude/shop-1")).unwrap().is_none());
}

#[test]
fn codex_and_opencode_have_their_own() {
    let home = tempfile::tempdir().unwrap();
    let paths = Paths::at(home.path().join(".rv"), home.path());
    let take = |host, home: &str| Seat::take(&paths, host, Path::new(home)).unwrap();
    let opencode = take(Host::Opencode, "/h/shop-1");
    let first = take(Host::Codex, "/h/shop-1");
    let second = take(Host::Codex, "/h/shop-1");
    assert_eq!([number(first.as_ref()), number(second.as_ref())], [1, 2]);
    assert!(first.as_ref().unwrap().environment().is_empty());
    let said = second.as_ref().unwrap().environment();
    let folder = OsString::from("/home/rv/.codex/seat-2");
    assert_eq!(said, [("CODEX_SQLITE_HOME".to_owned(), folder)]);
    drop(opencode);
    assert_eq!(number(take(Host::Opencode, "/h/shop-1").as_ref()), 1);
}
