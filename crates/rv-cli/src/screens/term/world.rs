//! What rv term knows: the agents, each with its steps in order. Every
//! screen reads it from here, and so does every number, so that no two of
//! them can disagree.

use std::collections::HashMap;
use std::path::PathBuf;

use jiff::Timestamp;
use rv_core::Host;

use crate::look::{self, clock, day};

#[derive(Debug, Clone)]
pub(super) struct World {
    pub(super) now: Timestamp,
    /// The one that began first comes first.
    pub(super) runs: Vec<Run>,
    pub(super) needs: Option<Needs>,
    /// For a copy: which of its files somebody changed since.
    pub(super) since: HashMap<String, Since>,
}

/// An agent that the person has to do something for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Needs {
    pub(super) who: String,
    /// What to do.
    pub(super) todo: String,
    /// The part of it that is typed.
    pub(super) types: String,
    /// What is missing until then.
    pub(super) until: String,
}

/// `src/api.ts was changed after` and `Claude's command`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Since {
    pub(super) says: String,
    pub(super) what: String,
}

/// One agent at work: a box, or a session right on this computer.
#[derive(Debug, Clone)]
pub(super) struct Run {
    pub(super) key: String,
    pub(super) host: Option<Host>,
    pub(super) who: String,
    /// `~/shop`
    pub(super) place: String,
    pub(super) project: Option<PathBuf>,
    pub(super) in_box: bool,
    pub(super) began: Timestamp,
    /// `None` while it works.
    pub(super) ended: Option<Timestamp>,
    /// The oldest first.
    pub(super) steps: Vec<Step>,
    /// What it changed, as far as rv can tell.
    pub(super) files: Vec<Changed>,
    /// The keys it was lent.
    pub(super) keys: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Changed {
    pub(super) path: String,
    pub(super) added: usize,
    pub(super) removed: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(super) enum Did {
    Ran,
    Read,
    Wrote,
    Removed,
    /// A tool of a server.
    Called,
    /// A key of the person's went out.
    Used,
    /// The box ended, and this came home.
    Home,
}

#[derive(Debug, Clone)]
pub(super) struct Step {
    pub(super) id: String,
    pub(super) at: Timestamp,
    pub(super) did: Did,
    pub(super) what: String,
    pub(super) stop: Option<Stopped>,
    pub(super) back: Option<Back>,
    /// Why there is no copy of what it took away.
    pub(super) no_copy: Option<&'static str>,
}

/// Why rv stopped it. Everything is empty when only the box knows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Stopped {
    pub(super) harm: String,
    pub(super) safer: String,
    pub(super) note: String,
    pub(super) rule: String,
    pub(super) micros: u64,
}

/// A copy that rv kept.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Back {
    /// What `rv undo` puts back now: the copy, or the undo of it.
    pub(super) copy: String,
    /// `14 files`
    pub(super) much: String,
    /// `14 files come back to dist/old`
    pub(super) will: String,
    /// `Takes away dist/old again`
    pub(super) again: String,
    /// It was put back, and that can be undone.
    pub(super) undone: bool,
    /// What is not in the copy.
    pub(super) missing: String,
}

impl Did {
    pub(super) const fn verb(self) -> &'static str {
        match self {
            Self::Ran => "ran",
            Self::Read => "read",
            Self::Wrote => "wrote",
            Self::Removed => "rm",
            Self::Called | Self::Used => "used",
            Self::Home => "",
        }
    }
}

impl Step {
    pub(super) const fn is_stop(&self) -> bool {
        self.stop.is_some()
    }

    /// It has a copy that can come back now.
    pub(super) fn can_come_back(&self) -> bool {
        self.back.as_ref().is_some_and(|back| !back.undone)
    }

    pub(super) fn is_undone(&self) -> bool {
        self.back.as_ref().is_some_and(|back| back.undone)
    }

    /// Worth a line of its own in the log.
    pub(super) fn is_loud(&self) -> bool {
        self.is_stop() || self.back.is_some() || self.no_copy.is_some() || self.did == Did::Used
    }

    /// The step where no verb stands before it.
    pub(super) fn whole(&self) -> String {
        match self.did {
            Did::Read | Did::Wrote | Did::Removed | Did::Called => {
                format!("{} {}", self.did.verb(), self.what)
            }
            Did::Ran | Did::Used | Did::Home => self.what.clone(),
        }
    }

    /// `8 files`, or nothing.
    pub(super) fn much(&self) -> &str {
        self.back.as_ref().map_or("", |back| &back.much)
    }
}

impl Run {
    pub(super) const fn works(&self) -> bool {
        self.ended.is_none()
    }

    pub(super) fn step(&self, id: &str) -> Option<&Step> {
        self.steps.iter().find(|step| step.id == id)
    }

    pub(super) fn landing(&self) -> Option<&Step> {
        self.steps.iter().rev().find(|step| step.did == Did::Home)
    }

    pub(super) fn stops(&self) -> impl Iterator<Item = &Step> {
        self.steps.iter().filter(|step| step.is_stop())
    }

    pub(super) fn quiet(&self) -> impl Iterator<Item = &Step> {
        self.steps.iter().filter(|step| !step.is_loud() && step.did != Did::Home)
    }

    /// The name of a key and where it went.
    pub(super) fn used(&self) -> Option<&Step> {
        self.steps.iter().rev().find(|step| step.did == Did::Used)
    }

    /// The steps its page shows. A run that is over for a while is told by
    /// what was not quiet.
    pub(super) fn shown(&self, now: Timestamp) -> Vec<&Step> {
        let is_long_over = self.ended.is_some_and(|end| seconds(end, now) > 3600);
        let is_shown = |step: &&Step| !is_long_over || step.is_loud() || step.did == Did::Home;
        self.steps.iter().filter(is_shown).collect()
    }

    /// The step right after a stop, when it is the safer command.
    pub(super) fn took_the_safer(&self, stop: &Step) -> Option<&Step> {
        let safer = &stop.stop.as_ref().filter(|stop| !stop.safer.is_empty())?.safer;
        let at = self.steps.iter().position(|step| step.id == stop.id)?;
        self.steps.iter().skip(at + 1).take(3).find(|step| step.what == *safer)
    }
}

/// `188 ran · 2 stopped · 2 can come back`, since midnight.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct Tally {
    pub(super) ran: usize,
    pub(super) stopped: usize,
    pub(super) back: usize,
}

impl World {
    /// Before anything is read.
    pub(super) fn empty(now: Timestamp) -> Self {
        Self { now, runs: Vec::new(), needs: None, since: HashMap::new() }
    }

    pub(super) fn tally(&self) -> Tally {
        let mut tally = Tally::default();
        let steps = self.runs.iter().flat_map(|run| &run.steps);
        for step in steps.filter(|step| day(step.at, self.now) == "Today") {
            if step.is_stop() {
                tally.stopped += 1;
            } else if matches!(step.did, Did::Ran | Did::Read | Did::Wrote | Did::Removed) {
                tally.ran += 1;
            }
            tally.back += usize::from(step.can_come_back());
        }
        tally
    }

    pub(super) fn run(&self, key: &str) -> Option<&Run> {
        self.runs.iter().find(|run| run.key == key)
    }

    pub(super) fn working(&self) -> Vec<&Run> {
        self.runs.iter().filter(|run| run.works()).collect()
    }

    /// Those that ended today, the last one first.
    pub(super) fn done(&self) -> Vec<&Run> {
        let is_today = |run: &&Run| run.ended.is_some_and(|end| day(end, self.now) == "Today");
        let mut done: Vec<&Run> = self.runs.iter().filter(is_today).collect();
        done.sort_by_key(|run| std::cmp::Reverse(run.ended));
        done
    }

    pub(super) fn last_stop(&self) -> Option<(&Run, &Step)> {
        let stops = self.runs.iter().flat_map(|run| run.stops().map(move |step| (run, step)));
        stops.max_by_key(|(_, step)| step.at)
    }

    /// `now`, `12s ago`, `4m ago`
    pub(super) fn age(&self, at: Timestamp) -> String {
        match seconds(at, self.now) {
            0..3 => "now".to_owned(),
            seconds @ 3..60 => format!("{seconds}s ago"),
            seconds @ 60..3600 => format!("{}m ago", seconds / 60),
            seconds @ 3600..86_400 => format!("{}h ago", seconds / 3600),
            seconds => format!("{}d ago", seconds / 86_400),
        }
    }

    /// For how long it works: `40s`, `18 min`, `1.5 h`.
    pub(super) fn took(&self, run: &Run) -> String {
        match seconds(run.began, run.ended.unwrap_or(self.now)) {
            seconds @ 0..60 => format!("{seconds}s"),
            seconds @ 60..3600 => format!("{} min", seconds / 60),
            seconds => format!("{}.{} h", seconds / 3600, seconds % 3600 / 360),
        }
    }

    /// The part of the log that a time is in.
    pub(super) fn part(&self, at: Timestamp) -> String {
        if seconds(at, self.now) <= 3600 {
            return "Last hour".to_owned();
        }
        let day = day(at, self.now);
        if day == "Today" { "Earlier today".to_owned() } else { day }
    }

    /// `14:32 · 4m ago`
    pub(super) fn when(&self, at: Timestamp) -> String {
        if seconds(at, self.now) < 3600 {
            format!("{} · {}", clock(at), self.age(at))
        } else {
            clock(at)
        }
    }
}

/// How many seconds lie between the two. A time in the future is now.
pub(super) fn seconds(from: Timestamp, to: Timestamp) -> i64 {
    to.duration_since(from).as_secs().max(0)
}

pub(super) fn files(number: usize) -> String {
    look::count(number, "file", "files")
}
