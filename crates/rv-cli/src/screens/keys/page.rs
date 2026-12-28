//! `rv keys stripe`: everything about one key.

use jiff::Timestamp;
use rv_core::Host;
use rv_keys::index::Kept;

use super::uses::Used;
use super::{Called, Desk, ends, folders, goes_to, held_in, notes, since, sort};
use crate::look::{self, Key as Press, Tone, ago, grey, paint, view};

/// Shows it in the place of the window until one of its keys is pressed.
pub(super) fn open(desk: &Desk<'_>, kept: &Kept, used: &Used) -> Press {
    let keys = ['s', 'c', 'x'].map(Press::Letter);
    view(|| print(desk, kept, used, true), "s swap   c copy   x remove   esc back", &keys)
}

/// `is_theirs` is whether the person looks who the key belongs to: only they
/// see how it ends.
pub(super) fn print(desk: &Desk<'_>, kept: &Kept, used: &Used, is_theirs: bool) {
    let tone = if used.is_turned_away() { Tone::Amber } else { Tone::Green };
    look::Header::new("keys", &format!("{}{}", held_in(desk.paths), since(kept)))
        .tone(tone)
        .print();
    let called = Called::of(&kept.key);
    let end = if is_theirs { ends(&kept.looks) } else { String::new() };
    let sort = if is_theirs { sort(&kept.looks) } else { "" };
    look::say(&called.with(&notes(&[&called.variable, sort, &end])));
    look::blank();
    look::fact("Goes to", &goes_to(&kept.key.sites));
    look::fact("Works in", &folders(kept, desk.paths));
    look::fact("Last", &last(used));
    if let Some(week) = week(used) {
        look::fact("Week", &week);
    }
    if let Some(servers) = desk.servers(kept) {
        look::fact("Needs it", &servers);
    }
    look::fact("Agents", "see a stand-in, never the key");
}

/// `it worked  claude · 2m ago`
fn last(used: &Used) -> String {
    let Some((host, at)) = used.last else { return "not used yet".to_owned() };
    let what = match used.status {
        _ if used.is_turned_away() => paint(Tone::Amber, "turned away: too old, or deleted"),
        Some(_) => "it worked".to_owned(),
        None => "no answer about this one yet".to_owned(),
    };
    format!("{what}  {}", grey(&who_and_when(host, at)))
}

/// `claude · 2m ago`. No name for a program that is no agent.
pub(super) fn who_and_when(host: Option<Host>, at: Timestamp) -> String {
    let ago = ago(at, Timestamp::now());
    host.map_or_else(|| ago.clone(), |host| format!("{} · {ago}", host.word()))
}

/// `38 calls  claude 31 · codex 7`
fn week(used: &Used) -> Option<String> {
    let calls = usize::try_from(used.calls()).ok().filter(|calls| *calls > 0)?;
    let by = |(host, calls): &(Option<Host>, u32)| {
        format!("{} {calls}", host.map_or("rv run", Host::word))
    };
    let who: Vec<String> = used.week.iter().map(by).collect();
    Some(format!("{}  {}", look::count(calls, "call", "calls"), grey(&who.join(" · "))))
}
