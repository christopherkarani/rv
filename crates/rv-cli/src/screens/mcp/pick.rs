//! `rv mcp add` alone: what there is to add.

use std::process::ExitCode;

use rv_core::Result;
use rv_mcp::known::{self, Known, Needs};

use super::find::{Found, Meant, given};
use super::own::{self, From, Own};
use super::{Desk, Switches, add, find};
use crate::look::{self, Mark, Row, Tone, grey, pad, paint};

/// How many of those that rv knows get a row of their own.
const SHOWN: usize = 6;
const WIDEST: usize = 20;

enum Choice {
    Own(Box<Own>),
    Known(&'static Known),
    /// One that rv does not know.
    Other,
}

impl Choice {
    fn title(&self) -> String {
        match self {
            Self::Own(own) => own.title(),
            Self::Known(known) => known.title.to_owned(),
            Self::Other => "Another one".to_owned(),
        }
    }

    fn note(&self) -> String {
        match self {
            Self::Own(own) if matches!(own.from, From::Project(_)) => {
                ".mcp.json · came with this project".to_owned()
            }
            Self::Own(own) if own.has_open_key() => {
                format!("{} · its key is in plain text there", own.place())
            }
            Self::Own(own) => own.place(),
            Self::Known(known) => known.does.to_owned(),
            Self::Other => "paste its address or setup".to_owned(),
        }
    }

    fn below(&self, more: &[&str]) -> String {
        let after = |at: &str, words: &str| format!("{at}  {}", grey(&format!("·  {words}")));
        match self {
            Self::Own(own) => {
                let at = find::kind_and_place(&own.draft.how);
                let known = known::same_as(&own.draft.how);
                after(
                    &at,
                    &match &own.from {
                        From::Project(_) => "somebody wrote it down here. Look first".to_owned(),
                        From::Apps(_) if own.has_open_key() => {
                            format!("its key moves out of {}'s file", own.place())
                        }
                        From::Apps(_) if known.is_some_and(|one| one.needs == Needs::SignIn) => {
                            "you sign in once, for every agent".to_owned()
                        }
                        From::Apps(_) => "it moves to rv, for every agent".to_owned(),
                    },
                )
            }
            Self::Known(known) => {
                let at = find::kind_and_place(&known.how());
                let wants = match known.needs {
                    Needs::SignIn => "you sign in",
                    Needs::Key(_) => "wants a key",
                    Needs::Nothing => "no key",
                };
                match known.site() {
                    Some(_) => after(&at, &format!("{}'s own server, {wants}", known.title)),
                    None => after(&at, wants),
                }
            }
            Self::Other if more.is_empty() => grey(&find::for_example()),
            Self::Other => {
                let some: Vec<&str> = more.iter().take(4).copied().collect();
                let others = if more.len() > some.len() { " and others" } else { "" };
                grey(&format!(
                    "Its name is enough for {} more that rv has checked: {}{others}",
                    more.len(),
                    some.join(", ")
                ))
            }
        }
    }
}

pub(super) fn pick(desk: &Desk<'_>) -> Result<ExitCode> {
    let all = desk.servers().all()?;
    let own = own::outside(desk, &all);
    let is_new = |known: &&Known| {
        let is_it = |name: &str| name == known.name;
        !all.iter().any(|server| is_it(&server.name)) && !own.iter().any(|own| is_it(&own.name))
    };
    let known: Vec<&Known> = known::in_order().into_iter().filter(is_new).collect();
    let more: Vec<&str> = known.iter().skip(SHOWN).map(|known| known.title).collect();
    let mut choices: Vec<Choice> = own.into_iter().map(|own| Choice::Own(Box::new(own))).collect();
    choices.extend(known.iter().take(SHOWN).map(|known| Choice::Known(known)));
    choices.push(Choice::Other);

    look::header("mcp add", &desk.place());
    // Those that only the apps have are what a person comes for.
    let start = choices.iter().map(|choice| {
        matches!(choice, Choice::Own(own) if matches!(own.from, From::Apps(_)) && !own.draft.off)
    });
    let switches = Switches {
        rows: &|picked| rows(&choices, picked),
        below: &|at| {
            let below = choices.get(at).map(|choice| format!("  {}", choice.below(&more)));
            below.into_iter().collect()
        },
        foot: "↑↓ move   space pick   ⏎ add them   esc",
        start: start.collect(),
    };
    let Some((picked, at)) = desk.person.switches(&switches) else {
        look::blank();
        look::detail("Nothing was added.");
        return Ok(ExitCode::SUCCESS);
    };
    if matches!(choices.get(at), Some(Choice::Other)) {
        return match given(desk, None)? {
            Some(meant) => add::one(desk, meant),
            None => {
                look::detail("Nothing was added.");
                Ok(ExitCode::SUCCESS)
            }
        };
    }
    let chosen = choices.into_iter().zip(picked).filter(|(_, is_picked)| *is_picked);
    let chosen = chosen.filter_map(|(choice, _)| match choice {
        Choice::Own(own) => Some(Found::own(*own)),
        Choice::Known(known) => Some(Found::known(known)),
        Choice::Other => None,
    });
    let mut chosen: Vec<Meant> = chosen.map(|found| Meant::New(Box::new(found))).collect();
    match chosen.len() {
        0 => {
            look::detail("Nothing picked. Nothing was added.");
            Ok(ExitCode::SUCCESS)
        }
        1 => chosen.pop().map_or(Ok(ExitCode::SUCCESS), |one| add::one(desk, one)),
        _ => add::together(desk, chosen, "rv mcp add"),
    }
}

fn rows(choices: &[Choice], picked: &[bool]) -> Vec<Row> {
    let wide = choices.iter().map(|choice| look::width(&choice.title())).max().unwrap_or(0);
    let wide = wide.min(WIDEST) + 2;
    let mut before = "";
    let rows = choices.iter().enumerate().map(|(at, choice)| {
        let (group, mark) = match choice {
            Choice::Other => ("Checked by rv", grey("+")),
            _ if picked.get(at) == Some(&true) => (choice.group(), Mark::On.to_string()),
            _ => (choice.group(), Mark::Off.to_string()),
        };
        let top = if group == before { String::new() } else { group.to_owned() };
        before = group;
        let note = match choice {
            Choice::Own(own) if own.has_open_key() => paint(Tone::Amber, &choice.note()),
            _ => grey(&choice.note()),
        };
        Row {
            top,
            is_apart: at > 0,
            ..Row::new(format!("  {mark} {}{note}", pad(&choice.title(), wide)))
        }
    });
    rows.collect()
}

impl Choice {
    const fn group(&self) -> &'static str {
        match self {
            Self::Own(_) => "In your apps already",
            Self::Known(_) | Self::Other => "Checked by rv",
        }
    }
}
