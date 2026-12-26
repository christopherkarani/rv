//! The screens beside the pictures that were agreed on, at three sizes, and
//! what the keys do.
//!
//! `tests/pictures/term` holds the agreed mockup as text: a picked row begins
//! with `>` and a filled word stands in brackets.

pub(super) mod day;

use std::collections::HashMap;
use std::path::Path;

use rv_core::{Host, Paths};
use rv_undo::{Budget, Keeper, Loss};

use super::state::{Deed, Sheet, Tab, Term};
use super::world::{Doubt, Kind, Moment, Needs, Since};
use crate::look::{Key, still};
use day::{at, clock};

fn term() -> Term {
    let mut term = Term::new(day::world());
    term.computer = "Mac";
    term.looked = Some(clock(8, 40));
    term
}

fn letters(text: &str) -> Vec<Key> {
    text.chars().map(Key::Letter).collect()
}

/// The keys that lead to a picture, and the term they are pressed in.
fn scene(name: &str) -> (Term, Vec<Key>) {
    use Key::{Down, Enter, Letter, Right, Tab, Up};
    let mut term = term();
    let mut on_page = |job: &str, moment: usize| {
        term.page = Some(job.to_owned());
        let key = term.world.job(job).unwrap().story[moment].key.clone();
        term.picked.insert(super::state::View::Page, key);
    };
    let down = |many: usize| vec![Down; many];
    let log = |keys: &[Key]| [&[Tab], keys].concat();
    let keys = match name {
        "open" => Vec::new(),
        "doubt" => down(1),
        "waiting" => vec![Enter],
        "doubt-page" => vec![Down, Enter],
        "boxed" => down(2),
        "box-page" => [down(2), vec![Enter]].concat(),
        "working-page" => [down(3), vec![Enter]].concat(),
        "job" | "job-open" | "job-step" | "command" | "stop" | "stop-open" | "said" => {
            let is_first = name.starts_with("job") || name == "command";
            let many = if is_first { 0 } else { 3 };
            on_page("rel", many);
            match name {
                "job-open" => [down(6), vec![Enter]].concat(),
                "job-step" => [down(6), vec![Enter, Down]].concat(),
                "command" => [down(6), vec![Enter, Down, Enter]].concat(),
                "stop-open" => vec![Enter],
                "said" => [down(20), vec![Enter]].concat(),
                _ => Vec::new(),
            }
        }
        "done" => log(&down(30)),
        "put-back-page" => log(&[down(30), vec![Up, Up, Enter]].concat()),
        "undo" => {
            term.picked.insert(super::state::View::Now, "clean".to_owned());
            letters("u")
        }
        "undo-one" => log(&[Right, Right, Letter('u')]),
        "undo-undo" => log(&[vec![Right, Right], down(9), letters("u")].concat()),
        "new" => {
            term.here = Some((Path::new("/").to_owned(), "~/shop".to_owned()));
            vec![Letter('n'), Down]
        }
        "keys" => letters("?"),
        "log" => log(&[]),
        "log-stop" => log(&[Right]),
        "log-back" => log(&[Right, Right]),
        "log-end" => log(&down(40)),
        "find" => log(&letters("/compose")),
        "find-file" => log(&letters("/cards.ts")),
        "find-none" => log(&letters("/zebra")),
        "calm" => {
            term.world.jobs.retain(|job| !job.works() && job.key != "queue");
            term.world.now = clock(16, 2);
            term.looked = Some(clock(14, 30));
            Vec::new()
        }
        other => panic!("no scene {other}"),
    };
    (term, keys)
}

fn pictures(size: &str) -> Vec<(String, String)> {
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/pictures/term");
    let text = std::fs::read_to_string(folder.join(format!("{size}.txt"))).unwrap();
    let scenes = text.split("=== ").skip(1);
    scenes.filter_map(|one| one.split_once('\n')).map(|(a, b)| (a.into(), b.into())).collect()
}

fn compare(size: &str, columns: usize, rows: usize) {
    let mut wrong = String::new();
    let pictures = pictures(size);
    assert_eq!(pictures.len(), 29);
    for (name, picture) in pictures {
        let (mut term, keys) = scene(&name);
        term.draw(columns, rows);
        for key in keys {
            term.press(key);
            term.draw(columns, rows);
        }
        let drawn = still(&term.draw(columns, rows), columns);
        assert_eq!(drawn.lines().count(), rows, "{size} {name}");
        for (number, (is, should)) in drawn.lines().zip(picture.lines()).enumerate() {
            if is != should {
                wrong.push_str(&format!(
                    "{size} {name} {number}\n  is     {is}\n  should {should}\n"
                ));
            }
        }
    }
    assert!(wrong.is_empty(), "\n{wrong}");
}

#[test]
fn a_wide_window_looks_as_agreed() {
    compare("132x34", 132, 34);
}

#[test]
fn a_usual_window_looks_as_agreed() {
    compare("80x24", 80, 24);
}

#[test]
fn a_narrow_window_looks_as_agreed() {
    compare("46x34", 46, 34);
}

fn press(term: &mut Term, keys: &[Key]) -> Option<Deed> {
    keys.iter().fold(None, |_, key| {
        term.draw(80, 24);
        term.press(*key)
    })
}

fn seen(term: &mut Term, columns: usize) -> String {
    still(&term.draw(columns, 34), columns)
}

#[test]
fn enter_goes_in_and_esc_comes_back() {
    let mut term = term();
    press(&mut term, &[Key::Down, Key::Enter]);
    assert_eq!(term.page.as_deref(), Some("queue"));
    // It opens where a look is needed, and Enter shows what is in it.
    press(&mut term, &[Key::Enter, Key::Down]);
    assert_eq!(term.open.len(), 1);
    term.draw(80, 24);
    assert!(term.me.as_ref().is_some_and(|(_, what)| what.step().is_some()));
    // Esc from a step closes what it is in.
    press(&mut term, &[Key::Escape]);
    assert!(term.open.is_empty() && term.page.is_some());
    press(&mut term, &[Key::Escape]);
    term.draw(80, 24);
    assert_eq!(term.page, None);
    assert_eq!(term.me.as_ref().map(|(key, _)| &**key), Some("queue"));
    // Esc on the first screen leaves nothing by accident.
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert_eq!(press(&mut term, &[Key::Letter('q')]), Some(Deed::Quit));
    assert_eq!(press(&mut term, &[Key::Leave]), Some(Deed::Quit));
}

#[test]
fn a_line_of_the_log_opens_its_place_in_the_story() {
    let mut term = term();
    press(&mut term, &[Key::Tab, Key::Right, Key::Down, Key::Enter]);
    assert_eq!(term.page.as_deref(), Some("clean"));
    let screen = seen(&mut term, 80);
    let picked = screen.lines().find(|line| line.starts_with('>')).unwrap();
    assert!(picked.contains("Tried to delete your home folder"), "{screen}");
}

#[test]
fn the_arrows_go_through_the_jobs_of_a_session() {
    let mut term = term();
    term.page = Some("rel".to_owned());
    press(&mut term, &[Key::Right]);
    assert_eq!(term.page.as_deref(), Some("clean"));
    press(&mut term, &[Key::Left, Key::Left, Key::Left]);
    assert_eq!(term.page.as_deref(), Some("pay"));
}

#[test]
fn letters_are_only_letters_while_one_looks_for_something() {
    let mut term = term();
    press(&mut term, &letters("/quja"));
    assert_eq!(term.find.as_deref(), Some("quja"));
    press(&mut term, &[Key::Back; 4]);
    press(&mut term, &letters("rm -rf coverage"));
    let screen = seen(&mut term, 80);
    assert!(screen.contains("1 job") && screen.contains("old builds can go"), "{screen}");
    press(&mut term, &[Key::Escape]);
    assert_eq!((term.find.as_deref(), term.tab), (None, Tab::Log));
}

#[test]
fn nothing_comes_back_before_a_yes() {
    let mut term = term();
    term.picked.insert(super::state::View::Now, "clean".to_owned());
    assert_eq!(press(&mut term, &[Key::Letter('u')]), None);
    assert!(matches!(term.sheet, Some(Sheet::Undo { since: None, .. })));
    // Esc leaves it.
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert!(term.sheet.is_none());
    // The newest copy goes first: an older one may be under it.
    let deed = press(&mut term, &[Key::Letter('u'), Key::Enter]);
    let copies = ["copy clean3-0", "copy clean2-0"].map(str::to_owned).to_vec();
    assert_eq!(deed, Some(Deed::PutBack(copies)));
    // While it is being done no key does anything, but Ctrl-C leaves.
    assert_eq!(press(&mut term, &[Key::Enter]), None);
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert!(term.sheet.is_some());
    assert_eq!(press(&mut term, &[Key::Leave]), Some(Deed::Quit));
}

#[test]
fn what_somebody_changed_since_is_said_before_a_yes() {
    let mut term = term();
    let since = Since {
        says: "notes/old-plan.md was changed after".to_owned(),
        what: "Claude's command".to_owned(),
    };
    term.world.since.insert("copy clean3-0".to_owned(), since);
    term.picked.insert(super::state::View::Now, "clean".to_owned());
    press(&mut term, &letters("u"));
    for columns in [132, 80] {
        let screen = seen(&mut term, columns);
        assert!(
            screen.contains("notes/old-plan.md was changed after Claude's command."),
            "{screen}"
        );
    }
}

#[test]
fn what_is_written_while_one_reads_is_said_first_too() {
    let folder = tempfile::tempdir().unwrap();
    // A Mac's folder for temporary files is reached through a link.
    let home = folder.path().canonicalize().unwrap();
    let paths = Paths::at(home.join(".rv2"), &home);
    let file = home.join("plan.md");
    std::fs::write(&file, "old\n").unwrap();
    let gone = vec![Loss::Paths(vec![file.clone()])].into();
    let keeper = Keeper::at(paths.undo()).with_home(paths.home());
    let id = "clean3".to_owned();
    keeper.keep(&id, Host::Claude, "rm plan.md", &gone, Budget::default()).unwrap().unwrap();
    std::fs::remove_file(&file).unwrap();
    let ids = [id.clone()];
    assert_eq!(super::not_named(&ids, &HashMap::new(), &paths), HashMap::new());
    std::fs::write(&file, "new\n").unwrap();
    // Right after the command, it could have been the command.
    let soon = std::time::SystemTime::now() + std::time::Duration::from_secs(60);
    std::fs::File::options().write(true).open(&file).unwrap().set_modified(soon).unwrap();
    let later = super::not_named(&ids, &HashMap::new(), &paths);
    assert_eq!(later[&id].says, "~/plan.md was changed after");
    // What the person has read of does not keep them.
    assert_eq!(super::not_named(&ids, &later, &paths), HashMap::new());

    let mut term = term();
    term.picked.insert(super::state::View::Now, "clean".to_owned());
    press(&mut term, &[Key::Letter('u'), Key::Enter]);
    term.warn(HashMap::from([("copy clean3-0".to_owned(), later[&id].clone())]));
    let screen = seen(&mut term, 80);
    assert!(screen.contains("plan.md was changed after Claude's command."), "{screen}");
    assert!(matches!(press(&mut term, &[Key::Enter]), Some(Deed::PutBack(_))));
}

#[test]
fn c_copies_the_safer_command() {
    let mut term = term();
    assert_eq!(press(&mut term, &letters("c")), None);
    press(&mut term, &[Key::Tab, Key::Right, Key::Down, Key::Down, Key::Down]);
    let safer = "git push --force-with-lease".to_owned();
    assert_eq!(press(&mut term, &letters("c")), Some(Deed::Copy(safer)));
}

#[test]
fn a_new_job_starts_in_the_project_one_looks_at() {
    let mut term = term();
    let folder = tempfile::tempdir().unwrap();
    let project = folder.path().to_owned();
    // Without a project there is nowhere to start it.
    assert_eq!(press(&mut term, &letters("n")), None);
    assert!(term.sheet.is_none() && term.toast.is_some());
    term.here = Some((project.clone(), "~/here".to_owned()));
    let deed = press(&mut term, &[Key::Letter('n'), Key::Down, Key::Enter]);
    assert_eq!(deed, Some(Deed::Start(Host::Codex, project)));
    let other = tempfile::tempdir().unwrap();
    for job in &mut term.world.jobs {
        job.project = Some(other.path().to_owned());
    }
    press(&mut term, &[Key::Enter]);
    let deed = press(&mut term, &[Key::Letter('n'), Key::Enter]);
    assert_eq!(deed, Some(Deed::Start(Host::Claude, other.path().to_owned())));
}

#[test]
fn a_job_that_was_seen_moves_to_the_others() {
    let mut term = term();
    press(&mut term, &[Key::Down, Key::Letter('x')]);
    let screen = seen(&mut term, 80);
    assert!(!screen.contains("its last tests failed"), "{screen}");
    // It is remembered until the next time.
    let last = super::last::Last::of(&term);
    assert_eq!((last.looked, last.seen.len()), (Some(clock(18, 47)), 1));
    let folder = tempfile::tempdir().unwrap();
    let file = folder.path().join("term.json");
    last.save(&file);
    let mut later = self::term();
    later.seen = super::last::Last::load(&file).seen;
    let doubt = |term: &Term| term.doubt(term.world.job("queue").unwrap());
    assert_eq!(doubt(&later), None);
    // When it goes on and ends like that again, it needs another look.
    let at_work = later.world.jobs.iter_mut().find(|job| job.key == "queue").unwrap();
    at_work.ended = Some(clock(18, 0));
    assert_eq!(doubt(&later), Some(Doubt::TestsFailed));
    std::fs::write(&file, "not ours").unwrap();
    assert_eq!(super::last::Last::load(&file).looked, None);
}

#[test]
fn the_picked_line_stays_when_others_come() {
    let mut term = term();
    press(&mut term, &[Key::Tab, Key::Down, Key::Down]);
    term.draw(80, 24);
    let picked = term.me.clone();
    let mut later = day::world();
    let mut new = later.job("slow").unwrap().clone();
    (new.key, new.began) = ("new".to_owned(), clock(18, 46));
    later.jobs.push(new);
    term.learn(later);
    let screen = still(&term.draw(80, 24), 80);
    assert_eq!(term.me, picked, "{screen}");
}

#[test]
fn what_a_person_has_to_do_first_stands_on_top() {
    let mut term = term();
    term.world.needs = Some(Needs {
        who: "Codex".to_owned(),
        todo: "Open Codex, type /hooks and say yes to rv.".to_owned(),
        types: "/hooks".to_owned(),
        until: "Until then rv does not see its commands.".to_owned(),
    });
    term.world.deaf = Some("Claude does not tell rv yet what you ask it.".to_owned());
    for columns in [132, 80, 46] {
        let screen = seen(&mut term, columns);
        for says in ["Codex needs you.", "/hooks", "Claude does not tell rv yet"] {
            assert!(screen.contains(says), "{screen}");
        }
    }
}

#[test]
fn a_part_that_just_came_is_new_and_an_end_is_news() {
    let mut term = term();
    let mut later = day::world();
    let job = later.jobs.iter_mut().find(|job| job.key == "fast").unwrap();
    job.story.push(Moment {
        key: "new".to_owned(),
        at: clock(18, 47),
        to: clock(18, 47),
        says: "Read 2 files".to_owned(),
        now: None,
        kind: Kind::Quiet,
        steps: vec![0, 1],
        words: String::new(),
    });
    job.ended = Some(at(18 * 3600 + 47 * 60));
    let job = job.clone();
    term.learn(later);
    assert!(term.since("new").is_some() && term.just_ended(&job).is_some());
    // What was there already is not.
    assert!(term.since(&term.world.job("stage").unwrap().story[2].key).is_none());
}

#[test]
fn every_size_is_drawn_in_full() {
    let names: Vec<String> = pictures("80x24").into_iter().map(|(name, _)| name).collect();
    for (columns, rows) in [(20, 6), (30, 10), (59, 12), (60, 20), (109, 24), (110, 12), (240, 70)]
    {
        for name in &names {
            let (mut term, keys) = scene(name);
            for key in keys {
                term.draw(columns, rows);
                term.press(key);
            }
            let lines = term.draw(columns, rows);
            assert_eq!(lines.len(), rows, "{name} {columns}x{rows}");
            assert!(lines.iter().all(|line| line.width() <= columns), "{name} {columns}x{rows}");
        }
    }
}

#[test]
fn nothing_yet_says_what_will_be_here() {
    let mut term = Term::new(super::world::World::empty(clock(9, 0)));
    for columns in [132, 80, 46, 20] {
        assert!(seen(&mut term, columns).contains("Nothing"), "{columns}");
        term.press(Key::Tab);
        assert!(seen(&mut term, columns).contains("Nothing yet."), "{columns}");
        term.press(Key::Tab);
    }
}

#[test]
fn a_long_word_is_wrapped_and_never_lost() {
    let text = "日本語".repeat(9);
    let lines = super::draw::wrap(&text, 7);
    assert_eq!(lines.concat(), text);
    assert!(lines.iter().all(|line| crate::look::width(line) <= 7), "{lines:?}");
    assert_eq!(super::draw::wrap("a bb ccc", 4), ["a bb", "ccc"]);
}
