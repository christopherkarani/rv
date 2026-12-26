use jiff::SignedDuration;
use rv_core::Host;

use super::*;

fn at(seconds: i64) -> Timestamp {
    let start: Timestamp = "2026-06-10T12:00:00Z".parse().unwrap();
    start + SignedDuration::from_secs(seconds)
}

fn ran(id: &str, when: i64, what: &str) -> Entry {
    Entry {
        id: id.to_owned(),
        at: at(when),
        host: Some(Host::Claude),
        session: Some("s".to_owned()),
        cwd: Some("/home/t/shop".into()),
        in_box: None,
        event: Event::Judged {
            kind: "shell".to_owned(),
            what: what.to_owned(),
            stopped: false,
            stop: None,
            unread: Vec::new(),
            kept: None,
            not_kept: None,
            micros: 900,
            call: None,
            changes: Vec::new(),
        },
    }
}

fn copy(id: &str, undoes: Option<&str>, put_back: Option<i64>) -> Copy {
    let file = serde_json::json!({ "was_at": "/home/t/shop/dist", "kind": "folder", "entries": 4,
        "folders": 1 });
    let nothing = serde_json::json!({ "was_at": "/home/t/shop/dist", "kind": "nothing", "entries": 0,
        "folders": 0, "new": 3 });
    let is_undo_of_an_undo = undoes.is_none() || id.starts_with("back");
    serde_json::from_value(serde_json::json!({
        "id": id, "at": at(0), "host": "claude", "command": "rm -rf dist",
        "project": "/home/t/shop", "files": [if is_undo_of_an_undo { file } else { nothing }],
        "references": [], "git": [], "missing": [], "bytes": 10, "undoes": undoes,
        "put_back": put_back.map(at),
    }))
    .unwrap()
}

fn facts(entries: Vec<Entry>) -> Facts {
    Facts { home: "/home/t".into(), entries, ..Facts::default() }
}

#[test]
fn a_key_of_a_program_on_this_computer_is_not_said_to_be_in_a_box() {
    let used = Entry {
        session: None,
        event: Event::KeyUsed {
            key: "STRIPE_SECRET_KEY".to_owned(),
            to: "api.stripe.com".to_owned(),
            request: "GET /v1/charges".to_owned(),
            status: Some(200),
            times: 1,
        },
        ..ran("key111", 12, "")
    };
    let world = facts(vec![ran("one111", 10, "npm test"), used]).world(at(20));
    let mut term = super::super::state::Term::new(world);
    term.tab = super::super::state::Tab::Log;
    for (cols, rows) in [(132, 34), (80, 24), (46, 34)] {
        let screen = crate::look::still(&term.draw(cols, rows), cols);
        assert!(screen.contains("had"), "{screen}");
        assert!(screen.contains("stand-in") && !screen.contains("box"), "{screen}");
    }
}

fn a_box(began: i64, ended: Option<i64>) -> BoxFacts {
    BoxFacts {
        host: Host::Claude,
        project: "/home/t/shop".into(),
        began: at(began),
        ended: ended.map(at),
        keys: vec!["STRIPE_SECRET_KEY".to_owned(), "STRIPE_KEY".to_owned()],
    }
}

#[test]
fn a_session_is_one_run_until_it_rests() {
    let hours = 7 * 3600;
    let mut other = ran("other1", 5, "ls");
    other.session = Some("t".to_owned());
    let entries = vec![
        ran("one111", 0, "ls"),
        other,
        ran("two222", 9, "npm test"),
        ran("late11", hours, "ls"),
    ];
    let world = facts(entries).world(at(hours + 60));
    let told: Vec<(usize, bool)> =
        world.runs.iter().map(|run| (run.steps.len(), run.works())).collect();
    assert_eq!(told, [(2, false), (1, false), (1, true)]);
    assert_eq!(world.runs[0].place, "~/shop");
    assert_eq!(world.runs[0].ended, Some(at(9)));
}

#[test]
fn a_run_goes_on_under_the_same_name() {
    let all = vec![ran("one111", 0, "ls"), ran("two222", 3600, "npm test")];
    let before = facts(all[..1].to_vec()).world(at(3000));
    let after = facts(all).world(at(3601));
    assert!(!before.runs[0].works() && after.runs[0].works());
    assert_eq!(before.runs[0].key, after.runs[0].key);
}

#[test]
fn a_box_is_told_by_both_logs_once() {
    let mut stop = ran("stop11", 20, "git reset --hard");
    stop.in_box = Some("box111".to_owned());
    if let Event::Judged { stopped, .. } = &mut stop.event {
        *stopped = true;
    }
    let mut home = ran("home11", 30, "");
    home.in_box = Some("box111".to_owned());
    let came = |path: &str, added, removed| rv_log::Came { path: path.to_owned(), added, removed };
    let changed = vec![came("a.txt", 2, 1)];
    home.event = Event::BroughtHome { files: 1, kept: None, changed };
    let key = |id: &str, when: i64| Entry {
        in_box: Some("box111".to_owned()),
        event: Event::KeyUsed {
            key: "STRIPE_SECRET_KEY".to_owned(),
            to: "api.stripe.com".to_owned(),
            request: "GET /v1/charges".to_owned(),
            status: Some(200),
            times: 3,
        },
        ..ran(id, when, "")
    };
    let mut all = facts(vec![key("key111", 11), key("key222", 12), stop.clone(), home]);
    all.boxes.insert("box111".to_owned(), a_box(0, Some(31)));
    let mut written = ran("write1", 5, "/work/src/cart.ts");
    if let Event::Judged { kind, .. } = &mut written.event {
        *kind = "write".to_owned();
    }
    all.inside.insert("box111".to_owned(), vec![written, stop]);
    let world = all.world(at(40));
    let [run] = &*world.runs else { panic!("{:?}", world.runs) };
    let steps: Vec<(Did, &str)> = run.steps.iter().map(|step| (step.did, &*step.what)).collect();
    assert_eq!(
        steps,
        [
            (Did::Wrote, "src/cart.ts"),
            (Did::Used, "Stripe key at api.stripe.com"),
            (Did::Ran, "git reset --hard"),
            (Did::Home, "1 file came home"),
        ]
    );
    assert_eq!(run.keys, ["Stripe"]);
    assert_eq!(run.files, [Changed { path: "a.txt".to_owned(), added: 2, removed: 1 }]);
}

#[test]
fn what_a_box_says_of_a_copy_counts_for_nothing() {
    let mut line = ran("rm1111", 5, "rm -rf dist");
    if let Event::Judged { kept, not_kept, .. } = &mut line.event {
        *kept = Some("mine11".to_owned());
        *not_kept = Some(NotKept::Failed);
    }
    let mut all = facts(Vec::new());
    // The copy is there, and a person's.
    all.copies = vec![copy("mine11", None, None)];
    all.boxes.insert("box111".to_owned(), a_box(0, None));
    all.inside.insert("box111".to_owned(), vec![line]);
    let world = all.world(at(6));
    let step = &world.runs[0].steps[0];
    assert_eq!((&step.back, step.no_copy), (&None, None));
}

#[test]
fn each_undo_turns_it_around() {
    let mut line = ran("rm1111", 5, "rm -rf dist");
    if let Event::Judged { kept, .. } = &mut line.event {
        *kept = Some("own111".to_owned());
    }
    let mut all = facts(vec![line]);
    let back = |all: &Facts| all.world(at(6)).runs[0].steps[0].back.clone().unwrap();
    all.copies = vec![copy("own111", None, None)];
    let one = back(&all);
    assert_eq!((&*one.copy, one.undone, &*one.much), ("own111", false, "3 files"));
    assert_eq!(one.will, "3 files come back to dist");
    all.copies = vec![copy("undo11", Some("own111"), None), copy("own111", None, Some(7))];
    let two = back(&all);
    assert_eq!((&*two.copy, two.undone), ("undo11", true));
    assert_eq!(two.again, "Takes away dist again, 3 files");
    all.copies = vec![
        copy("back11", Some("undo11"), None),
        copy("undo11", Some("own111"), Some(8)),
        copy("own111", None, Some(7)),
    ];
    let three = back(&all);
    assert_eq!((&*three.copy, three.undone), ("back11", false));
    // Its copies are gone by now.
    all.copies.clear();
    assert_eq!(all.world(at(6)).runs[0].steps[0].back, None);
}

#[test]
fn a_file_outside_the_project_keeps_its_folder() {
    let all = facts(Vec::new());
    let path = |what: &str| all.path(what, Path::new("/home/t/shop"));
    assert_eq!(path("/home/t/shop/a.ts /home/t/shop/src/b.ts"), "a.ts src/b.ts");
    assert_eq!(path("/home/t/notes.md"), "~/notes.md");
    assert_eq!(path("/etc/hosts"), "/etc/hosts");
}
