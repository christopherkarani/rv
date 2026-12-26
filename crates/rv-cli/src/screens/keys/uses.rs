//! What became of the real keys: written down by whatever lends them, and
//! read again by the screens about keys.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_core::{Host, Paths, new_id};
use rv_keys::index::{self, Kept};
use rv_keys::proxy::Use;
use rv_log::{Entry, Event, Log};

/// A service that says so does not know the key: it is too old, was deleted,
/// or never was one of its own.
const TURNED_AWAY: u16 = 401;

pub(in crate::screens) const fn is_turned_away(status: Option<u16>) -> bool {
    matches!(status, Some(TURNED_AWAY))
}

/// Writes down where keys went. Each place and answer has a line of its own
/// once, and when a service changes its mind about a key. The calls between
/// are counted, and written down together.
pub(in crate::screens) struct Recorder {
    log: Log,
    host: Option<Host>,
    cwd: Option<PathBuf>,
    /// The box that they went to.
    in_box: Option<String>,
    /// How long calls are only counted.
    pause: Duration,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    told: HashSet<Call>,
    keys: HashMap<String, Counted>,
}

/// The calls of one key since its last line.
struct Counted {
    last: Call,
    at: Timestamp,
    more: u32,
    written: Instant,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct Call {
    key: String,
    to: String,
    request: String,
    status: Option<u16>,
}

impl Recorder {
    pub(in crate::screens) fn new(paths: &Paths, host: Option<Host>, cwd: Option<PathBuf>) -> Self {
        let pause = Duration::from_secs(60);
        Self { log: Log::at(paths.log()), host, cwd, in_box: None, pause, state: Mutex::default() }
    }

    pub(in crate::screens) fn in_box(mut self, id: &str) -> Self {
        self.in_box = Some(id.to_owned());
        self
    }

    pub(in crate::screens) fn saw(&self, one: &Use) {
        if one.refused.is_some() {
            return;
        }
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let State { told, keys } = &mut *state;
        for key in &one.keys {
            let call = Call {
                key: key.clone(),
                to: one.host.clone(),
                request: format!("{} {}", one.method, one.path),
                status: one.status,
            };
            let at = Timestamp::now();
            let is_new = told.insert(call.clone());
            let Some(counted) = keys.get_mut(key) else {
                self.write(&call, at, 1);
                let written = Instant::now();
                keys.insert(key.clone(), Counted { last: call, at, more: 0, written });
                continue;
            };
            let turns = is_turned_away(counted.last.status) != is_turned_away(call.status);
            if is_new || turns {
                // First what was counted, so that the lines stay in order.
                self.write_counted(counted);
                self.write(&call, at, 1);
            } else {
                counted.more += 1;
            }
            (counted.last, counted.at) = (call, at);
            if is_new || turns {
                counted.written = Instant::now();
            } else if counted.written.elapsed() >= self.pause {
                self.write_counted(counted);
            }
        }
    }

    fn write_counted(&self, counted: &mut Counted) {
        let more = std::mem::take(&mut counted.more);
        counted.written = Instant::now();
        if more > 0 {
            self.write(&counted.last, counted.at, more);
        }
    }

    fn write(&self, call: &Call, at: Timestamp, times: u32) {
        let Call { key, to, request, status } = call.clone();
        let event = Event::KeyUsed { key, to, request, status, times };
        let (host, cwd) = (self.host, self.cwd.clone());
        // A full disk must not stop work.
        let in_box = self.in_box.clone();
        let _ =
            self.log.add(&Entry { id: new_id(at), at, host, session: None, cwd, in_box, event });
    }
}

impl Drop for Recorder {
    fn drop(&mut self) {
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let mut keys = std::mem::take(&mut state.keys);
        drop(state);
        keys.values_mut().for_each(|counted| self.write_counted(counted));
    }
}

/// How a key was used lately.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub(super) struct Used {
    /// The newest call. No name for a program that is no agent.
    pub(super) last: Option<(Option<Host>, Timestamp)>,
    /// What came back then.
    pub(super) status: Option<u16>,
    /// The calls of the last seven days, by whom.
    pub(super) week: Vec<(Option<Host>, u32)>,
}

impl Used {
    /// Whether the service did not take the key that rv has now.
    pub(super) const fn is_turned_away(&self) -> bool {
        is_turned_away(self.status)
    }

    pub(super) fn calls(&self) -> u32 {
        self.week.iter().map(|(_, calls)| calls).sum()
    }
}

/// How each of these keys was used, in their order.
pub(super) fn of(all: &[Kept], paths: &Paths) -> Vec<Used> {
    const WEEK: i64 = 7 * 24 * 60 * 60;
    let week = Timestamp::now().as_second() - WEEK;
    let mut uses = vec![Used::default(); all.len()];
    // Newest first.
    for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
        let Event::KeyUsed { key, status, times, .. } = entry.event else { continue };
        let Some(at) = whose(all, &key, entry.cwd.as_deref()) else { continue };
        let (Some(used), Some(kept)) = (uses.get_mut(at), all.get(at)) else { continue };
        if used.last.is_none() {
            used.last = Some((entry.host, entry.at));
            // What a service said about an older value is over.
            let is_about_it = kept.since.is_none_or(|since| entry.at >= since);
            used.status = status.filter(|_| is_about_it);
        }
        if entry.at.as_second() >= week {
            match used.week.iter_mut().find(|(host, _)| *host == entry.host) {
                Some((_, calls)) => *calls = calls.saturating_add(times),
                None => used.week.push((entry.host, times)),
            }
        }
    }
    uses.iter_mut().for_each(|used| used.week.sort_by_key(|(_, calls)| std::cmp::Reverse(*calls)));
    uses
}

/// Which key by this name programs in that folder had.
fn whose(all: &[Kept], name: &str, cwd: Option<&Path>) -> Option<usize> {
    let named = || all.iter().enumerate().filter(|(_, kept)| kept.key.name == name);
    let mut few = named();
    let first = few.next()?.0;
    if few.next().is_none() {
        return Some(first);
    }
    let some: Vec<Kept> = named().map(|(_, kept)| kept.clone()).collect();
    let serving = cwd.and_then(|cwd| index::serving(some, cwd).pop());
    serving.and_then(|own| named().find(|(_, kept)| kept.key == own.key)).map(|(at, _)| at)
}

#[cfg(test)]
mod tests {
    use rv_keys::{Key, KeyKind, Site};

    use super::*;

    fn call(status: u16, path: &str) -> Use {
        Use {
            keys: vec!["A_KEY".to_owned()],
            host: "api.a.test".to_owned(),
            method: "GET".to_owned(),
            path: path.to_owned(),
            status: Some(status),
            scrubbed: 0,
            refused: None,
        }
    }

    fn written(paths: &Paths) -> Vec<(Option<u16>, u32)> {
        let mut all: Vec<_> = Log::at(paths.log())
            .entries()
            .unwrap()
            .map(|entry| match entry.unwrap().event {
                Event::KeyUsed { status, times, .. } => (status, times),
                other => panic!("{other:?}"),
            })
            .collect();
        all.reverse();
        all
    }

    fn kept(which: Option<&str>, folder: &str) -> Kept {
        let key = Key::new("A_KEY", vec![Site::new("api.a.test")], KeyKind::Sent);
        Kept {
            key: Key { which: which.map(str::to_owned), ..key },
            folders: vec![folder.into()],
            since: None,
            looks: index::Looks::default(),
        }
    }

    #[test]
    fn calls_are_counted_and_a_change_of_mind_is_written_at_once() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv2"), home.path());
        let recorder =
            Recorder::new(&paths, Some(Host::Claude), Some("/shop".into())).in_box("box111");
        for _ in 0..5 {
            recorder.saw(&call(200, "/a"));
        }
        assert_eq!(written(&paths), [(Some(200), 1)]);
        recorder.saw(&call(401, "/a"));
        assert_eq!(written(&paths), [(Some(200), 1), (Some(200), 4), (Some(401), 1)]);
        let all = [kept(None, "/shop")];
        assert!(of(&all, &paths)[0].is_turned_away());
        // The same answer as before, but a different one than the last.
        recorder.saw(&call(200, "/a"));
        recorder.saw(&call(200, "/a"));
        assert!(!of(&all, &paths)[0].is_turned_away());
        drop(recorder);
        let used = of(&all, &paths).remove(0);
        assert_eq!(used.week, [(Some(Host::Claude), 8)]);
        assert_eq!((used.calls(), used.last.unwrap().0), (8, Some(Host::Claude)));
        let in_box = |entry: Entry| entry.in_box.as_deref() == Some("box111");
        assert!(Log::at(paths.log()).entries().unwrap().all(|entry| in_box(entry.unwrap())));
        // What rv kept to itself was no call.
        let recorder = Recorder::new(&paths, None, None);
        recorder.saw(&Use { refused: Some("no".to_owned()), ..call(200, "/a") });
        assert_eq!(of(&all, &paths)[0].calls(), 8);
    }

    #[test]
    fn an_answer_about_the_key_before_says_nothing_about_this_one() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv2"), home.path());
        Recorder::new(&paths, None, None).saw(&call(401, "/a"));
        let old = kept(None, "/shop");
        let later = Timestamp::now() + jiff::Span::new().seconds(1);
        let new = Kept { since: Some(later), ..old.clone() };
        assert!(of(&[old], &paths)[0].is_turned_away());
        let used = of(&[new], &paths).remove(0);
        assert!(!used.is_turned_away() && used.last.is_some());
    }

    #[test]
    fn each_project_has_its_own_record_of_a_name() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv2"), home.path());
        Recorder::new(&paths, None, Some("/blog".into())).saw(&call(401, "/a"));
        let all = [kept(None, "/shop"), kept(Some("blog"), "/blog")];
        let turned: Vec<bool> = of(&all, &paths).iter().map(Used::is_turned_away).collect();
        assert_eq!(turned, [false, true]);
    }
}
