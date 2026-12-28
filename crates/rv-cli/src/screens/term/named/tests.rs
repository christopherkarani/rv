use std::sync::Arc;

use super::super::jobs::{Item, Session, split};
use super::super::story::Does;
use super::super::tests::day::{at, step};
use super::super::world::{Back, Changed, Stopped};
use super::*;

/// The name of a job with these steps, and what goes on with it.
fn named_by(steps: Vec<Step>) -> (String, String) {
    let one = |(number, mut step): (usize, Step)| {
        let when = at(i64::try_from(number).unwrap() * 60);
        step.known = Arc::new(Does::of(step.did, &step.what).into());
        (step.id, step.at) = (format!("s{number}"), when);
        (when, format!("e{number}"), Item::Step(Box::new(step)))
    };
    let items = steps.into_iter().enumerate().map(one).collect();
    let session = Session {
        key: "claude s1".to_owned(),
        who: "Claude".to_owned(),
        place: "~/shop".to_owned(),
        project: None,
        in_box: false,
        open_box: None,
        closed: None,
        items,
    };
    let job = split(&session, at(900_000)).remove(0);
    (job.ask, job.also)
}

fn ran(what: &str) -> Step {
    step("s", at(0), Did::Ran, what)
}

fn wrote(path: &str, added: usize) -> Step {
    let changes = vec![Changed { path: path.to_owned(), added, removed: 0 }];
    Step { changes, ..step("s", at(0), Did::Wrote, path) }
}

fn back(files: usize, names: &[&str]) -> Option<Back> {
    Some(Back {
        copy: "c".to_owned(),
        much: super::files(files),
        files: Some(files),
        names: names.iter().map(|name| (*name).to_owned()).collect(),
        undone: false,
        missing: String::new(),
    })
}

fn is_named(steps: Vec<Step>, says: &str, also: &str) {
    let (name, more) = named_by(steps);
    assert_eq!((&*name, &*more), (says, also));
}

#[test]
fn a_job_is_named_by_what_came_of_it() {
    let look = || ran("ls src");
    let commit = || ran("git commit -qm 'Release 2.4'");
    is_named(vec![look(), look(), commit()], "Committed “Release 2.4”", "after 2 steps");
    is_named(vec![look(), commit(), look()], "Committed “Release 2.4”", "and 2 more steps");
    is_named(vec![commit()], "Committed “Release 2.4”", "");
    let push = || ran("git push origin main");
    is_named(vec![look(), push(), push()], "Pushed to main twice", "after 1 step");
    let build = |failed| Step { failed: Some(failed), ..ran("npm run build") };
    is_named(
        vec![build(true), build(false), build(true)],
        "Built the app, 3 times",
        "the last build failed",
    );
    is_named(vec![look(), build(true)], "Built it, and it failed", "after 1 step");
    let test = || ran("npm test");
    is_named(vec![look(), test()], "Ran the tests, they passed", "after 1 step");
    let github = || ran("gh run view 41 --json status");
    is_named(vec![look(), github(), github()], "Asked GitHub twice", "about its builds");
    is_named(vec![ran("npm install")], "Installed packages", "");
}

#[test]
fn files_name_a_job_by_what_changed_most() {
    let test = || ran("npm test");
    is_named(vec![wrote("a.md", 1), wrote("b.ts", 9)], "Changed b.ts and a.md", "");
    is_named(
        vec![wrote("src/a.ts", 1), wrote("src/b.ts", 9), wrote("src/c.ts", 2), test()],
        "Changed b.ts and 2 more in src",
        "then ran the tests, they passed",
    );
    is_named(
        vec![test(), wrote("a.ts", 9), wrote("src/b.ts", 2), wrote("c.ts", 1)],
        "Changed a.ts, b.ts and 1 more",
        "and ran the tests, they passed",
    );
    let removed = Step { back: back(74, &["dist"]), ..ran("rm -rf dist") };
    is_named(vec![wrote("a.md", 1), removed.clone()], "Changed a.md", "and removed dist");
    is_named(vec![ran("ls"), removed.clone()], "Removed 74 files", "after 1 step");
    is_named(vec![removed], "Removed 74 files", "dist");
}

#[test]
fn looks_say_with_what() {
    let looks = |what: &[&str]| what.iter().map(|what| ran(what)).collect::<Vec<_>>();
    is_named(looks(&["git status -s", "ls"]), "Looked around in 2 steps", "git status and ls");
    let many = ["cd a && git log -3", "git log | head", "rg -n cart src", "rg x", "rg y", "ls"];
    is_named(looks(&many), "Looked around in 6 steps", "mostly rg and git log");
}

#[test]
fn a_box_is_named_by_what_it_brought_home() {
    let home = || Step { back: back(4, &[]), ..step("s", at(0), Did::Home, "4 files came home") };
    is_named(vec![home()], "Brought 4 files home from its box", "no command ran outside it");
    is_named(
        vec![ran("npm test"), home()],
        "Brought 4 files home from its box",
        "and ran the tests, they passed",
    );
}

#[test]
fn a_job_that_only_ran_into_a_stop_says_so() {
    let stop = Stopped { rule: "folders/home".to_owned(), ..Stopped::default() };
    let stop = Step { stop: Some(stop), failed: None, ..ran("rm -rf ~") };
    is_named(vec![stop], "Tried to delete your home folder", "");
}
