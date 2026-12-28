//! The screens beside the pictures that were agreed on, at four sizes, and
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

fn codex() -> Needs {
    Needs {
        who: "Codex".to_owned(),
        todo: "Open Codex, type /hooks and say yes to rv.".to_owned(),
        types: "/hooks".to_owned(),
        until: "Until then rv does not see its commands.".to_owned(),
    }
}

/// The keys that lead to a picture, and the term they are pressed in.
fn scene(name: &str) -> (Term, Vec<Key>) {
    use Key::{Down, Enter, Letter, Right, Tab, Up};
    let mut term = term();
    let mut on_page = |job: &str, moment: usize| {
        term.page = Some(job.to_owned());
        let key = term.world.job(job).unwrap().story[moment].key.clone();
        term.picked.insert(super::state::View::Page, key);
        term.is_on_steps = true;
    };
    let down = |many: usize| vec![Down; many];
    let log = |keys: &[Key]| [&[Tab], keys].concat();
    let keys = match name {
        "open" => Vec::new(),
        "waiting" => vec![Enter],
        "doubt" | "doubt-page" | "boxed" | "box-page" | "working-page" | "done-box" => {
            let job = match name {
                "doubt" | "doubt-page" => "queue",
                "boxed" | "box-page" => "stage",
                "done-box" => "pay",
                _ => "fast",
            };
            term.picked.insert(super::state::View::Now, job.to_owned());
            if name.ends_with("page") { vec![Enter] } else { Vec::new() }
        }
        "moved" => vec![Right, Right, Down, Down],
        "box-open" | "close" | "close-all" => {
            // The pay job is over, and its box is still open.
            let pay = term.world.jobs.iter_mut().find(|job| job.key == "pay").unwrap();
            pay.open_box = Some("pay".to_owned());
            let job = if name == "box-open" { "pay" } else { "stage" };
            term.picked.insert(super::state::View::Now, job.to_owned());
            match name {
                "box-open" => Vec::new(),
                "close" => vec![Key::Back],
                _ => vec![Key::Back, Letter('a')],
            }
        }
        "one" | "one-done" => {
            term.world.jobs.retain(|job| !["old", "fast", "queue"].contains(&&*job.key));
            down(if name == "one" { 0 } else { 2 })
        }
        "many" | "many-moved" => {
            term.world = day::full();
            term.world.jobs.retain(|job| job.key != "queue");
            if name == "many" { Vec::new() } else { vec![Down, Right, Down, Up] }
        }
        "rough" | "rough-end" | "rough-back" | "rough-page" | "quiet-page" | "rough-log" => {
            term.world = day::rough();
            term.world.needs = Some(codex());
            term.looked = Some(clock(22, 40));
            match name {
                "rough-end" => down(8),
                "rough-back" => [down(7), vec![Up; 3]].concat(),
                "rough-page" => vec![Right, Enter],
                "quiet-page" => vec![Enter],
                "rough-log" => vec![Tab, Down],
                _ => Vec::new(),
            }
        }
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
        "answer" | "answer-on" | "answer-end" | "answer-steps" | "answer-back" | "short" => {
            term.page = Some(if name == "short" { "pay" } else { "rel" }.to_owned());
            match name {
                "answer-on" => down(3),
                "answer-end" => vec![Key::PageDown; 9],
                "answer-steps" => vec![Enter],
                "answer-back" => vec![Enter, Key::Escape],
                _ => Vec::new(),
            }
        }
        "question" | "question-steps" | "question-now" | "question-seen" => {
            term.world = day::asked();
            term.picked.insert(super::state::View::Now, "cmp".to_owned());
            match name {
                "question" => vec![Enter],
                "question-steps" => vec![Enter, Enter],
                "question-seen" => letters("x"),
                _ => Vec::new(),
            }
        }
        "log-answer" => {
            term.tab = super::state::Tab::Log;
            term.picked.insert(super::state::View::Log, "rel".to_owned());
            Vec::new()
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

fn compare(size: &str, columns: usize, rows: usize, many: usize) {
    let mut wrong = String::new();
    let pictures = pictures(size);
    assert_eq!(pictures.len(), many);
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
fn a_very_wide_window_looks_as_agreed() {
    compare("200x46", 200, 46, 15);
}

#[test]
fn a_wide_window_looks_as_agreed() {
    compare("132x34", 132, 34, 55);
}

#[test]
fn a_usual_window_looks_as_agreed() {
    compare("80x24", 80, 24, 55);
}

#[test]
fn a_narrow_window_looks_as_agreed() {
    compare("46x34", 46, 34, 55);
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
    press(&mut term, &[Key::Right, Key::Enter]);
    assert_eq!(term.page.as_deref(), Some("queue"));
    // The answer comes first. Its steps open where a look is needed, and
    // Enter shows what is in one.
    press(&mut term, &[Key::Enter, Key::Enter, Key::Down]);
    assert_eq!(term.open.len(), 1);
    term.draw(80, 24);
    assert!(term.me.as_ref().is_some_and(|(_, what)| what.step().is_some()));
    // Esc from a step closes what it is in.
    press(&mut term, &[Key::Escape]);
    assert!(term.open.is_empty() && term.page.is_some());
    press(&mut term, &[Key::Escape, Key::Escape]);
    term.draw(80, 24);
    assert_eq!(term.page, None);
    assert_eq!(term.me.as_ref().map(|(key, _)| &**key), Some("queue"));
    // Esc on the first screen leaves nothing by accident.
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert_eq!(press(&mut term, &[Key::Letter('q')]), Some(Deed::Quit));
    assert_eq!(press(&mut term, &[Key::Leave]), Some(Deed::Quit));
}

#[test]
fn the_arrows_go_from_box_to_box() {
    let mut term = term();
    let mut goes = |keys: &str| {
        press(&mut term, &letters(keys));
        term.draw(80, 24);
        term.me.clone().unwrap().0
    };
    // Two in a row: who waits and a doubt, then two at work, then the others.
    assert_eq!(goes(""), "old");
    assert_eq!(goes("l"), "queue");
    assert_eq!(goes("j"), "fast");
    assert_eq!(goes("h"), "stage");
    // The end of a row goes on with the next one, and the last one stays.
    assert_eq!(goes("ll"), "clean");
    assert_eq!(goes("jlj"), "pay");
    assert_eq!(goes("kkkk"), "queue");
    assert_eq!(goes("hhh"), "old");
}

#[test]
fn the_nearest_box_is_the_one_above_or_below() {
    let mut term = term();
    term.world.jobs.retain(|job| !["old", "stage"].contains(&&*job.key));
    let mut goes = |key: Key| {
        term.press(key);
        term.draw(200, 46);
        term.me.clone().unwrap().0
    };
    // Two boxes above four.
    goes(Key::Up);
    assert_eq!(goes(Key::Down), "rel");
    assert_eq!(goes(Key::Up), "queue");
    assert_eq!(goes(Key::Right), "fast");
    assert_eq!(goes(Key::Down), "pay");
    assert_eq!(goes(Key::Up), "fast");
}

#[test]
fn an_agent_that_does_nothing_is_quiet() {
    let mut term = term();
    term.world.jobs.retain(|job| job.key == "fast");
    assert!(seen(&mut term, 132).contains("One agent is working."));
    term.world.now = clock(18, 57);
    let screen = seen(&mut term, 132);
    assert!(screen.contains("One agent is quiet."), "{screen}");
    assert!(screen.contains("○ Claude") && screen.contains("quiet for 10 min"), "{screen}");
    assert!(!term.is_moving());
}

#[test]
fn the_edge_is_red_for_a_moment_after_a_stop() {
    let mut term = term();
    let stop = term.world.job("clean").unwrap().stops().next().unwrap().clone();
    let mut later = day::world();
    let job = later.jobs.iter_mut().find(|job| job.key == "fast").unwrap();
    job.steps.push(stop);
    job.story.push(Moment {
        key: "stop".to_owned(),
        at: clock(18, 47),
        to: clock(18, 47),
        says: "Tried to delete your home folder".to_owned(),
        now: None,
        kind: Kind::Quiet,
        steps: vec![job.steps.len() - 1],
        words: String::new(),
    });
    // Something else came right after it.
    let after = Moment {
        key: "after".to_owned(),
        says: "Read a.ts".to_owned(),
        steps: vec![0],
        ..job.story.last().unwrap().clone()
    };
    job.story.push(after);
    assert!(!term.was_just_stopped(term.world.job("fast").unwrap()));
    term.learn(later);
    assert!(term.was_just_stopped(term.world.job("fast").unwrap()));
    assert!(!term.was_just_stopped(term.world.job("clean").unwrap()));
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
    let paths = Paths::at(home.join(".rv"), &home);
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
    press(&mut term, &[Key::Right, Key::Letter('x')]);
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
fn a_filter_begins_at_its_first_line_also_when_news_comes_at_once() {
    let mut other = term();
    press(&mut other, &[Key::Tab, Key::Right]);
    other.draw(80, 24);
    let shown = other.keys_of_lines.split_off(1);
    let first = |news: bool| {
        let mut term = term();
        // A line picked on Now, and in the log one that the filter shows too.
        press(&mut term, &[Key::Down, Key::Tab]);
        term.draw(80, 24);
        while !term.me.as_ref().is_some_and(|(key, _)| shown.contains(key)) {
            press(&mut term, &[Key::Down]);
            term.draw(80, 24);
        }
        press(&mut term, &[Key::Right]);
        if news {
            term.learn(day::world());
        }
        term.draw(80, 24);
        (term.me.clone(), term.keys_of_lines.clone())
    };
    let (picked, lines) = first(true);
    assert_eq!(picked.map(|(key, _)| key).as_ref(), lines.first());
    assert_eq!(first(true), first(false));
}

#[test]
fn what_a_person_has_to_do_first_stands_on_top() {
    let mut term = term();
    term.world.needs = Some(codex());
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

#[test]
fn the_page_opens_on_the_answer() {
    let mut term = term();
    term.picked.insert(super::state::View::Now, "pay".to_owned());
    press(&mut term, &[Key::Enter]);
    assert!(seen(&mut term, 80).contains("npm run dev -- --flag saved-cards"));
    // Enter shows how it went, and Esc brings the answer back.
    press(&mut term, &[Key::Enter]);
    let steps = seen(&mut term, 80);
    assert!(steps.contains("How it went") && steps.contains("esc its answer"), "{steps}");
    press(&mut term, &[Key::Escape]);
    let answer = term.world.job("pay").unwrap().answer.clone();
    assert_eq!(press(&mut term, &letters("c")), Some(Deed::CopyAnswer(answer)));
    press(&mut term, &[Key::Escape]);
    assert_eq!(term.page, None);
}

#[test]
fn a_long_answer_is_read_on() {
    let mut term = term();
    term.page = Some("rel".to_owned());
    press(&mut term, &[Key::Down, Key::Down, Key::Up]);
    assert_eq!(term.scroll, 1);
    press(&mut term, &[Key::Letter(' ')]);
    assert_eq!(term.scroll, 1 + term.room - 2);
    press(&mut term, &[Key::PageDown; 9]);
    assert!(term.scroll == term.most && term.most > 0);
    assert!(still(&term.draw(80, 24), 80).contains("the end"));
    // Another job of the session begins at its start.
    press(&mut term, &[Key::Right, Key::Left]);
    assert_eq!(term.scroll, 0);
}

#[test]
fn an_answer_does_not_take_the_steps_away() {
    let ends = |keys: &[Key]| {
        let mut term = term();
        term.page = Some("fast".to_owned());
        press(&mut term, keys);
        let mut later = day::world();
        let job = later.jobs.iter_mut().find(|job| job.key == "fast").unwrap();
        (job.ended, job.answer) = (Some(clock(18, 47)), "It takes **one** second.".to_owned());
        term.learn(later);
        seen(&mut term, 80).contains("It takes one second.")
    };
    assert!(ends(&[]));
    assert!(!ends(&[Key::Up]));
}

#[test]
fn only_the_newest_job_of_an_open_box_closes_it() {
    let mut term = term();
    let pay = term.world.jobs.iter_mut().find(|job| job.key == "pay").unwrap();
    pay.open_box = Some("pay".to_owned());
    // A job on the Mac has no box to close.
    term.picked.insert(super::state::View::Now, "fast".to_owned());
    assert!(press(&mut term, &[Key::Back]).is_none());
    assert!(term.sheet.is_none());
    // The open box asks first, and Enter closes only it.
    term.picked.insert(super::state::View::Now, "pay".to_owned());
    assert!(press(&mut term, &[Key::Back]).is_none());
    assert!(matches!(&term.sheet, Some(Sheet::Close { boxes, .. }) if boxes == &["pay"]));
    assert!(
        matches!(press(&mut term, &[Key::Enter]), Some(Deed::Close(boxes)) if boxes == ["pay"])
    );
    // `a` only shows every open box; esc leaves them open.
    let mut term = term_with_two();
    press(&mut term, &[Key::Back, Key::Letter('a')]);
    assert!(matches!(&term.sheet, Some(Sheet::Close { boxes, since: None }) if boxes.len() == 2));
    assert!(press(&mut term, &[Key::Escape]).is_none());
    assert!(term.sheet.is_none());
}

fn term_with_two() -> Term {
    let mut term = term();
    let pay = term.world.jobs.iter_mut().find(|job| job.key == "pay").unwrap();
    pay.open_box = Some("pay".to_owned());
    term.picked.insert(super::state::View::Now, "stage".to_owned());
    term
}

#[test]
fn a_box_with_many_jobs_still_says_what_closing_cuts_off() {
    let mut term = term();
    let stage = term.world.job("stage").unwrap().clone();
    let pay = term.world.job("pay").unwrap().clone();
    for number in 0..30 {
        let mut one = pay.clone();
        one.key = format!("pay {number}");
        one.ask = format!("job number {number}");
        one.open_box = stage.open_box.clone();
        one.began = stage.began - jiff::SignedDuration::from_secs(60 * (number + 1));
        term.world.jobs.push(one);
    }
    term.picked.insert(super::state::View::Now, "stage".to_owned());
    press(&mut term, &[Key::Back]);
    let drawn = still(&term.draw(80, 24), 80);
    assert!(drawn.contains("is cut off"), "{drawn}");
    assert!(drawn.contains("takes it back."), "{drawn}");
    assert!(drawn.contains("earlier, all done"), "{drawn}");
    // The newest that is done is named, the oldest is not.
    assert!(drawn.contains("job number 0 "), "{drawn}");
    assert!(!drawn.contains("job number 29 "), "{drawn}");
}

#[test]
fn a_box_that_ended_meanwhile_is_not_closed() {
    let mut term = term_with_two();
    press(&mut term, &[Key::Back]);
    for job in &mut term.world.jobs {
        job.open_box = None;
    }
    let drawn = still(&term.draw(80, 24), 80);
    assert!(drawn.contains("That box is closed already."), "{drawn}");
    assert!(press(&mut term, &[Key::Enter]).is_none());
}

#[test]
fn many_open_boxes_still_say_what_closing_cuts_off() {
    let mut term = term();
    let pay = term.world.job("pay").unwrap().clone();
    for number in 0..25 {
        let mut one = pay.clone();
        one.key = format!("box {number}");
        one.place = format!("~/project-{number}");
        one.open_box = Some(one.key.clone());
        term.world.jobs.push(one);
    }
    term.picked.insert(super::state::View::Now, "stage".to_owned());
    press(&mut term, &[Key::Back, Key::Letter('a')]);
    let drawn = still(&term.draw(80, 24), 80);
    assert!(drawn.contains("is cut off"), "{drawn}");
    assert!(drawn.contains("takes it back."), "{drawn}");
    assert!(drawn.contains("more boxes"), "{drawn}");
}
