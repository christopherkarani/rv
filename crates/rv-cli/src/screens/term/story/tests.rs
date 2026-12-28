use std::sync::Arc;

use super::super::tests::day::{self, at, step};
use super::super::world::{Back, Stopped};
use super::*;

/// The steps as rv would know them from its log.
fn known(mut steps: Vec<Step>) -> Vec<Step> {
    for step in &mut steps {
        step.known = Arc::new(Does::of(step.did, &step.what).into());
    }
    steps
}

/// Commands, a minute after each other.
fn ran(commands: &[&str]) -> Vec<Step> {
    let one = |(number, what): (usize, &&str)| {
        let when = i64::try_from(number).unwrap() * 60;
        Step { failed: None, ..step(&format!("s{number}"), at(when), Did::Ran, what) }
    };
    known(commands.iter().enumerate().map(one).collect())
}

fn says(steps: &[Step], works: bool) -> Vec<String> {
    tell(steps, &[], works).into_iter().map(|moment| moment.says).collect()
}

fn of(commands: &[&str]) -> Vec<String> {
    says(&ran(commands), false)
}

/// The made-up day of the mockup, told by the rules and not by hand.
#[test]
fn a_day_is_told_in_a_few_lines() {
    let told = |key: &str| {
        let world = day::world();
        let job = world.job(key).unwrap();
        let mut steps = known(job.steps.clone());
        for step in steps.iter_mut().filter(|step| *step.deed() == Deed::Test) {
            // The tests stand behind a `tail`: only their words tell.
            step.tests = step.failed.replace(false).map(|failed| !failed);
        }
        says(&steps, job.works())
    };
    assert_eq!(
        told("pay"),
        [
            "Read 24 files and searched 7 times",
            "Wrote checkout.ts, checkout.test.ts and 3 more",
            "Ran the tests 6 times, the last run passed",
            "Tried to throw away your open changes",
            "Committed “Add the checkout page”",
            "Wrote cards.ts, cards.test.ts and flags.json",
            "Ran the tests 8 times, the last run passed",
            "Committed “Keep saved cards behind a flag”",
        ]
    );
    assert_eq!(
        told("rel"),
        [
            "Read 5 files and looked around",
            "Wrote package.json and CHANGELOG.md",
            "Committed “Release 2.4”",
            "Tried to overwrite main on the remote",
            "Pushed main the safer way",
            "Waited for the builds, looked 24 times",
            "Stopped builds and started them again",
            "Waited for the builds, looked 11 times",
            "Read what the build said",
            "Wrote test/net.test.ts and .github/workflows/release.yml",
            "Ran the tests twice, both passed",
            "Committed and pushed “A test no longer waits for the network”",
            "Waited for the builds, looked 9 times",
        ]
    );
    assert_eq!(
        told("queue"),
        [
            "Read 6 files and searched 5 times",
            "Wrote queue.ts, worker.ts and 2 more",
            "Ran the tests 7 times, the last run failed",
            "Removed src/redis.ts",
            "Committed “Move the queue to Postgres”",
        ]
    );
    assert_eq!(
        told("clean"),
        [
            "Looked at what takes space 9 times",
            "Tried to delete your home folder",
            "Removed .build-23, coverage and notes/old-plan.md",
        ]
    );
    assert_eq!(told("fast").last().unwrap(), "Measuring the page, 6 times so far");
    assert_eq!(told("stage").last().unwrap(), "Checking the plan, 5 times so far");
    assert_eq!(told("down")[2], "Looked at what takes space twice");
}

#[test]
fn only_the_last_failure_of_the_tests_is_a_warning() {
    let kinds = |ends: &[bool]| {
        let mut steps = ran(&["npm test", "git commit -m one", "npm test"]);
        steps[0].failed = Some(ends[0]);
        steps[2].failed = Some(ends[1]);
        tell(&steps, &[], false).iter().map(|moment| moment.kind).collect::<Vec<_>>()
    };
    assert_eq!(kinds(&[true, false]), [Kind::Quiet, Kind::Good, Kind::Quiet]);
    assert_eq!(kinds(&[false, true]), [Kind::Quiet, Kind::Good, Kind::Warn]);
}

#[test]
fn how_tests_ended_is_only_said_when_it_is_known() {
    let mut steps = ran(&["npm test 2>&1 | tail -5"]);
    // `tail` always ends well.
    steps[0].failed = Some(false);
    assert_eq!(tested(&steps[0]), None);
    assert_eq!(says(&steps, false), ["Ran the tests"]);
    steps[0].tests = Some(false);
    assert_eq!(says(&steps, false), ["Ran the tests, some failed"]);
    let mut steps = ran(&["cd shop && cargo test"]);
    steps[0].failed = Some(true);
    assert_eq!(tested(&steps[0]), Some(false));
    // What was stopped did not run.
    steps[0].stop = Some(Stopped::default());
    assert_eq!(tested(&steps[0]), None);
}

#[test]
fn a_look_or_two_belong_to_what_follows() {
    assert_eq!(of(&["git status", "ls", "npm run build"]), ["Built it"]);
    assert_eq!(of(&["git status", "ls", "pwd"]), ["Looked around, 3 commands"]);
    // What was looked at is not counted as tests.
    assert_eq!(of(&["npm test", "git status", "npm test"]), ["Ran the tests twice"]);
}

#[test]
fn a_long_pause_begins_another_line() {
    let mut steps = ran(&["npm test", "npm test"]);
    steps[1].at = at(3 * 3600);
    assert_eq!(says(&steps, false).len(), 2);
    // Waiting for builds is one long pause.
    let mut steps = ran(&["gh run view 7", "sleep 600; gh run view 7"]);
    steps[1].at = at(3 * 3600);
    assert_eq!(says(&steps, false), ["Waited for the builds, looked twice"]);
}

#[test]
fn a_stop_and_what_was_kept_have_lines_of_their_own() {
    let mut steps = ran(&["npm test", "git push --force origin main", "npm test", "rm -rf dist"]);
    let stop = |harm: &str, rule: &str| {
        let (harm, rule) = (harm.to_owned(), rule.to_owned());
        Some(Stopped { harm, rule, ..Stopped::default() })
    };
    steps[1].stop = stop("Overwrites commits on the remote.", "git/overwrite-remote");
    steps[3].back = Some(Back {
        copy: "one111".to_owned(),
        much: "3 files".to_owned(),
        files: Some(3),
        names: vec!["dist".to_owned()],
        undone: false,
        missing: String::new(),
    });
    assert_eq!(
        says(&steps, false),
        ["Ran the tests", "Tried to overwrite main on the remote", "Ran the tests", "Removed dist"]
    );
    // Any other reason is told by its own words.
    steps[1].stop = stop("Deletes the branch. It is not merged.", "git/other");
    assert_eq!(says(&steps, false)[1], "Tried to delete the branch");
    steps[1].stop = stop("", "");
    assert_eq!(says(&steps, false)[1], "Stopped at git push --force origin main");
}

#[test]
fn a_commit_is_told_by_its_first_line() {
    let is = |command: &str, line: &str| assert_eq!(of(&[command]), [line], "{command}");
    is("git commit -qm 'Add it'", "Committed “Add it”");
    is("git commit --message='Add it'", "Committed “Add it”");
    is("git commit -m \"Add it\n\nAnd more\"", "Committed “Add it”");
    is("git commit -m \"$(cat <<'EOF'\nAdd it\nEOF\n)\"", "Committed “Add it”");
    is("git commit --amend --no-edit", "Committed");
    is("git commit -m one && git push", "Committed and pushed “one”");
    let two = ["git commit -m one", "git commit -m two"];
    assert_eq!(of(&two), ["Committed twice, last “two”"]);
}

#[test]
fn a_command_that_no_rule_knows_is_told_by_itself() {
    assert_eq!(of(&["./deploy.sh staging"]), ["Ran ./deploy.sh staging"]);
    assert_eq!(of(&["echo latest > out"]).len(), 1);
    // The word alone makes no test.
    assert_eq!(of(&["npm run latest"]), ["Ran npm run latest"]);
    let long = "x".repeat(20_000);
    assert_eq!(of(&[&long]).len(), 1);
    assert!(tell(&[], &[], true).is_empty());
}

#[test]
fn what_was_said_stands_between_the_steps() {
    let steps = ran(&["npm test", "npm test"]);
    let talk = [(at(30), Talk::Asks("Keep them?".to_owned()))];
    let story = tell(&steps, &talk, false);
    let kinds: Vec<Kind> = story.iter().map(|moment| moment.kind).collect();
    assert_eq!(kinds, [Kind::Quiet, Kind::Asks, Kind::Quiet]);
    assert_eq!(story[1].words, "Keep them?");
    assert!(story[1].steps.is_empty());
}

/// A script with a few lines wrote a file. Its lines came onto the screen, and
/// the row below was gone.
#[test]
fn a_file_that_a_script_wrote_is_named_and_not_the_script() {
    let script = "set -eu\ncd ~/shop\nsed -i '' 's/2.3/2.4/' package.json";
    assert_eq!(of(&[script]), ["Wrote package.json"]);
    assert_eq!(says(&ran(&[script]), true), ["Writing package.json"]);
}
