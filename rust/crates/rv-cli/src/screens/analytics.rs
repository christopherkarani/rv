//! `rv analytics`: whether rv sends its anonymous counts, and the switch.

use std::process::ExitCode;

use rv_core::{Analytics, Config, Paths, Result};

use crate::analytics::{self, Off};
use crate::args::Turn;
use crate::look::{self, Header, Mark, Tone};
use crate::person;

/// What is never in them.
const COUNTS: &str = "anonymized counts · never commands, paths or keys";

pub(super) fn show(turn: Option<Turn>, paths: &Paths) -> Result<ExitCode> {
    match turn {
        None => stands(paths),
        Some(Turn::On) => on(paths)?,
        Some(Turn::Off) => off(paths)?,
    }
    Ok(ExitCode::SUCCESS)
}

fn stands(paths: &Paths) {
    let why = analytics::off(paths);
    let (tone, word) = if why.is_none() { (Tone::Green, "on") } else { (Tone::Grey, "off") };
    Header::new("analytics", word).tone(tone).print();
    match why {
        None => {
            look::result(Mark::On, "Analytics are on", COUNTS);
            look::next("Opt out", "rv analytics off");
        }
        Some(Off::Choice) => {
            look::result(Mark::Off, "Analytics are off", "nothing is sent");
            look::next("Back on", "rv analytics on");
        }
        Some(why) => look::result(Mark::Off, "Analytics are off", &because(why)),
    }
}

fn because(why: Off) -> String {
    match why {
        Off::NoKey => "this build sends nothing".to_owned(),
        Off::InABox => "a box sends nothing".to_owned(),
        Off::Environment(name) => format!("{name} is set, so nothing is sent"),
        Off::Choice => "nothing is sent".to_owned(),
    }
}

/// Sends less, so nobody is asked.
fn off(paths: &Paths) -> Result<()> {
    choose(false, paths)?;
    analytics::forget(paths)?;
    look::header("analytics off", "");
    look::success("Analytics are off", "nothing is sent");
    look::next("Back on", "rv analytics on");
    Ok(())
}

fn on(paths: &Paths) -> Result<()> {
    person::check("turn analytics on")?;
    choose(true, paths)?;
    look::header("analytics on", "");
    if let Some(why) = analytics::off(paths) {
        look::result(Mark::Partly, "Analytics stay off", &because(why));
        return Ok(());
    }
    if analytics::is_news(paths) {
        analytics::begin(false, paths)?;
    }
    look::success("Analytics are on", COUNTS);
    look::next("Opt out", "rv analytics off");
    Ok(())
}

fn choose(enabled: bool, paths: &Paths) -> Result<()> {
    let mut config = Config::load_or_last(&paths.config());
    config.analytics = Some(Analytics { enabled });
    config.save(&paths.config())
}
