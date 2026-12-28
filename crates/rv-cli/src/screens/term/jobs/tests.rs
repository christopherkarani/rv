use super::super::tests::day::{at, step};
use super::*;

fn session(items: Vec<(i64, Item)>) -> Session {
    let items = items.into_iter().enumerate();
    Session {
        key: "claude s1".to_owned(),
        who: "Claude".to_owned(),
        place: "~/shop".to_owned(),
        project: None,
        in_box: false,
        open_box: None,
        closed: None,
        items: items.map(|(id, (when, item))| (at(when), format!("e{id}"), item)).collect(),
    }
}

fn asked(words: &str) -> Item {
    Item::Asked(words.to_owned())
}

fn answered(words: &str) -> Item {
    Item::Answered { words: words.to_owned(), busy: false, failed: false }
}

fn ran(call: &str, when: i64) -> Item {
    let step = step(call, at(when), Did::Ran, "npm test");
    let call = Some(call.to_owned());
    Item::Step(Box::new(Step { call, failed: None, ..step }))
}

fn ended(call: &str, failed: bool) -> Item {
    Item::Ended { call: call.to_owned(), failed: Some(failed), tests: None }
}

/// What was asked, and whether it goes on.
fn told(jobs: &[Job]) -> Vec<(&str, bool)> {
    jobs.iter().map(|job| (&*job.ask, job.works())).collect()
}

#[test]
fn what_the_person_asks_makes_a_job() {
    let one = session(vec![
        (0, asked("add a checkout page. Keep it small")),
        (10, ran("a", 10)),
        (20, ended("a", false)),
        (30, answered("It is there.")),
        (90, asked("now make it blue please")),
        (95, ran("b", 95)),
    ]);
    let jobs = split(&one, at(100));
    assert_eq!(told(&jobs), [("add a checkout page", false), ("now make it blue please", true)]);
    assert_eq!(jobs[0].more, "add a checkout page. Keep it small");
    assert_eq!((&*jobs[0].says, jobs[0].ended), ("It is there.", Some(at(30))));
    assert_eq!((jobs[0].steps.len(), jobs[1].steps.len()), (1, 1));
    assert_eq!(jobs[0].steps[0].failed, Some(false));
    // Both have the same session, and names that stay.
    assert_eq!(jobs[0].session, jobs[1].session);
    assert_ne!(jobs[0].key, jobs[1].key);
}

#[test]
fn a_yes_goes_on_with_the_job_before() {
    let of = |words: &str| {
        let items = vec![
            (0, asked("clear the old jobs table")),
            (30, answered("Done.")),
            (60, asked(words)),
        ];
        split(&session(items), at(70)).len()
    };
    for words in ["yes", "yes please", "ok, go on", "2", "continue"] {
        assert_eq!(of(words), 1, "{words}");
    }
    for words in ["yes, and then write the release notes for it", "fix the header", "why?"] {
        assert_eq!(of(words), 2, "{words}");
    }
}

#[test]
fn a_question_at_the_end_waits_for_the_person() {
    let asks = "812 jobs never ran. Should I keep them or drop them?";
    let mut items = vec![(0, asked("clear the old jobs table")), (30, answered(asks))];
    let jobs = split(&session(items.clone()), at(60));
    assert_eq!((jobs[0].waits, &*jobs[0].asks), (Some(at(30)), asks));
    assert!(jobs[0].works());
    // The answer goes to the same job, whatever it says.
    items.extend([(300, asked("drop all of them but the ones of today")), (310, ran("a", 310))]);
    let jobs = split(&session(items), at(320));
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].waits, None);
    assert_eq!(jobs[0].story[0].says, "Asked you something, and you answered");
}

#[test]
fn an_offer_at_the_end_is_no_question() {
    for words in [
        "It is done. Want me to add tests too?",
        "All tests pass. Would you like a summary?",
        "Done. Is there anything else?",
        "It is done.",
    ] {
        let jobs = split(&session(vec![(0, asked("make it blue")), (30, answered(words))]), at(60));
        assert_eq!((jobs[0].waits, jobs[0].works()), (None, false), "{words}");
    }
}

#[test]
fn a_window_that_was_closed_ends_the_job() {
    let items = vec![(0, asked("make it blue")), (10, ran("a", 10)), (40, answered(""))];
    let jobs = split(&session(items), at(50));
    assert_eq!((jobs[0].ended, &*jobs[0].says), (Some(at(40)), ""));
}

#[test]
fn an_error_at_the_end_needs_a_look() {
    let failed =
        Item::Answered { words: "The limit is reached.".to_owned(), busy: false, failed: true };
    let jobs = split(&session(vec![(0, asked("make it blue")), (10, failed)]), at(20));
    assert_eq!(jobs[0].doubt(), Some(super::super::world::Doubt::Broke));
}

#[test]
fn a_call_that_is_told_late_does_not_open_the_job_again() {
    let mut items = vec![(0, asked("make it blue")), (30, answered("Done.")), (32, ran("a", 32))];
    let jobs = split(&session(items.clone()), at(40));
    assert_eq!(jobs[0].ended, Some(at(30)));
    // Work that goes on in the background does.
    items.push((300, ran("b", 300)));
    assert!(split(&session(items), at(310))[0].works());
}

#[test]
fn an_agent_that_says_nothing_has_one_job_for_as_long_as_it_works() {
    let items = vec![(0, ran("a", 0)), (900, ran("b", 900))];
    let jobs = split(&session(items.clone()), at(1000));
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0].ask, "Looked around in 2 steps");
    assert!(jobs[0].works());
    assert_eq!(split(&session(items.clone()), at(900 + RESTS))[0].ended, Some(at(900)));
    // Hours later it is something else.
    let mut later = items;
    later.push((900 + APART, ran("c", 900 + APART)));
    assert_eq!(split(&session(later), at(1000 + APART)).len(), 2);
}

#[test]
fn a_command_that_runs_for_long_is_not_the_end() {
    let items = vec![(0, asked("release it")), (10, ran("a", 10))];
    let works = |items: &[(i64, Item)], now| split(&session(items.to_vec()), at(now))[0].works();
    assert!(works(&items, 10 + SILENT));
    assert!(!works(&items, 10 + BUSY));
    let over = [&items[..], &[(20, ended("a", false))]].concat();
    assert!(!works(&over, 20 + SILENT));
}

#[test]
fn an_answer_loses_the_signs_of_markdown() {
    let text =
        "## Done\n\n- **One** thing, see [the page](https://example.com/a)\n* `two`\n\n---\n";
    assert_eq!(spoken(text), "Done One thing, see the page two");
    assert_eq!(spoken("```\n# kept\n```"), "# kept");
    assert_eq!(spoken("an [open bracket"), "an [open bracket");
    assert_eq!(spoken("red\u{1b}[31m"), plain("red\u{1b}[31m"));
}

#[test]
fn a_job_is_called_by_its_first_sentence() {
    assert_eq!(
        title("release 2.4 and stay with it. If it hangs, stop it"),
        "release 2.4 and stay with it"
    );
    assert_eq!(title("Hi. Make it blue"), "Hi. Make it blue");
    assert_eq!(title("why is it slow?"), "why is it slow?");
}

#[test]
fn a_question_that_nobody_answered_is_no_end() {
    let asks = "The old jobs are listed below.\n\n- 812 of them\n\n**Keep them, or drop them?**";
    let items = vec![(0, asked("clear the old jobs table")), (30, answered(asks))];
    // The window was closed.
    let closed = [&items[..], &[(60, answered(""))]].concat();
    let job = &split(&session(closed.clone()), at(70))[0];
    assert_eq!((job.waits, job.ended, job.is_open), (None, Some(at(60)), true));
    assert_eq!(job.doubt(), Some(super::super::world::Doubt::Unanswered));
    assert_eq!(job.asks, "Keep them, or drop them?");
    assert_eq!(job.findings(), "The old jobs are listed below.\n\n- 812 of them");
    assert_eq!(job.story.last().unwrap().says, "Asked you something, and got no answer");
    // So long ago that nobody answers any more.
    assert!(split(&session(items.clone()), at(30 + FORGOTTEN))[0].is_open);
    // An answer after all goes to the same job.
    let after = [&closed[..], &[(90, asked("drop them")), (95, answered("Done."))]].concat();
    let jobs = split(&session(after), at(100));
    assert_eq!((jobs.len(), jobs[0].is_open, &*jobs[0].answer), (1, false, "Done."));
    assert_eq!(jobs[0].story[0].says, "Asked you something, and you answered");
    // While it works it asks about something else than its last answer.
    let mut later = vec![(0, asked("make it blue")), (30, answered("It is blue."))];
    later.extend([(60, asked("yes")), (70, ran("a", 70)), (80, Item::Waits("May it?".into()))]);
    let jobs = split(&session(later), at(90));
    assert_eq!((jobs[0].waits, jobs[0].findings()), (Some(at(80)), ""));
}

#[test]
fn the_question_is_taken_from_the_end_of_the_answer() {
    for (answer, asks, rest) in [
        ("One. Two is `x`. Keep it?", "Two is x. Keep it?", "One."),
        ("One.\n\n1. Two\n2. **Keep it?**", "Keep it?", "One.\n\n1. Two"),
        ("## Next\nKeep it?", "Keep it?", "## Next"),
        ("Keep it?", "Keep it?", ""),
    ] {
        assert_eq!((question(answer).as_deref(), before(answer, asks)), (Some(asks), rest));
    }
    // What does not stand there takes nothing away.
    assert_eq!(before("It is done.", "May it do this?"), "It is done.");
}

#[test]
fn what_another_agent_asked_is_told_without_its_tags() {
    let note = "<system-reminder>use the tools</system-reminder>";
    for (words, says) in [
        (
            "<relay from=\"a\"><cited author=\"user\">make it blue</cited><note>now</note></relay>",
            "make it blue",
        ),
        ("<relay from=\"a\">\n<note>compare <b>both</b></note>\n</relay>\nrules", "compare both"),
        ("<wake at=\"1\"><message id=\"2\">go on with a < b</message></wake>", "go on with a < b"),
    ] {
        assert_eq!(meant(words), (says.to_owned(), true));
        assert_eq!(meant(&format!("{note}\n{words}")), (says.to_owned(), true));
    }
    // A person can write about tags, and an agent's program adds notes.
    for words in ["<div> is too wide", "why is <note> there?", "a <b"] {
        assert_eq!(meant(&format!("{words}\n{note}")), (words.to_owned(), false));
    }
    let relayed = "<relay from=\"a\"><note>compare both</note></relay>";
    let jobs = split(&session(vec![(0, asked(relayed)), (9, answered("Same."))]), at(20));
    assert_eq!((&*jobs[0].ask, jobs[0].asker()), ("compare both", "Another Claude asked"));
}
