//! `rv` alone.

use std::path::Path;
use std::process::ExitCode;

use jiff::Timestamp;
use rv_box::run::Run;
use rv_core::{Error, Host, Paths, Result};
use rv_hooks::wiring::{self, Wired};
use rv_log::{Entry, Event};

use super::log::{self, Today};
use super::off::{self, Off};
use super::{boxed, doctor, keys};
use crate::look::{self, Header, Tone, agent, ago, blue, bold, grey, red};
use crate::{person, release};

/// Who is guarded, what happened today, the last stop in full, and the one
/// next step.
pub(super) fn show(paths: &Paths) -> Result<ExitCode> {
    let now = Timestamp::now();
    let today = Today::read(paths, now)?;
    let here = keys::here().ok();
    let guard = Guard::read(paths, here.as_deref());

    let place = here.as_deref().map(|here| look::place(here, paths.home())).unwrap_or_default();
    Header::new("", &place).tone(guard.tone()).print();
    for line in boxed::while_away(paths) {
        look::say(&line);
    }
    guard.show();
    look::fact("Today", &counts(&today));
    boxes(paths, now);
    if let Some(here) = &here {
        keys_here(paths, here);
    }
    if person::is_here()
        && let Some(version) = release::newer(paths)
    {
        let command = blue(&look::typed("rv upgrade"));
        look::fact("New", &format!("rv {version} is out {} {command}", grey("·")));
    }

    // What is broken comes before what was stopped.
    let (say, command) = if let Some((name, why)) = guard.broken.first() {
        look::blank();
        look::bar(Tone::Red, &format!("{name} is not guarded"), "", &look::sentence(why));
        ("Repair it", "rv doctor")
    } else if guard.skills {
        look::blank();
        let what = format!("{} is guarded, but not inside skills", agent(Host::Claude));
        look::bar(Tone::Amber, &what, "", doctor::SKILLS);
        if let Some(last) = &today.last_stop {
            look::blank();
            last_stop(last, now, paths);
        }
        ("Guard them too", "rv setup")
    } else if guard.guarded.is_empty() && guard.waiting.is_empty() && !guard.has_here {
        ("Set rv up for your agents", "rv setup")
    } else if let Some((name, why)) = guard.waiting.first() {
        look::blank();
        let why = format!("{}.", look::sentence(why));
        look::bar(Tone::Amber, &format!("{name} waits for your yes"), "", &why);
        // That can take days, and what was stopped is news now.
        if let Some(last) = &today.last_stop {
            look::blank();
            last_stop(last, now, paths);
        }
        ("Check it", "rv doctor")
    } else if let Some(last) = &today.last_stop {
        look::blank();
        last_stop(last, now, paths);
        ("See why", "rv why")
    } else if today.back > 0 {
        ("Put something back", "rv undo")
    } else {
        ("See what agents did", "rv log")
    };
    look::next(say, command);
    Ok(ExitCode::SUCCESS)
}

fn last_stop(last: &Entry, now: Timestamp, paths: &Paths) {
    let right = format!("{} · {}", log::who(last), ago(last.at, now));
    let why = match &last.event {
        Event::Judged { stop: Some(stop), .. } => log::reason(stop),
        _ => String::new(),
    };
    look::bar(Tone::Red, &log::says(&last.event, paths.home()), &right, &why);
}

/// `214 commands ran · 3 stopped · 5 can come back`
fn counts(today: &Today) -> String {
    if today.ran + today.stopped + today.back == 0 {
        return grey("nothing yet");
    }
    let what = if today.ran == 1 { "command ran" } else { "commands ran" };
    let mut parts = Vec::new();
    if today.ran > 0 {
        parts.push(format!("{} {what}", bold(&look::count(today.ran, "", ""))));
    }
    if today.stopped > 0 {
        parts.push(red(&format!("{} stopped", look::count(today.stopped, "", ""))));
    }
    if today.back > 0 {
        parts.push(blue(&format!("{} can come back", look::count(today.back, "", ""))));
    }
    parts.join(&grey(" · "))
}

/// `Box       Claude is working in ~/shop · 18 min`
fn boxes(paths: &Paths, now: Timestamp) {
    // Only a row: when it can't be told, `rv claude` says why.
    let Ok(others) = Run::others(paths) else { return };
    let mut all: Vec<_> = others.at_work.iter().map(|one| &one.record).collect();
    all.sort_by_key(|one| one.started_at);
    for (at, one) in all.into_iter().enumerate() {
        let took = now.duration_since(one.started_at).unsigned_abs();
        let place = look::place(&one.copy.project, paths.home());
        let text = format!("{} is working in {place} {}", agent(one.host), {
            grey(&format!("· {}", look::long(took)))
        });
        look::fact(if at == 0 { "Box" } else { "" }, &text);
    }
    if others.at_work.len() > 1 {
        let all = blue(&look::typed(super::boxes::COMMAND));
        look::fact("", &format!("{} {all}", grey("See them all, or close them:")));
    }
}

fn keys_here(paths: &Paths, here: &Path) {
    let Ok(all) = rv_keys::index::load(&paths.keys()) else { return };
    let work = all.iter().filter(|kept| kept.works_in(here)).count();
    if work > 0 {
        look::fact("Keys", &format!("{work} work{} here", if work == 1 { "s" } else { "" }));
    }
}

/// Which agents call rv.
#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Guard {
    guarded: Vec<String>,
    open: Vec<String>,
    /// The agent and why.
    pub(super) broken: Vec<(String, String)>,
    pub(super) waiting: Vec<(String, String)>,
    /// Not guarded in this folder, by the project's own settings.
    off: Vec<String>,
    /// Claude calls rv from the settings of this project, and only there.
    has_here: bool,
    /// Claude asks rv about everything but the commands inside its skills.
    skills: bool,
}

impl Guard {
    /// As it is now, and in this folder.
    pub(super) fn read(paths: &Paths, here: Option<&Path>) -> Self {
        let mut guard = Self::of(|host| wiring::check(host, paths));
        if wiring::misses_only_skills(paths).unwrap_or(false) {
            guard.not_in_skills();
        }
        guard.elsewhere(off::elsewhere(paths));
        if let Some(here) = here {
            guard.only_here(wiring::check_project(here, paths));
            guard.off_here(&off::here(here, paths));
        }
        guard
    }

    fn of(check: impl Fn(Host) -> Result<Wired>) -> Self {
        let mut guard = Self::default();
        for host in Host::ALL {
            let name = agent(host).to_owned();
            match check(host) {
                Ok(Wired::Yes) => guard.guarded.push(name),
                Ok(Wired::Waiting(why)) => {
                    guard.waiting.push((name, doctor::waits(host, &why)));
                }
                Ok(Wired::No) => guard.open.push(name),
                Ok(Wired::NoAgent) => {}
                Ok(Wired::Broken(why)) => guard.broken.push((name, format!("{why}."))),
                Err(Error::File { path, source, .. }) => {
                    let why = format!(
                        "{} can't be read: {}.",
                        path.display(),
                        rv_core::error::said(&source)
                    );
                    guard.broken.push((name, why));
                }
                Err(e) => guard.broken.push((name, e.to_string())),
            }
        }
        guard
    }

    /// Claude is guarded after all: only a part that it learned later misses.
    fn not_in_skills(&mut self) {
        let claude = agent(Host::Claude);
        let broken = self.broken.len();
        self.broken.retain(|(name, _)| name != claude);
        if self.broken.len() < broken {
            self.guarded.insert(0, claude.to_owned());
            self.skills = true;
        }
    }

    /// Adds what this project's own settings say about Claude.
    fn only_here(&mut self, found: Result<Wired>) {
        let claude = agent(Host::Claude);
        if !self.open.iter().any(|name| name == claude) {
            return;
        }
        match found {
            Ok(Wired::Yes) => self.has_here = true,
            Ok(Wired::Broken(why)) => self.broken.push((claude.to_owned(), format!("{why}."))),
            Err(why) => self.broken.push((claude.to_owned(), why.to_string())),
            Ok(_) => return,
        }
        self.open.retain(|name| name != claude);
    }

    /// What a project's own settings switch off is not guarded there.
    fn off_here(&mut self, all: &[Off]) {
        for off in all.iter().rev() {
            let name = agent(off.host);
            let is_claude = off.host == Host::Claude;
            let is_here = is_claude && std::mem::take(&mut self.has_here);
            if !is_here && !self.guarded.iter().any(|guarded| guarded == name) {
                continue;
            }
            self.guarded.retain(|guarded| guarded != name);
            self.off.insert(0, name.to_owned());
            let why = format!("This project switches rv off for it. {}.", off.then);
            self.broken.insert(0, (format!("In this folder {name}"), why));
        }
    }

    /// An agent that reads other settings than the ones rv wrote to.
    fn elsewhere(&mut self, all: Vec<(Host, String)>) {
        for (host, why) in all {
            let name = agent(host);
            if self.guarded.iter().any(|guarded| guarded == name) {
                self.guarded.retain(|guarded| guarded != name);
                self.broken.push((name.to_owned(), format!("{why}.")));
            }
        }
    }

    const fn tone(&self) -> Tone {
        if !self.broken.is_empty() {
            Tone::Red
        } else if self.skills
            || !self.waiting.is_empty()
            || (self.guarded.is_empty() && !self.has_here)
        {
            Tone::Amber
        } else {
            Tone::Green
        }
    }

    fn show(&self) {
        let mut who = self.guarded.clone();
        if self.has_here {
            who.push(format!("{} in this folder only", agent(Host::Claude)));
        }
        let who =
            if who.is_empty() { "no agent yet".to_owned() } else { look::agents_apart(&who, 12) };
        let mut not = Vec::new();
        if !self.open.is_empty() {
            not.push(format!("not {}", look::and(&self.open)));
        }
        if !self.off.is_empty() {
            not.push(format!("not {} in this folder", look::and(&self.off)));
        }
        let not = not.join(" · ");
        if not.is_empty() {
            look::fact("Guarding", &who);
        } else if look::wrapped(&format!("{who}  {not}"), 12).len() > 1 {
            look::fact("Guarding", &who);
            for part in look::wrapped(&not, 12) {
                look::fact("", &grey(&part));
            }
        } else {
            look::fact("Guarding", &format!("{who}  {}", grey(&not)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn guard(wired: &[(Host, Wired)]) -> Guard {
        Guard::of(|host| {
            let found = wired.iter().find(|(h, _)| *h == host).map(|(_, w)| w.clone());
            Ok(found.unwrap_or(Wired::NoAgent))
        })
    }

    #[test]
    fn each_agent_is_told_by_what_its_hook_does() {
        let broken = Wired::Broken("its settings name an rv that is gone".to_owned());
        let found =
            guard(&[(Host::Pi, Wired::Yes), (Host::Codex, broken), (Host::Grok, Wired::No)]);
        assert_eq!((&*found.guarded, &*found.open), (&["Pi".into()][..], &["Grok".into()][..]));
        assert_eq!(found.broken[0].0, "Codex");
        assert_eq!(found.tone(), Tone::Red);
    }

    #[test]
    fn an_agent_that_waits_for_a_yes_is_not_guarded() {
        let found = guard(&[(Host::Codex, Wired::Waiting("say yes to rv in /hooks".to_owned()))]);
        assert!(found.guarded.is_empty() && found.waiting.len() == 1);
        assert_eq!(found.tone(), Tone::Amber);
        assert_eq!(guard(&[]).tone(), Tone::Amber);
        assert_eq!(guard(&[(Host::Claude, Wired::Yes)]).tone(), Tone::Green);
    }

    #[test]
    fn a_claude_that_misses_only_the_skills_is_guarded() {
        let missing = Wired::Broken("a part of rv's hook is missing".to_owned());
        let mut found = guard(&[(Host::Claude, missing.clone()), (Host::Pi, Wired::Yes)]);
        found.not_in_skills();
        assert_eq!(
            (&*found.guarded, found.tone()),
            (&["Claude".into(), "Pi".into()][..], Tone::Amber)
        );
        assert!(found.broken.is_empty() && found.skills);
        // What a project switches off is said all the same.
        found.off_here(&[Off { host: Host::Claude, then: String::new() }]);
        assert_eq!(found.tone(), Tone::Red);
    }

    #[test]
    fn a_project_can_guard_claude_alone() {
        let mut found = guard(&[(Host::Claude, Wired::No), (Host::Pi, Wired::No)]);
        found.only_here(Ok(Wired::NoAgent));
        assert_eq!((found.has_here, found.open.len(), found.tone()), (false, 2, Tone::Amber));
        found.only_here(Ok(Wired::Yes));
        assert_eq!((found.has_here, &*found.open), (true, &["Pi".to_owned()][..]));
        assert_eq!(found.tone(), Tone::Green);

        let mut found = guard(&[(Host::Claude, Wired::No)]);
        found.only_here(Ok(Wired::Broken("odd".to_owned())));
        assert_eq!((found.broken.len(), found.tone()), (1, Tone::Red));
        // Guarded everywhere says more.
        let mut found = guard(&[(Host::Claude, Wired::Yes)]);
        found.only_here(Ok(Wired::Yes));
        assert!(!found.has_here);
    }

    #[test]
    fn a_project_can_turn_the_guard_off() {
        let off = |host| Off { host, then: "Take x out of ~/app/y".to_owned() };
        let all = [(Host::Claude, Wired::Yes), (Host::Codex, Wired::Yes), (Host::Pi, Wired::Yes)];
        let mut found = guard(&all);
        found.off_here(&[]);
        assert_eq!(found.guarded.len(), 3);
        found.off_here(&[off(Host::Claude), off(Host::Codex)]);
        assert_eq!(found.guarded, ["Pi"]);
        assert_eq!(found.off, ["Claude", "Codex"]);
        assert_eq!(found.broken.len(), 2);
        assert!(found.broken[0].0.contains("Claude") && found.broken[0].1.contains("~/app/y"));
        // Nobody asks rv there anyway.
        let mut found = guard(&[(Host::Claude, Wired::No), (Host::Pi, Wired::Yes)]);
        found.off_here(&[off(Host::Claude)]);
        assert!(found.broken.is_empty());
    }

    #[test]
    fn a_fault_in_one_agents_settings_is_said() {
        let guard = Guard::of(|host| match host {
            Host::Claude => Err(Error::NotHere("odd".to_owned())),
            _ => Ok(Wired::NoAgent),
        });
        assert_eq!(guard.broken, [("Claude".to_owned(), "odd".to_owned())]);
    }
}
