//! `rv keys swap`: a new value in the place of a key.

use rv_core::Result;
use rv_keys::index::{Kept, Looks};
use rv_keys::{KeyKind, Value, known, store};

use super::add::{Instead, elsewhere, is_value, not_that_one};
use super::paste::{self, notes};
use super::{Called, Desk, ends, folders, in_store, sort, while_it};
use crate::look::{self, Mark, grey};

pub(super) fn swap(desk: &Desk<'_>, kept: &Kept) -> Result<()> {
    let called = Called::of(&kept.key);
    look::header("keys swap", &folders(kept, desk.paths));
    let now = ends(&kept.looks);
    let now = if now.is_empty() { called.variable.clone() } else { format!("now {now}") };
    look::say(&called.with(&now));
    look::blank();
    let is_dead = desk.is_turned_away(kept);
    let store = desk.store()?;
    let value = loop {
        if kept.key.kind == KeyKind::AwsSigning {
            let id = desk.person.types("Paste the new access key id (AKIA…)")?;
            let Some(id) = id else { return desk.unchanged() };
            let secret = desk.person.types("Paste the new secret access key")?;
            let Some(secret) = secret else { return desk.unchanged() };
            break Value::new(format!("{}:{}", id.expose(), secret.expose()));
        }
        let paste = paste::ask(desk, "Paste the new key")?;
        let Some(paste) = paste else { return desk.unchanged() };
        if is_value(&*store, kept, &paste.value) {
            look::point(&format!("{} That is the key rv has already.", Mark::Partly));
            continue;
        }
        let wanted = known::of(&kept.key);
        let Some(service) = elsewhere(&paste, wanted, wanted.is_some()) else {
            break paste.value;
        };
        match not_that_one(desk, service, &called.name, true) {
            Instead::Again => {}
            Instead::KeepIt => {
                look::blank();
                return super::add::keep_instead(desk, paste);
            }
            Instead::No => return desk.unchanged(),
        }
    };
    look::blank();
    let there = in_store(&*store);
    while_it(&format!("Swapping it {there}"), || {
        store::add(&desk.paths.keys(), &*store, &kept.key, &value)
    })?;
    let wiped = if desk.person.wipes(value.expose()) { "clipboard emptied" } else { "" };
    let looks = Looks::of(&value);
    look::success(&format!("{} is swapped", called.name), &notes(&[sort(&looks), &there, wiped]));
    for one in desk.boxes(kept) {
        let place = look::place(&one.copy.project, desk.paths.home());
        look::detail(&format!(
            "{} in {place} uses the new one from its next call.",
            one.host.word()
        ));
    }
    if let Some(servers) = desk.servers(kept) {
        let text = format!("{} from the next start on.", look::sentence(&servers));
        look::say(&format!("  {}", grey(&text)));
    }
    if let Some(servers) = desk.copies(kept) {
        let (sort, name) = (look::sentence(&servers), &kept.key.name);
        look::point(&format!("{} {sort} got a copy of {name}. It did not change.", Mark::Partly));
    }
    if !is_dead {
        desk.still_works(&kept.key, "The old key");
    }
    desk.next("Your keys", "rv keys");
    Ok(())
}
