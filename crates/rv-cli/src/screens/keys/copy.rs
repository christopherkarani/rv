//! `rv keys copy`: a key on the clipboard, for a minute.

use rv_core::{Error, Result};
use rv_keys::index::Kept;
use rv_keys::{KeyKind, store};

use super::{Called, Desk, ends, while_it};
use crate::look;
use crate::screens::clipboard;

/// Long enough to find the place where it goes.
const SECONDS: u64 = 60;

pub(super) fn copy(desk: &Desk<'_>, kept: &Kept) -> Result<()> {
    look::header("keys copy", "");
    let store = desk.store()?;
    let called = store.called();
    let reads = format!("Reading {}", called.strip_prefix("The ").unwrap_or(called));
    let loan = while_it(&reads, || store::lend(&*store, &kept.key))?;
    let whole = loan.value.expose();
    // Of an AWS key the first half is no secret, and pages ask for one half.
    let value = match loan.key.kind {
        KeyKind::Sent => whole,
        KeyKind::AwsSigning => whole.split_once(':').map_or(whole, |(_, secret)| secret),
    };
    if !clipboard::put(value) {
        return Err(Error::NotHere("rv found no clipboard here that it can use.".to_owned()));
    }
    let _empties = Empties(value);
    look::success(
        &format!("{} is on your clipboard", Called::of(&kept.key).name),
        &ends(&kept.looks),
    );
    look::count_down(
        SECONDS,
        |left| format!("Emptied in {left} s · esc empties it now"),
        || {
            if desk.person.wipes(value) {
                "Your clipboard is empty again.".to_owned()
            } else {
                "You copied something else since. rv left that there.".to_owned()
            }
        },
    );
    Ok(())
}

/// The key does not stay there, however this ends.
struct Empties<'a>(&'a str);

impl Drop for Empties<'_> {
    fn drop(&mut self) {
        let _ = clipboard::wipe_if(self.0);
    }
}
