//! Log: every job by day, and under each only what rv stopped or kept. Or, for
//! somebody who looks for something, what it is in.

use super::SMALL;
use super::boxes::{can_come_back, mark};
use super::draw::{heading, lines_of};
use super::list::{Block, What};
use super::state::{Act, Bound, Only, Tab, Term};
use super::world::{Did, Job, Step};
use crate::look::{self, Line, Mark, clock, count, cut, day, pad, width};

pub(super) fn draw(term: &mut Term, out: &mut Vec<Line>) -> (Vec<Bound>, usize) {
    let words = words_of(term);
    let mut jobs: Vec<&Job> = term.world.jobs.iter().collect();
    jobs.sort_by_key(|job| std::cmp::Reverse(job.began));
    if term.find.is_none() {
        jobs.retain(|job| match term.only {
            Only::All => true,
            Only::Stops => job.stops().next().is_some(),
            Only::Back => job.steps.iter().any(|step| step.back.is_some()),
        });
    }
    let (blocks, found) = blocks(term, &jobs, &words);
    out.extend([Line::new(), top(term, found, !words.is_empty()), Line::new()]);
    let below = term.list(&blocks, None, out);
    (keys(term), below)
}

/// What is looked for, or which jobs are shown.
fn top(term: &Term, found: usize, is_looking: bool) -> Line {
    let w = term.columns.saturating_sub(2);
    let is_small = term.columns < SMALL;
    if let Some(find) = &term.find {
        let line = Line::new().plain(" ").blue("/").plain(" ").plain(find).plain("_");
        let says = if is_looking {
            count(found, "job", "jobs")
        } else if is_small {
            String::new()
        } else {
            "what you asked, a command, a file".to_owned()
        };
        return line.beside(Line::new().grey(&says), w + 1);
    }
    Only::EVERY.iter().fold(Line::new().plain(" "), |line, only| {
        let name = match only {
            Only::All => "All".to_owned(),
            Only::Stops => format!("{} Stopped", Mark::Stopped.sign()),
            Only::Back if is_small => format!("{} Back", Mark::Kept.sign()),
            Only::Back => format!("{} Can come back", Mark::Kept.sign()),
        };
        let line = if *only == term.only {
            line.pill(None, &name)
        } else {
            line.plain(" ").grey(&name).plain(" ")
        };
        if is_small { line } else { line.plain(" ") }
    })
}

fn blocks(term: &Term, jobs: &[&Job], words: &[String]) -> (Vec<Block>, usize) {
    let w = term.list_width(false);
    let is_small = term.columns < SMALL;
    let of_day = |job: &Job| day(job.began, term.world.now);
    let mut blocks = Vec::new();
    let (mut today, mut found) = (String::new(), 0);
    for job in jobs {
        let hit = (!words.is_empty()).then(|| Hit::of(job, words));
        if hit.as_ref().is_some_and(Hit::is_none) {
            continue;
        }
        found += 1;
        let its = of_day(job);
        if its != today {
            if !today.is_empty() {
                blocks.push(Block::plain(Line::new()));
            }
            let all = || jobs.iter().filter(|job| of_day(job) == its);
            let right = if hit.is_some() { Line::new() } else { sums(all(), is_small) };
            blocks.push(Block::plain(heading(&its, right, w)));
            today = its;
        }
        let (who, place) = whose(term, job);
        let right = if is_small {
            Line::new()
        } else {
            highlighted(Line::new().grey(&who), &place, words, true)
        };
        let name = cut(&job.ask, w.saturating_sub(9 + right.width()));
        let line = Line::new().grey(&clock(job.began)).plain(" ").then(mark(term, job)).plain(" ");
        let line =
            if hit.is_some() { highlighted(line, &name, words, false) } else { line.bold(&name) };
        let what = What::Job(job.key.clone());
        blocks.push(Block::new(job.key.clone(), what, vec![line.beside(right, w)]));
        blocks.extend(match hit {
            Some(hit) => hit.lines(job, words, w),
            None => loud(term, job, w),
        });
    }
    if found == 0 {
        let says = if words.is_empty() {
            "Nothing yet.".to_owned()
        } else {
            format!("Nothing matches “{}”.", words.join(" "))
        };
        blocks.push(Block::plain(Line::new().grey(&says)));
    }
    (blocks, found)
}

/// `8 jobs · 3 stopped · 312 files can come back`
fn sums<'a>(jobs: impl Iterator<Item = &'a &'a Job>, is_small: bool) -> Line {
    let (mut many, mut stops, mut backs) = (0, 0, Vec::new());
    for job in jobs {
        many += 1;
        stops += job.stops().count();
        backs.extend(job.steps.iter().filter(|step| step.can_come_back()));
    }
    let mut line = Line::new().grey(&count(many, "job", "jobs"));
    if stops > 0 {
        line = line.grey(" · ").red(&format!("{} stopped", stops));
    }
    if !backs.is_empty() && !is_small {
        line = line.grey(" · ").blue(&can_come_back(&backs));
    }
    line
}

/// `Claude    ` and `~/shop  `, as wide as the widest of them.
fn whose(term: &Term, job: &Job) -> (String, String) {
    let widest = |of: fn(&Job) -> &str| {
        term.world.jobs.iter().map(|job| width(of(job)) + 1).max().unwrap_or(0)
    };
    let who = widest(|job| &job.who).clamp(10, 12);
    let place = widest(|job| &job.place).clamp(8, 16);
    (pad(&job.who, who), pad(&super::brief::tail(&job.place, place - 1), place))
}

/// What rv stopped or kept in a job, a line for each.
fn loud(term: &Term, job: &Job, w: usize) -> Vec<Block> {
    let is_small = term.columns < SMALL;
    let mut all: Vec<(&Step, usize)> = Vec::new();
    let is_wanted = |step: &&Step| match term.only {
        Only::All => step.is_stop() || step.back.is_some(),
        Only::Stops => step.is_stop(),
        Only::Back => step.back.is_some(),
    };
    for step in job.steps.iter().filter(is_wanted) {
        match all.last_mut() {
            // Tried once more.
            Some((last, many))
                if step.is_stop() && last.is_stop() && last.part() == step.part() =>
            {
                *many += 1;
            }
            _ => all.push((step, 1)),
        }
    }
    let one = |(step, many): (&Step, usize)| {
        let line = Line::new().plain("        ");
        let (line, right) = if step.is_stop() {
            let again = if many > 1 { format!(" ×{many}") } else { String::new() };
            let room = w.saturating_sub(if is_small { 10 } else { 20 } + again.len());
            let line =
                line.mark(Mark::Stopped).plain(" ").plain(&cut(&look::plain(step.part()), room));
            (line.grey(&again), Line::new().red("stopped"))
        } else {
            let back = step.back.as_ref();
            let thing = if step.did == Did::Home {
                "what its box changed".to_owned()
            } else {
                back.map(|back| back.thing()).unwrap_or_default()
            };
            let (line, right) = if step.is_undone() {
                (line.grey_mark(Mark::Kept), Line::new().grey("put back"))
            } else {
                let much = back.map_or("", |back| &back.much);
                (line.mark(Mark::Kept), Line::new().blue(much))
            };
            let room = w.saturating_sub(11 + if is_small { 0 } else { right.width() });
            (line.plain(" ").plain(&cut(&thing, room)), right)
        };
        let right = if is_small { Line::new() } else { right };
        Block::new(step.id.clone(), of(job, step), vec![line.beside(right, w)])
    };
    all.into_iter().map(one).collect()
}

fn of(job: &Job, step: &Step) -> What {
    What::Step(job.key.clone(), step.id.clone(), None)
}

/// Where in a job the words are.
struct Hit<'a> {
    in_words: bool,
    steps: Vec<&'a Step>,
    files: Vec<&'a super::world::Changed>,
}

impl<'a> Hit<'a> {
    fn of(job: &'a Job, words: &[String]) -> Self {
        let has = |text: &str| {
            let text = text.to_lowercase();
            words.iter().all(|word| text.contains(word))
        };
        let whose = format!("{} {}", job.who, job.place);
        let asks = if job.more.is_empty() { &job.ask } else { &job.more };
        let is_whose = has(&whose);
        let steps = job.own().filter(|step| !is_whose && has(&format!("{} {whose}", step.what)));
        Self {
            in_words: has(&format!("{asks} {} {} {whose}", job.says, job.asks)),
            steps: steps.collect(),
            files: job.files.iter().filter(|file| has(&file.path)).collect(),
        }
    }

    const fn is_none(&self) -> bool {
        !self.in_words && self.steps.is_empty() && self.files.is_empty()
    }

    /// The first two files, the first two commands, and how many more.
    fn lines(&self, job: &Job, words: &[String], w: usize) -> Vec<Block> {
        let ahead = || Line::new().plain("        ");
        let mut blocks = Vec::new();
        for file in self.files.iter().take(2) {
            let line = highlighted(ahead().plain("  "), &file.path, words, false);
            let line = line.plain("  ").then(lines_of(file.added, file.removed));
            blocks.push(Block::plain(line));
        }
        let mut each: Vec<&Step> = Vec::new();
        for step in &self.steps {
            let is_known = each.iter().any(|one| one.is_like(step))
                || self.files.iter().any(|file| file.path == step.what);
            if !is_known {
                each.push(step);
            }
        }
        for step in each.iter().take(2) {
            let mark = if step.is_stop() {
                Mark::Stopped
            } else if step.can_come_back() {
                Mark::Kept
            } else {
                Mark::Nothing
            };
            let text = near(&look::plain(&step.what), words, w.saturating_sub(10));
            let line = highlighted(ahead().mark(mark).plain(" "), &text, words, true);
            blocks.push(Block::new(step.id.clone(), of(job, step), vec![line]));
        }
        let more = self.steps.len() - each.len().min(2).min(self.steps.len());
        if more > 0 && !each.is_empty() {
            let says = format!("and {}", count(more, "more command", "more commands"));
            blocks.push(Block::plain(ahead().plain("  ").grey(&says)));
        }
        blocks
    }
}

/// The text around what was looked for, when it would be cut off.
fn near(text: &str, words: &[String], w: usize) -> String {
    let low = text.to_lowercase();
    let first = words.iter().filter_map(|word| low.find(word.as_str())).min();
    let Some(at) = first.filter(|at| *at > w.saturating_sub(12) && low.len() == text.len()) else {
        return cut(text, w);
    };
    // From a word that begins a little before it.
    let before = text.get(..text.floor_char_boundary(at.saturating_sub(7))).unwrap_or("");
    let start = before.rfind(' ').map_or(0, |space| space + 1);
    cut(&format!("… {}", text.get(start..).unwrap_or(text)), w)
}

fn words_of(term: &Term) -> Vec<String> {
    let find = term.find.as_deref().unwrap_or_default();
    find.to_lowercase().split_whitespace().map(str::to_owned).collect()
}

/// The text with what was looked for in it marked.
fn highlighted(line: Line, text: &str, words: &[String], is_grey: bool) -> Line {
    let put = |line: Line, text: &str| if is_grey { line.grey(text) } else { line.plain(text) };
    let lower = text.to_lowercase();
    // Where a letter changes its length with its case, the places would not fit.
    if words.is_empty() || lower.len() != text.len() {
        return put(line, text);
    }
    let (mut line, mut from) = (line, 0);
    while let Some((at, many)) = words
        .iter()
        .filter_map(|word| Some((lower.get(from..)?.find(word.as_str())? + from, word.len())))
        .min_by_key(|(at, many)| (*at, std::cmp::Reverse(*many)))
    {
        line = put(line, text.get(from..at).unwrap_or(""));
        line = line.found(text.get(at..at + many).unwrap_or(""));
        from = at + many;
    }
    put(line, text.get(from..).unwrap_or(""))
}

fn keys(term: &Term) -> Vec<Bound> {
    let mut keys = vec![("↑↓", "move".to_owned(), Act::Arrows)];
    if term.me.is_some() {
        keys.push(("⏎", "open".to_owned(), Act::Enter));
    }
    if term.find.is_some() {
        keys.push(("esc", "clear".to_owned(), Act::Clear));
        return keys;
    }
    if let Some((_, what)) = &term.me
        && let Some(job) = term.world.job(what.job())
    {
        match what.step().and_then(|id| job.step(id)) {
            Some(step) => {
                keys.extend(Term::undo_key(job, &[step], true));
                keys.extend(Term::copy_key(step));
            }
            None => keys.extend(Term::undo_key(job, &job.backs(), false)),
        }
    }
    keys.push(("←→", "filter".to_owned(), Act::Arrows));
    keys.push(("/", "find".to_owned(), Act::Find));
    keys.push(("⇥", "now".to_owned(), Act::Go(Tab::Now)));
    keys.push(("?", "keys".to_owned(), Act::Help));
    keys
}
