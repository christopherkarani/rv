//! `rv app feed`: what rv term knows, as one JSON line each time it changes,
//! for rv's Mac app. The app draws it; every number comes from here, so that
//! the app and rv term cannot disagree.
//!
//! It holds what the person asked their agents, so a person must be asking,
//! as for rv term. The app runs it in a terminal of its own.

use std::process::ExitCode;
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::home::waiting;
use rv_box::run;
use rv_core::{Paths, Result};
use rv_keys::index;
use serde_json::{Value, json};

use super::reader::Reader;
use super::world::{Did, Job, Step, World};
use crate::screens::held;
use crate::{look, person};

/// How often the feed looks for news.
const LOOK: Duration = Duration::from_millis(250);
/// A line goes out at least this often, so that the app knows rv is there.
const BEAT: Duration = Duration::from_secs(5);
/// How often it reads the held files and the key list from disk.
const DISK: Duration = Duration::from_secs(1);
/// The newest steps of a job that the feed names.
const MOST_STEPS: usize = 120;
/// The most of an answer that it sends.
const MOST_ANSWER: usize = 4 * 1024;

pub(in crate::screens) fn show(paths: &Paths) -> Result<ExitCode> {
    person::check("watch your agents in rv's app")?;
    let reader = Reader::start(paths, std::env::current_dir().ok());
    let mut world =
        reader.first(Duration::from_millis(1200)).unwrap_or_else(|| World::empty(Timestamp::now()));
    let mut sent = Instant::now() - BEAT;
    let mut last = String::new();
    let mut read = Instant::now() - DISK;
    let mut disk = (Vec::new(), Vec::new());
    loop {
        if let Some(news) = reader.news() {
            world = news;
        }
        if read.elapsed() >= DISK {
            (disk, read) = (on_disk(paths), Instant::now());
        }
        let line = snapshot(&world, &disk).to_string();
        if line != last || sent.elapsed() >= BEAT {
            // The app is gone when nobody reads.
            if !look::data_now(&line) {
                return Ok(ExitCode::SUCCESS);
            }
            (last, sent) = (line, Instant::now());
        }
        std::thread::sleep(LOOK);
    }
}

/// The held files and the keys, as the app is shown them.
fn on_disk(paths: &Paths) -> (Vec<Value>, Vec<Value>) {
    let held: Vec<Value> = waiting(&run::held(paths)).iter().map(held::as_json).collect();
    let keys: Vec<Value> = index::load(&paths.keys())
        .unwrap_or_default()
        .iter()
        .map(|kept| {
            json!({
                "name": kept.key.name,
                "sites": kept.key.sites.iter().map(|site| site.host.clone()).collect::<Vec<_>>(),
                "test": kept.looks.is_test,
            })
        })
        .collect();
    (held, keys)
}

fn snapshot(world: &World, (held, keys): &(Vec<Value>, Vec<Value>)) -> Value {
    let jobs: Vec<Value> = world.jobs.iter().map(job).collect();
    json!({
        "feed": 1,
        "now": world.now.to_string(),
        "boxes": world.open_boxes(),
        "needs": world.needs.as_ref().map(|needs| json!({
            "who": needs.who,
            "todo": needs.todo,
            "types": needs.types,
            "until": needs.until,
        })),
        "jobs": jobs,
        "held": held,
        "keys": keys,
    })
}

fn job(job: &Job) -> Value {
    let skip = job.steps.len().saturating_sub(MOST_STEPS);
    let end = job.answer.floor_char_boundary(MOST_ANSWER);
    json!({
        "key": job.key,
        "session": job.session,
        "who": job.who,
        "place": job.place,
        "project": job.project.as_ref().map(|project| project.display().to_string()),
        "in_box": job.in_box,
        "open_box": job.open_box,
        "began": job.began.to_string(),
        "ended": job.ended.map(|at| at.to_string()),
        "last": job.last.to_string(),
        "ask": job.ask,
        "says": job.says,
        "answer": job.answer.get(..end).unwrap_or_default(),
        "doing": job.doing(),
        "outcome": job.outcome(),
        "waits": job.waits.map(|at| at.to_string()),
        "asks": job.asks,
        "broke": job.broke,
        "tests": job.tests.map(|(passed, at)| json!({ "passed": passed, "at": at.to_string() })),
        "commits": job.commits,
        "pushes": job.pushes,
        "files": job.files.iter().map(|one| json!({
            "path": one.path, "added": one.added, "removed": one.removed,
        })).collect::<Vec<_>>(),
        "keys": job.keys.iter().filter(|name| !name.is_empty()).collect::<Vec<_>>(),
        "key_uses": job.key_uses.iter().map(|((key, to), times)| json!({
            "key": key, "to": to, "times": times,
        })).collect::<Vec<_>>(),
        "sites": job.sites.iter().map(|(to, times)| json!({ "to": to, "times": times })).collect::<Vec<_>>(),
        "steps": job.steps.iter().skip(skip).map(step).collect::<Vec<_>>(),
    })
}

fn step(step: &Step) -> Value {
    let did = match step.did {
        Did::Ran => "ran",
        Did::Read => "read",
        Did::Wrote => "wrote",
        Did::Removed => "removed",
        Did::Called => "called",
        Did::Home => "home",
    };
    json!({
        "id": step.id,
        "at": step.at.to_string(),
        "until": step.until.map(|at| at.to_string()),
        "did": did,
        "what": step.what,
        "failed": step.failed,
        "tests": step.tests,
        "stop": step.stop.as_ref().map(|stop| json!({
            "harm": stop.harm,
            "safer": stop.safer,
            "note": stop.note,
            "part": stop.part,
        })),
        "changes": step.changes.iter().map(|one| json!({
            "path": one.path, "added": one.added, "removed": one.removed,
        })).collect::<Vec<_>>(),
    })
}
