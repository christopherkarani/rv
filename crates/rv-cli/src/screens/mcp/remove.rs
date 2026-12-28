//! `rv mcp remove`.

use std::process::ExitCode;

use rv_core::{App, Result};
use rv_mcp::Server;

use super::who::Who;
use super::{Desk, change, during, find, names, place, title};
use crate::look::{self, Mark, Question, bold, grey};
use crate::screens::keys::in_store;

pub(super) fn remove(desk: &Desk<'_>, name: Option<&str>) -> Result<ExitCode> {
    desk.person.is_here()?;
    look::header("mcp remove", "");
    let picked;
    let name = if let Some(name) = name {
        name
    } else {
        let all = desk.servers().all()?;
        if all.is_empty() {
            look::result(Mark::Off, "There are no servers", "");
            return Ok(ExitCode::SUCCESS);
        }
        look::point("Which one?");
        look::blank();
        let titles: Vec<String> = all.iter().map(title).collect();
        let Some(at) = desk.person.picks(&titles) else { return Ok(change::unchanged()) };
        picked = all.get(at).map(|server| server.name.clone()).unwrap_or_default();
        &picked
    };
    let Some(server) = find(desk, name)? else { return Ok(change::unchanged()) };
    let title = title(&server);
    look::say(&format!("  {}  {}", bold(&title), grey(&place(&server.how))));
    look::blank();
    let who = Who::has(desk, &[&server]);
    says_what_it_means(&server, &who);
    let answers: &[&str] =
        if server.on { &["Yes", "just turn it off", "no"] } else { &["Yes", "no"] };
    let ask = format!("Remove {title}?");
    let answer = desk.person.answers(&Question { ask: &ask, answers, usual: 0, note: "" });
    if answer + 1 == answers.len() {
        return Ok(change::unchanged());
    }
    if answer > 0 {
        change::off(desk, &server)?;
        return Ok(ExitCode::SUCCESS);
    }
    let is_told = server.signs_in
        && during(&format!("Signing out at {title}"), || rv_mcp::sign_out(&server, &desk.vault()));
    let gone = during("Taking it from your agents", || {
        let all = desk.servers();
        all.remember(&server)?;
        all.remove(&server.name)?;
        Ok::<_, rv_core::Error>(desk.vault().forget(&server))
    })?;
    if server.signs_in && gone.is_ok() {
        let there = in_store(&*desk.vault().store()?);
        if is_told {
            look::result(Mark::Done, "Signed out", &format!("at {title} and {there}"));
        } else {
            look::result(Mark::Done, "Its sign-in is deleted", &there);
        }
    }
    look::success(&format!("{title} is gone from every agent"), "");
    if !who.now.is_empty() {
        let whose = if who.now.len() == 1 { "loses it before its" } else { "lose it before their" };
        look::detail(&format!("{} {whose} next call. No restart.", look::and(&who.now)));
    }
    if let Err(why) = gone {
        look::result(Mark::Partly, "rv could not delete its key or sign-in", "");
        look::detail(&why.to_string());
        return Ok(ExitCode::FAILURE);
    }
    if server.signs_in && !is_told {
        let still = format!("{title} may go on listing rv as signed in, until you end it there.");
        look::detail(&still);
    }
    desk.next("Bring it back", &format!("rv mcp add {}", server.name));
    if let Some(key) = server.keys.first().filter(|_| !desk.stays) {
        let line = look::way("If nothing else needs the key", &format!("rv keys remove {key}"));
        look::say(&line);
    }
    Ok(ExitCode::SUCCESS)
}

/// Who uses it, and what does not come back.
fn says_what_it_means(server: &Server, who: &Who) {
    let line = |text: &str| look::point(&format!("{} {text}", Mark::Partly));
    let mut is_empty = true;
    if server.on && !who.now.is_empty() {
        let has = if who.now.len() == 1 { "has" } else { "have" };
        line(&format!("{} {has} it now", look::and(&who.now)));
        is_empty = false;
    }
    let mut before: Vec<App> = server.before.iter().map(|before| before.app).collect();
    before.dedup();
    if !before.is_empty() {
        let loses = if before.len() == 1 { "It loses" } else { "They lose" };
        line(&format!("{} had it before rv. {loses} that one too", names(&before)));
        is_empty = false;
    }
    if !server.own.is_empty() {
        line(&format!("rv deletes the {} it was given", look::and(&server.own)));
        is_empty = false;
    }
    if !server.keys.is_empty() {
        look::point(&format!("{} stays in rv keys", look::and(&server.keys)));
        is_empty = false;
    }
    if !is_empty {
        look::blank();
    }
}
