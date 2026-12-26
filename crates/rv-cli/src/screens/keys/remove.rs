//! `rv keys remove`: from this project, or from everywhere.

use rv_core::Result;
use rv_keys::index::{self, Kept};
use rv_keys::store;

use super::{Called, Desk, ends, folders, in_store, notes, while_it, word_for};
use crate::look::{self, Mark, Question};

pub(super) fn remove(desk: &Desk<'_>, kept: &Kept) -> Result<()> {
    let called = Called::of(&kept.key);
    look::header("keys remove", "");
    look::say(&called.with(&notes(&[&called.variable, &ends(&kept.looks)])));
    look::blank();
    let is_dead = desk.is_turned_away(kept);
    let boxes = desk.boxes(kept);
    let servers = desk.servers(kept);
    for one in &boxes {
        let place = look::place(&one.copy.project, desk.paths.home());
        look::point(&format!("{} {} is using it now, in {place}", Mark::Partly, one.host.word()));
    }
    if let Some(servers) = &servers {
        let need = if servers.ends_with('s') { "need" } else { "needs" };
        look::point(&format!("{} {servers} {need} it", Mark::Partly));
    }
    if !boxes.is_empty() || servers.is_some() {
        look::blank();
    }

    let here = desk.place();
    // Taking it from this project alone is an answer only when others keep it
    // and this one then has it no more.
    let is_own = kept.folders.contains(&desk.project);
    let rest: Vec<_> = kept.folders.iter().filter(|one| **one != desk.project).cloned().collect();
    let still = rest.iter().any(|folder| desk.project.starts_with(folder));
    let answer = if is_own && !rest.is_empty() && !still {
        desk.person.answers(&Question {
            ask: "Take it away from?",
            answers: &[&here, "everywhere", "keep it"],
            usual: 0,
            note: "",
        })
    } else {
        let is_here = is_own && rest.is_empty();
        let from =
            if is_here { String::new() } else { format!(" from {}", folders(kept, desk.paths)) };
        let ask = format!("Remove {}{from}?", called.name);
        desk.person.answers(&Question::yes(&ask)) + 1
    };
    let lose = |project: &std::path::Path| {
        boxes.iter().filter(|one| one.copy.project.starts_with(project)).for_each(|one| {
            look::detail(&format!("{} loses it at its next call.", one.host.word()));
        });
    };
    let keys = desk.keys()?;
    let word = word_for(&kept.key, &keys.iter().map(|kept| &kept.key).collect::<Vec<_>>());
    let again = format!("rv keys add {word}");
    match answer {
        0 => {
            while_it("Taking it away", || {
                index::disallow(&desk.paths.keys(), &kept.key.filed(), &desk.project)
            })?;
            let left = folders(&Kept { folders: rest.clone(), ..kept.clone() }, desk.paths);
            let keep = if rest.len() == 1 { "keeps" } else { "keep" };
            let note = format!("{left} {keep} it");
            look::success(&format!("{here} no longer has {}", called.name), &note);
            lose(&desk.project);
            desk.next("Give it back", &again);
        }
        1 => {
            let store = desk.store()?;
            let place = in_store(&*store);
            while_it(&format!("Taking it out of {}", place.trim_start_matches("in ")), || {
                store::forget(&desk.paths.keys(), &*store, &kept.key.filed())
            })?;
            let this = if cfg!(target_os = "macos") { "this Mac" } else { "this computer" };
            let has_more =
                keys.iter().any(|one| one.key.name == kept.key.name && one.key != kept.key);
            let gone = if has_more {
                format!("This {} key is gone", called.name)
            } else {
                format!("{} is gone", called.name)
            };
            look::success(&format!("{gone} from {this}"), "");
            lose(std::path::Path::new("/"));
            if let Some(servers) = servers {
                let then = if has_more { "will get your other one" } else { "will ask for a key" };
                look::detail(&format!("{} {then}.", look::sentence(&servers)));
            }
            if let Some(servers) = desk.copies(kept) {
                let (servers, name) = (look::sentence(&servers), &kept.key.name);
                let left = format!("{servers} got a copy of {name}, and can still use it.");
                look::point(&format!("{} {left}", Mark::Partly));
            }
            if !is_dead {
                desk.still_works(&kept.key, "The key");
            }
            desk.next("Put one back", &again);
        }
        _ => return desk.unchanged(),
    }
    Ok(())
}
