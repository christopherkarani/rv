use std::io::Write as _;

use super::*;

/// A computer with one box of Claude that runs, and its agent's own log.
struct Made {
    _home: tempfile::TempDir,
    log: PathBuf,
    state: State,
}

const BOX: &str = "box111";

fn made() -> Made {
    let home = tempfile::tempdir().unwrap();
    let paths = Paths::at(home.path().join(".rv"), home.path());
    let shop = std::path::Path::new("/home/t/shop");
    let log = homes::home_of(&paths, Host::Claude, shop).join(".rv/log");
    std::fs::create_dir_all(&log).unwrap();
    let mut state = State::new(paths, None);
    state.facts.boxes.insert(BOX.to_owned(), facts_of(Host::Claude));
    let log = log.join(format!("{}.jsonl", Timestamp::now().strftime("%Y-%m")));
    Made { _home: home, log, state }
}

fn facts_of(host: Host) -> BoxFacts {
    BoxFacts {
        host,
        project: "/home/t/shop".into(),
        began: Timestamp::now() - jiff::SignedDuration::from_secs(60),
        ended: None,
    }
}

impl Made {
    /// A line as the agent can write it, whatever it is.
    fn writes(&self, line: &serde_json::Value) {
        let mut file = std::fs::File::options().create(true).append(true).open(&self.log).unwrap();
        writeln!(file, "{line}").unwrap();
    }

    fn shown(&mut self) -> Vec<(String, String, bool)> {
        self.state.look_inside();
        let world = self.state.facts.world(Timestamp::now());
        let steps = world.jobs.iter().flat_map(|job| {
            let of = |step: &super::super::world::Step| {
                (job.key.clone(), step.what.clone(), step.is_stop())
            };
            job.steps.iter().map(of).collect::<Vec<_>>()
        });
        steps.collect()
    }
}

fn line(id: &str, in_box: Option<&str>, what: &str, stopped: bool) -> serde_json::Value {
    serde_json::json!({ "id": id, "at": Timestamp::now(), "host": "claude", "in_box": in_box,
        "event": "judged", "kind": "shell", "what": what, "stopped": stopped, "micros": 1,
        "kept": "mine11" })
}

#[test]
fn a_box_is_seen_at_work() {
    let mut made = made();
    made.writes(&line("one111", Some(BOX), "npm test", false));
    made.writes(&line("two222", Some(BOX), "git reset --hard", true));
    let is = |what: &str, stopped| (BOX.to_owned(), what.to_owned(), stopped);
    assert_eq!(made.shown(), [is("npm test", false), is("git reset --hard", true)]);
    // The reason is rv's own, from out here.
    let world = made.state.facts.world(Timestamp::now());
    let stop = world.jobs[0].steps[1].stop.clone().unwrap();
    assert!(!stop.harm.is_empty() && !stop.rule.is_empty(), "{stop:?}");
    // The same lines again are nothing new.
    made.writes(&line("one111", Some(BOX), "something else", false));
    assert_eq!(made.shown().len(), 2);
}

#[test]
fn a_box_that_rv_does_not_know_is_not_believed() {
    let mut made = made();
    let secret = made.state.paths.root().join("secret");
    std::fs::write(&secret, "mine").unwrap();
    for (id, name) in [
        ("one111", "../../../secret"),
        ("two222", "/etc"),
        ("three3", "box222"),
        ("../../x", BOX),
        ("", BOX),
        ("a\u{1b}[2J11", BOX),
    ] {
        made.writes(&line(id, Some(name), "npm test", false));
    }
    // Nor is one of another agent.
    made.state.facts.boxes.insert("pi1111".to_owned(), facts_of(Host::Pi));
    made.writes(&line("four44", Some("pi1111"), "npm test", false));
    assert_eq!(made.shown(), []);
    assert_eq!(std::fs::read_to_string(&secret).unwrap(), "mine");
}

#[test]
fn only_what_was_judged_is_taken_from_it() {
    let mut made = made();
    let mut come = line("one111", Some(BOX), "", false);
    come["event"] = "brought-home".into();
    come["files"] = 9.into();
    made.writes(&come);
    let mut end = line("two222", Some(BOX), "", false);
    end["event"] = "box-ended".into();
    end["began"] = serde_json::json!(Timestamp::now());
    made.writes(&end);
    let mut used = line("three3", Some(BOX), "", false);
    used["event"] = "key-used".into();
    (used["key"], used["to"]) = ("STRIPE_KEY".into(), "api.stripe.com".into());
    (used["request"], used["status"]) = ("GET /".into(), 200.into());
    made.writes(&used);
    assert_eq!(made.shown(), []);
    // Its time is one at which the box was there.
    let mut late = line("four44", Some(BOX), "ls", false);
    late["at"] = "2031-01-01T00:00:00Z".into();
    made.writes(&late);
    assert_eq!(made.shown().len(), 1);
    let world = made.state.facts.world(Timestamp::now());
    assert!(world.jobs[0].steps[0].at <= Timestamp::now());
    assert!(world.jobs[0].works());
}

#[test]
fn a_line_without_a_box_needs_one_that_is_alone() {
    let mut made = made();
    made.writes(&line("one111", None, "npm test", false));
    assert_eq!(made.shown().len(), 1);
    made.state.facts.boxes.insert("box222".to_owned(), facts_of(Host::Claude));
    made.writes(&line("two222", None, "npm run build", false));
    assert_eq!(made.shown().len(), 1);
}

#[test]
fn what_is_said_in_a_box_makes_its_jobs() {
    let mut made = made();
    let said = |id: &str, event: &str, words: &str| {
        serde_json::json!({ "id": id, "at": Timestamp::now(), "host": "claude", "in_box": BOX,
            "event": event, "words": words })
    };
    made.writes(&said("ask111", "asked", "make it blue"));
    made.writes(&line("one111", Some(BOX), "npm test", false));
    made.writes(&said("done11", "answered", &"It is blue. ".repeat(2_000)));
    made.state.look_inside();
    let world = made.state.facts.world(Timestamp::now());
    let [job] = &*world.jobs else { panic!("{:?}", world.jobs) };
    assert_eq!((&*job.ask, job.works(), job.steps.len()), ("make it blue", false, 1));
    assert!(job.says.starts_with("It is blue.") && job.answer.len() <= MOST_ANSWER);
}

#[test]
fn a_flood_is_cut() {
    let mut made = made();
    let long = "x".repeat(20_000);
    made.writes(&line("long11", Some(BOX), &long, false));
    for number in 0..150 {
        made.writes(&line(&format!("stop{number:04}"), Some(BOX), "git reset --hard", true));
    }
    let mut all = made.shown();
    for _ in 0..50 {
        all = made.shown();
    }
    let stops = all.iter().filter(|(.., stopped)| *stopped).count();
    assert_eq!(stops, boxed::MOST_STOPS);
    assert!(all.iter().all(|(_, what, _)| what.len() <= LONGEST));
}

#[test]
fn a_repair_is_named_with_what_to_type() {
    let mut guard = Guard::read(&Paths::at("/nonexistent/.rv", "/nonexistent"), None);
    guard.broken.clear();
    guard.waiting = vec![("Codex".to_owned(), "Open Codex, type /hooks and say yes to rv".into())];
    let needs = needs(&guard).unwrap();
    assert_eq!((&*needs.who, &*needs.types), ("Codex", "/hooks"));
    assert_eq!(needs.todo, "Open Codex, type /hooks and say yes to rv.");
    guard.broken = vec![("Pi".to_owned(), "its settings name an rv that is gone.".to_owned())];
    let needs = super::needs(&guard).unwrap();
    assert!(needs.todo.starts_with("Its settings name an rv that is gone. Type "));
    assert!(needs.todo.contains(&needs.types));
}

#[test]
fn a_box_that_cannot_be_counted_keeps_no_other_waiting() {
    let mut count = Counter::start();
    let before = LONGEST_COUNT + Duration::from_secs(1);
    count.now = Some((BOX.to_owned(), Instant::now().checked_sub(before).unwrap()));
    assert_eq!(count.given_up().as_deref(), Some(BOX));
    assert_eq!(count.given_up(), None);
    assert!(count.now.is_none() && count.too_long.contains(BOX));
    // It is not asked for again, and the new thread waits for the next one.
    assert!(matches!(count.answers.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty)));
}
