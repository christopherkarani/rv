//! Splits what one session did into jobs: what the person asked for, and all
//! that came of it.
//!
//! An agent that tells rv nothing beside its calls gets one job for as long
//! as it goes on.

use jiff::Timestamp;

use super::story::{self, Deed, Talk};
use super::world::{Changed, Did, Job, Step, seconds};
use crate::look::{cut, plain, width};

/// An agent that says when it is done did nothing for so long: it is over.
const SILENT: i64 = 45 * 60;
/// The same while a command of its runs that has not ended.
const BUSY: i64 = 3 * 60 * 60;
/// And for one that never says so.
const RESTS: i64 = 10 * 60;
/// After so long it is another piece of work, also in the same session.
pub(super) const APART: i64 = 6 * 60 * 60;
/// Nobody answers a question any more that is older.
const FORGOTTEN: i64 = 12 * 60 * 60;
/// A call that is told so shortly after the answer came before it.
const LATE: i64 = 3;

/// One thing that happened in a session.
#[derive(Debug, Clone)]
pub(super) enum Item {
    Step(Box<Step>),
    /// A lent key was used: how a person calls it, then its own name and the
    /// host, and how many times.
    Key(String, (String, String), u32),
    /// A site was reached, and how many times.
    Site(String, u32),
    Ended {
        call: String,
        failed: Option<bool>,
        tests: Option<bool>,
    },
    Asked(String),
    Waits(String),
    Answered {
        words: String,
        busy: bool,
        failed: bool,
    },
}

/// What is the same for all jobs of a session.
#[derive(Debug, Clone)]
pub(super) struct Session {
    pub(super) key: String,
    pub(super) who: String,
    pub(super) place: String,
    pub(super) project: Option<std::path::PathBuf>,
    pub(super) in_box: bool,
    /// The box while it is open.
    pub(super) open_box: Option<String>,
    /// When its box ended.
    pub(super) closed: Option<Timestamp>,
    /// The oldest first, each with the id of its entry.
    pub(super) items: Vec<(Timestamp, String, Item)>,
}

struct Draft {
    job: Job,
    talk: Vec<(Timestamp, Talk)>,
    /// When it did something last.
    last: Timestamp,
    /// When it answered last.
    said: Option<Timestamp>,
    /// When it said that it is done.
    over: Option<Timestamp>,
    /// The person asked for it in words.
    is_asked: bool,
}

/// Counts one more of a thing, in the order they came first.
fn add_up<T: PartialEq>(all: &mut Vec<(T, u32)>, one: T, times: u32) {
    match all.iter_mut().find(|(known, _)| *known == one) {
        Some((_, count)) => *count = count.saturating_add(times),
        None => all.push((one, times)),
    }
}

/// The jobs of a session, the oldest first.
pub(super) fn split(of: &Session, now: Timestamp) -> Vec<Job> {
    let hears = of.items.iter().any(|(.., item)| {
        matches!(item, Item::Asked(_) | Item::Answered { .. } | Item::Ended { .. })
    });
    let mut all: Vec<Draft> = Vec::new();
    for (at, id, item) in &of.items {
        let at = *at;
        match item {
            Item::Asked(words) => asked(of, &mut all, at, id, words),
            Item::Step(step) => {
                let draft = open(of, &mut all, at, id);
                draft.goes_on(at);
                draft.job.steps.push((**step).clone());
            }
            Item::Key(name, used, times) => {
                let draft = open(of, &mut all, at, id);
                if !draft.job.keys.contains(name) {
                    draft.job.keys.push(name.clone());
                }
                if !used.0.is_empty() {
                    add_up(&mut draft.job.key_uses, used.clone(), *times);
                }
            }
            Item::Site(to, times) => {
                let draft = open(of, &mut all, at, id);
                add_up(&mut draft.job.sites, to.clone(), *times);
            }
            Item::Ended { call, failed, tests } => {
                let of_call = |step: &&mut Step| step.call.as_ref() == Some(call);
                for draft in all.iter_mut().rev().take(4) {
                    if let Some(step) = draft.job.steps.iter_mut().rev().find(of_call) {
                        (step.until, step.failed, step.tests) = (Some(at), *failed, *tests);
                        draft.goes_on(at);
                        break;
                    }
                }
            }
            Item::Waits(words) => {
                let draft = open(of, &mut all, at, id);
                draft.goes_on(at);
                draft.wait(at, spoken(words));
            }
            Item::Answered { words, busy, failed } => {
                answered(of, &mut all, (at, id), words, *busy, *failed);
            }
        }
    }
    let many = all.len();
    let ended = all.into_iter().enumerate();
    ended.map(|(at, draft)| draft.done(of, hears, at + 1 == many, now)).collect()
}

/// The person's words: more about the job, or another one.
fn asked(of: &Session, all: &mut Vec<Draft>, at: Timestamp, id: &str, words: &str) {
    let (words, is_relayed) = meant(words);
    let words = spoken(&words);
    if let Some(last) = all.last_mut() {
        let gap = seconds(last.last, at);
        let waits = last.job.waits.is_some_and(|since| seconds(since, at) < FORGOTTEN);
        let works = last.is_asked && last.over.is_none() && gap < SILENT;
        let is_bare = !last.is_asked && last.job.steps.is_empty() && last.over.is_none();
        if waits || works || last.is_asked && is_go_on(&words) && gap < APART {
            if !waits {
                last.talk
                    .push((at, if is_relayed { Talk::Told(words) } else { Talk::Said(words) }));
            }
            last.over = None;
            last.job.broke = false;
            last.goes_on(at);
            return;
        }
        if is_bare {
            (last.last, last.is_asked) = (at, true);
            (last.job.began, last.job.ask, last.job.more) = (at, title(&words), words);
            last.job.is_relayed = is_relayed;
            return;
        }
    }
    let mut draft = Draft::new(of, all.is_empty(), at, id);
    draft.is_asked = !words.is_empty();
    if draft.is_asked {
        (draft.job.ask, draft.job.more) = (title(&words), words);
        draft.job.is_relayed = is_relayed;
    }
    all.push(draft);
}

fn answered(
    of: &Session,
    all: &mut Vec<Draft>,
    (at, id): (Timestamp, &str),
    words: &str,
    busy: bool,
    failed: bool,
) {
    if words.trim().is_empty() && !failed {
        // The window was closed, or the person stopped it.
        if let Some(last) = all.last_mut().filter(|last| last.over.is_none()) {
            // What it asked last got no answer by that.
            last.last = last.last.max(at);
            last.over = Some(at);
        }
        return;
    }
    let draft = open(of, all, at, id);
    draft.goes_on(at);
    draft.job.broke = failed;
    draft.said = Some(at);
    words.trim().clone_into(&mut draft.job.answer);
    draft.job.says = spoken(words);
    if let Some(asks) = question(words).filter(|_| !failed) {
        draft.wait(at, asks);
    } else if !busy {
        draft.over = Some(at);
    }
}

/// The job that goes on at this time.
fn open<'a>(of: &Session, all: &'a mut Vec<Draft>, at: Timestamp, id: &str) -> &'a mut Draft {
    let near = all.pop_if(|last| seconds(last.last, at) < APART);
    let draft = near.unwrap_or_else(|| Draft::new(of, all.is_empty(), at, id));
    all.push_mut(draft)
}

impl Draft {
    fn new(of: &Session, is_first: bool, at: Timestamp, id: &str) -> Self {
        // A box that did nothing yet has a job already.
        let is_of_box = is_first && of.in_box;
        let job = Job {
            key: if is_of_box { of.key.clone() } else { format!("job {id}") },
            session: of.key.clone(),
            who: of.who.clone(),
            place: of.place.clone(),
            project: of.project.clone(),
            in_box: of.in_box,
            open_box: of.open_box.clone(),
            began: at,
            ended: None,
            last: at,
            ask: String::new(),
            more: String::new(),
            also: String::new(),
            is_relayed: false,
            says: String::new(),
            answer: String::new(),
            waits: None,
            asks: String::new(),
            is_open: false,
            broke: false,
            steps: Vec::new(),
            story: Vec::new(),
            files: Vec::new(),
            keys: Vec::new(),
            key_uses: Vec::new(),
            sites: Vec::new(),
            tests: None,
            commits: 0,
            pushes: 0,
        };
        Self { job, talk: Vec::new(), last: at, said: None, over: None, is_asked: false }
    }

    /// It did something, so whatever it waited for is there.
    fn goes_on(&mut self, at: Timestamp) {
        self.last = self.last.max(at);
        if self.job.waits.take().is_some()
            && let Some((_, talk)) = self.talk.last_mut()
            && let Talk::Asks(words) = talk
        {
            *talk = Talk::Answered(std::mem::take(words));
        }
        if self.over.is_some_and(|over| seconds(over, at) > LATE) {
            self.over = None;
        }
    }

    fn wait(&mut self, at: Timestamp, asks: String) {
        self.job.waits = Some(at);
        self.job.asks.clone_from(&asks);
        self.talk.push((at, Talk::Asks(asks)));
    }

    fn done(self, of: &Session, hears: bool, is_last: bool, now: Timestamp) -> Job {
        let Self { mut job, mut talk, last, said, over, .. } = self;
        let pending =
            job.steps.last().is_some_and(|step| step.did == Did::Ran && step.until.is_none());
        let rests = match (hears, pending) {
            (false, _) => RESTS,
            (true, false) => SILENT,
            (true, true) => BUSY,
        };
        let is_open = of.open_box.is_some() && !hears;
        job.ended = match (over, job.waits, of.closed) {
            (Some(over), ..) => Some(over),
            (None, Some(since), None) if is_last && seconds(since, now) < FORGOTTEN => None,
            (None, Some(since), _) => Some(since),
            (None, None, Some(closed)) if is_last => Some(closed),
            _ if is_last && (is_open || seconds(last, now) < rests) => None,
            _ => Some(last),
        };
        let asks = job.waits.is_some();
        if job.ended.is_some() {
            job.waits = None;
            job.is_open = asks && !job.asks.is_empty();
        }
        if job.is_open
            && let Some((_, last)) = talk.last_mut()
            && let Talk::Asks(words) = last
        {
            *last = Talk::Unanswered(std::mem::take(words));
        }
        // It asks in the middle of its work: what it said before that was the
        // answer to something else.
        let is_later = |step: &Step| said.is_some_and(|said| seconds(said, step.at) > LATE);
        if asks && job.steps.last().is_some_and(is_later) {
            job.answer.clear();
        }
        job.last = last;
        let mut results = job
            .steps
            .iter()
            .filter_map(|step| Some((story::tested(step)?, step.until.unwrap_or(step.at))));
        job.tests = results.next_back();
        let good = || job.steps.iter().filter(|step| !step.is_stop() && !step.has_failed());
        let is_push = |step: &&Step| {
            matches!(step.deed(), Deed::Push { .. } | Deed::Commit { is_pushed: true, .. })
        };
        (job.commits, job.pushes) = (
            good().filter(|step| matches!(step.deed(), Deed::Commit { .. })).count(),
            good().filter(is_push).count(),
        );
        job.files = changed(&job.steps);
        job.story = story::tell(&job.steps, &talk, job.ended.is_none() && job.waits.is_none());
        job.name_itself();
        job
    }
}

/// The files that the steps wrote, each once.
pub(super) fn changed(steps: &[Step]) -> Vec<Changed> {
    let mut files: Vec<Changed> = Vec::new();
    let good = steps.iter().filter(|step| !step.is_stop() && step.failed != Some(true));
    for one in good.flat_map(|step| &step.changes) {
        match files.iter_mut().find(|file| file.path == one.path) {
            Some(file) => {
                file.added += one.added;
                file.removed += one.removed;
            }
            None => files.push(one.clone()),
        }
    }
    files
}

/// What somebody wrote, on one line and without the signs of Markdown.
pub(super) fn spoken(text: &str) -> String {
    let mut out = String::new();
    let mut is_code = false;
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with("```") {
            is_code = !is_code;
            continue;
        }
        let line = if is_code { line } else { line.trim_start_matches(['#', '>']).trim_start() };
        let line =
            ["- ", "* ", "• "].iter().find_map(|sign| line.strip_prefix(sign)).unwrap_or(line);
        let is_rule = !line.is_empty() && line.chars().all(|c| "|-=:* ".contains(c));
        if line.is_empty() || is_rule {
            continue;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        out.push_str(&if is_code { line.to_owned() } else { without_signs(line) });
    }
    plain(&out)
}

/// `**Done**, see [the page](https://…)` as `Done, see the page`.
fn without_signs(line: &str) -> String {
    let line = line.replace("**", "").replace('`', "");
    let mut out = String::new();
    let mut rest = line.as_str();
    while let Some((before, after)) = rest.split_once('[') {
        let link = after.split_once("](").and_then(|(name, after)| {
            let (_, after) = after.split_once(')')?;
            (!name.contains('[')).then_some((name, after))
        });
        out.push_str(before);
        if let Some((name, after)) = link {
            out.push_str(name);
            rest = after;
        } else {
            out.push('[');
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

/// The sentences of a text, each with its end.
fn sentences(text: &str) -> Vec<&str> {
    let mut all = Vec::new();
    let mut from = 0;
    let ends = text.char_indices().filter(|(_, c)| ".?!".contains(*c)).map(|(at, _)| at + 1);
    for end in ends {
        let is_end = text.get(end..).is_none_or(|rest| rest.is_empty() || rest.starts_with(' '));
        if let Some(one) = text.get(from..end).filter(|_| is_end) {
            all.push(one.trim());
            from = end;
        }
    }
    all.extend(text.get(from..).map(str::trim).filter(|rest| !rest.is_empty()));
    all
}

/// The first sentence, without its point.
pub(super) fn first(text: &str) -> &str {
    let first = sentences(text).into_iter().next().unwrap_or(text);
    first.strip_suffix('.').filter(|first| !first.ends_with('.')).unwrap_or(first)
}

/// What a job is called: what the person asked, up to the first point.
fn title(words: &str) -> String {
    const LEAST: usize = 12;
    let first = first(words);
    // `Hi.` and `ok.` say nothing about it.
    let title = if width(first) < LEAST { words } else { first };
    cut(title.strip_suffix('.').unwrap_or(title), 300)
}

/// Whether these words only say that the agent may go on.
fn is_go_on(words: &str) -> bool {
    const YES: [&str; 24] = [
        "yes", "y", "yep", "yeah", "ok", "okay", "sure", "go", "continue", "proceed", "resume",
        "no", "nope", "thanks", "thank", "please", "do", "correct", "right", "perfect", "great",
        "good", "agreed", "retry",
    ];
    let words: Vec<String> = words
        .split_whitespace()
        .map(|word| word.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase())
        .filter(|word| !word.is_empty())
        .collect();
    let Some(first) = words.first() else { return true };
    let is_number = first.chars().all(|c| c.is_ascii_digit()) || first.chars().count() == 1;
    words.len() <= 5 && (YES.contains(&first.as_str()) || is_number && words.len() == 1)
}

/// The person's words out of what an agent was told. Another agent puts its
/// own around them, for the program that carries them, and then it is the one
/// who asked.
fn meant(words: &str) -> (String, bool) {
    const NOTES: [&str; 2] = ["system-reminder", "system-note"];
    const CARRIES: [&str; 6] =
        ["relay", "coordinator-relay", "wake", "note", "cited", "cross-session-message"];
    /// What it is about, the best first.
    const SAYS: [&str; 3] = ["cited", "note", "message"];
    let mut rest = words.to_owned();
    for note in NOTES {
        while let Some(part) = inside(&rest, note) {
            rest.replace_range(part.whole, " ");
        }
    }
    let rest = rest.trim();
    let is_relayed = CARRIES.iter().any(|name| is_tag(rest, name));
    if !is_relayed {
        return (rest.to_owned(), false);
    }
    let all = |name: &str| {
        let mut left = rest;
        let mut found: Vec<&str> = Vec::new();
        while let Some(part) = inside(left, name) {
            found.extend(left.get(part.says).map(str::trim).filter(|says| !says.is_empty()));
            left = left.get(part.whole.end..).unwrap_or_default();
        }
        found.join("\n\n")
    };
    let says = SAYS.iter().map(|name| all(name)).find(|says| !says.is_empty());
    (without_tags(&says.unwrap_or_else(|| rest.to_owned())), true)
}

/// `<note>` or `<note from="…">`, right at the start.
fn is_tag(text: &str, name: &str) -> bool {
    let rest = text.strip_prefix('<').and_then(|text| text.strip_prefix(name));
    rest.is_some_and(|rest| rest.starts_with(['>', ' ', '\n']))
}

/// Where `<name …>…</name>` stands in a text, and what is inside of it.
struct Part {
    whole: std::ops::Range<usize>,
    says: std::ops::Range<usize>,
}

/// The first of them. One that nobody closed goes to the end.
fn inside(text: &str, name: &str) -> Option<Part> {
    let mut signs = text.match_indices('<').map(|(at, _)| at);
    let start = signs.find(|at| text.get(*at..).is_some_and(|text| is_tag(text, name)))?;
    let from = start + text.get(start..)?.find('>')? + 1;
    let close = format!("</{name}>");
    let (to, end) = match text.get(from..)?.find(&close) {
        Some(at) => (from + at, from + at + close.len()),
        None => (text.len(), text.len()),
    };
    Some(Part { whole: start..end, says: from..to })
}

/// Tags that are left in it carry nothing for a person.
fn without_tags(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some((before, after)) = rest.split_once('<') {
        out.push_str(before);
        let is_tag = after.starts_with(|c: char| c == '/' || c.is_ascii_alphabetic());
        match after.split_once('>').filter(|_| is_tag) {
            Some((_, after)) => rest = after,
            None => {
                out.push('<');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out.trim().to_owned()
}

/// The last thing that an answer in Markdown says: its last paragraph, or the
/// last point of a list.
fn last_part(answer: &str) -> &str {
    let answer = answer.trim_end();
    let mut from = answer.len();
    for line in answer.split_inclusive('\n').rev() {
        let text = line.trim();
        if text.is_empty() || text.starts_with('#') {
            break;
        }
        from -= line.len();
        let sign = text.split(' ').next().unwrap_or_default();
        let digits = sign.strip_suffix(['.', ')']).unwrap_or_default();
        let is_number = !digits.is_empty() && digits.bytes().all(|c| c.is_ascii_digit());
        if is_number || matches!(sign, "-" | "*" | "•" | "+") {
            break;
        }
    }
    answer.get(from..).unwrap_or(answer)
}

/// The answer without the question at its end. The question lost the signs of
/// Markdown, so only its letters are compared.
pub(super) fn before<'a>(answer: &'a str, asks: &str) -> &'a str {
    let is_letter = |c: &char| c.is_alphanumeric();
    let mut asked = asks.chars().rev().filter(is_letter);
    let mut letters = answer.char_indices().rev().filter(|(_, c)| is_letter(c));
    let mut from = answer.len();
    for letter in asked.by_ref() {
        match letters.next() {
            Some((at, found)) if found == letter => from = at,
            _ => return answer,
        }
    }
    let start = answer.get(..from).unwrap_or(answer);
    // The sign of a list, or of bold words, goes with it.
    let line = start.rfind('\n').map_or(0, |at| at + 1);
    let is_bare = start.get(line..).is_some_and(|line| !line.contains(char::is_alphabetic));
    let start = if is_bare { start.get(..line).unwrap_or(start) } else { start };
    start.trim_end_matches(['*', '_', '`', '"', '“', '(', '[', ' ', '\n'])
}

/// What an answer asks at its end, when the agent can't go on without it. An
/// offer to do more is none.
fn question(answer: &str) -> Option<String> {
    const OFFERS: [&str; 14] = [
        "want me to",
        "do you want me to",
        "would you like",
        "shall i",
        "should i also",
        "do you want to",
        "anything else",
        "is there anything",
        "need anything",
        "want to",
        "ready to",
        "sound good",
        "does that",
        "how does",
    ];
    let words = spoken(last_part(answer));
    // Without the number of the point that it is.
    let is_number = |sign: &str| {
        let digits = sign.strip_suffix(['.', ')']).unwrap_or_default();
        !digits.is_empty() && digits.bytes().all(|c| c.is_ascii_digit())
    };
    let words = match words.split_once(' ') {
        Some((sign, rest)) if is_number(sign) => rest,
        _ => &words,
    };
    let all = sentences(words);
    let last = all.last().filter(|last| last.ends_with('?'))?;
    let low = last.to_lowercase();
    if OFFERS.iter().any(|offer| low.contains(offer)) {
        return None;
    }
    let before = all.len().checked_sub(2).and_then(|at| all.get(at));
    let before = before.filter(|before| width(before) + width(last) < 200);
    Some(before.map_or_else(|| (*last).to_owned(), |before| format!("{before} {last}")))
}

#[cfg(test)]
mod tests;
