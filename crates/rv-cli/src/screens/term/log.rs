//! Log: one line for each thing worth knowing, and the quiet steps between
//! two of them as one line for each agent, in words.

use std::collections::HashMap;

use jiff::Timestamp;

use super::draw::{heading, mark, side_by_side};
use super::state::{Act, Bound, Only, Tab, Term};
use super::world::{Did, Run, Step, files};
use super::{SMALL, SUMMARY, details};
use crate::look::{Line, Mark, clock, count, cut, lower, width};

/// Where the list stands, so that it does not move when lines come.
#[derive(Debug, Default)]
pub(super) struct Scroll {
    /// How many lines are above the window.
    pub(super) from: usize,
    /// How far down in it the picked line is.
    y: usize,
    last: Option<String>,
}

/// One line of the log.
#[derive(Debug, Clone)]
pub(super) struct Row {
    pub(super) key: String,
    pub(super) at: Timestamp,
    /// Which agent, by its place in the world.
    pub(super) run: usize,
    pub(super) what: What,
    part: String,
}

#[derive(Debug, Clone)]
pub(super) enum What {
    /// A step, by its place in the run, and how many times in a row.
    Step(usize, usize),
    Quiet(Group),
}

/// Quiet steps of one agent.
#[derive(Debug, Clone, Default)]
pub(super) struct Group {
    pub(super) many: usize,
    /// Each once, the newest first, and how many times.
    pub(super) items: Vec<(Did, String, usize)>,
    /// The step that came last.
    pub(super) newest: usize,
    /// Nothing loud came after it.
    pub(super) is_top: bool,
}

impl Row {
    pub(super) const fn step(&self) -> Option<usize> {
        match self.what {
            What::Step(at, _) => Some(at),
            What::Quiet(_) => None,
        }
    }

    fn loud<'a>(&self, term: &'a Term) -> Option<&'a Step> {
        let step = term.world.runs.get(self.run)?.steps.get(self.step()?)?;
        (step.is_loud() || step.did == Did::Home).then_some(step)
    }
}

/// The lines as they are chosen now, the newest first.
pub(super) fn rows(term: &Term) -> Vec<Row> {
    let world = &term.world;
    let runs = world.runs.iter().enumerate();
    let mut all: Vec<(usize, usize, &Run, &Step)> = runs
        .flat_map(|(at, run)| run.steps.iter().enumerate().map(move |(n, step)| (at, n, run, step)))
        .collect();
    all.sort_by_key(|(at, number, _, step)| std::cmp::Reverse((step.at, *at, *number)));
    let row = |at: usize, number: usize, times: usize, step: &Step| Row {
        key: step.id.clone(),
        at: step.at,
        run: at,
        what: What::Step(number, times),
        part: world.part(step.at),
    };
    let words = words_of(term);
    if !words.is_empty() {
        let mut out: Vec<Row> = Vec::new();
        for (at, number, run, step) in all {
            if !fits(run, step, &words) {
                continue;
            }
            // The same thing again is one line.
            if let Some(Row { what: What::Step(last, times), run: last_run, .. }) = out.last_mut()
                && *last_run == at
                && !step.is_loud()
                && run.steps.get(*last).is_some_and(|last| {
                    !last.is_loud() && (last.did, last.brief()) == (step.did, step.brief())
                })
            {
                *times += 1;
                continue;
            }
            out.push(row(at, number, 1, step));
        }
        return out;
    }
    if term.only != Only::All {
        let is_wanted = |step: &Step| match term.only {
            Only::All => true,
            Only::Stops => step.is_stop(),
            Only::Back => step.back.is_some(),
            Only::Keys => step.did == Did::Used,
        };
        let wanted = all.into_iter().filter(|(.., step)| is_wanted(step));
        return wanted.map(|(at, number, _, step)| row(at, number, 1, step)).collect();
    }

    let mut out: Vec<Row> = Vec::new();
    // Where the open group of an agent is.
    let mut open: HashMap<usize, usize> = HashMap::new();
    let mut is_top = true;
    let mut part = String::new();
    for (at, number, _, step) in all {
        let now = world.part(step.at);
        if now != part {
            open.clear();
            part.clone_from(&now);
        }
        if step.is_loud() || step.did == Did::Home {
            out.push(row(at, number, 1, step));
            open.clear();
            is_top = false;
            continue;
        }
        let place = *open.entry(at).or_insert_with(|| {
            let group = Group { newest: number, is_top, ..Group::default() };
            out.push(Row { what: What::Quiet(group), ..row(at, number, 1, step) });
            out.len() - 1
        });
        let Some(Row { what: What::Quiet(group), key, at: since, .. }) = out.get_mut(place) else {
            continue;
        };
        group.many += 1;
        let items = &mut group.items;
        match items.iter_mut().find(|one| one.0 == step.did && one.1 == step.brief()) {
            Some((.., times)) => *times += 1,
            None => items.push((step.did, step.brief().to_owned(), 1)),
        }
        // By its first step, so that it stays the same line while it grows.
        *key = format!("quiet {}", step.id);
        *since = step.at;
    }
    // By when each began, so that two busy agents never swap places.
    let is_group = |row: &Row| matches!(row.what, What::Quiet(_));
    for some in out.chunk_by_mut(|a, b| is_group(a) && is_group(b) && a.part == b.part) {
        some.sort_by_key(|row| std::cmp::Reverse(row.at));
    }
    out
}

/// The picked line: the one the person chose, and otherwise the newest that
/// is not quiet.
pub(super) fn picked<'a>(term: &Term, rows: &'a [Row]) -> Option<&'a Row> {
    let chosen = term.picked.as_ref().and_then(|key| rows.iter().find(|row| row.key == *key));
    chosen.or_else(|| rows.iter().find(|row| row.loud(term).is_some())).or_else(|| rows.first())
}

fn words_of(term: &Term) -> Vec<String> {
    let find = term.find.as_deref().unwrap_or_default();
    find.to_lowercase().split_whitespace().map(str::to_owned).collect()
}

fn fits(run: &Run, step: &Step, words: &[String]) -> bool {
    let mut text = format!("{} {} {} {}", step.did.verb(), step.what, run.who, run.place);
    if step.did == Did::Home {
        for file in &run.files {
            text.push(' ');
            text.push_str(&file.path);
        }
    }
    let text = text.to_lowercase();
    words.iter().all(|word| text.contains(word))
}

/// The step in short, or the part of a long command that was looked for.
fn sought(step: &Step, words: &[String], w: usize) -> String {
    let short = if step.is_loud() { step.whole() } else { step.brief().to_owned() };
    let (said, all) = (short.to_lowercase(), step.what.to_lowercase());
    let missing = words.iter().filter(|word| !said.contains(*word));
    let Some(at) = missing.filter_map(|word| all.find(word.as_str())).min() else {
        return cut(&short, w);
    };
    // From the word before it.
    let start = all.get(..at).unwrap_or("").trim_end().rfind(' ').map_or(0, |space| space + 1);
    match step.what.get(start..).filter(|_| start > 0 && all.len() == step.what.len()) {
        Some(rest) => cut(&format!("… {rest}"), w),
        None => cut(&step.what, w),
    }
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

/// The start of a text, up to the end of a word.
fn start_of(text: &str, w: usize) -> String {
    if width(text) <= w {
        return text.to_owned();
    }
    let start = cut(text, w);
    let start = start.trim_end_matches('…');
    match start.rsplit_once(' ') {
        Some((words, _)) if width(words) * 2 > w => format!("{words}…"),
        _ => format!("{start}…"),
    }
}

/// `wrote src/cart.ts, src/api.ts · npm test ×2 · read 3 files`, as much as
/// fits.
fn in_words(group: &Group, w: usize) -> Line {
    let of = |did: Did| group.items.iter().filter(move |(one, ..)| *one == did);
    let mut parts: Vec<Line> = Vec::new();
    for (at, (_, what, _)) in of(Did::Wrote).take(2).enumerate() {
        parts.push(if at == 0 {
            Line::new().grey("wrote ").plain(what)
        } else {
            Line::new().plain(", ").plain(what)
        });
    }
    let dot = || Line::new().plain(" ").grey("·").plain(" ");
    let mut say = |line: Line| {
        parts.push(if parts.is_empty() { line } else { dot().then(line) });
    };
    for (did, what, times) in of(Did::Ran).chain(of(Did::Called)) {
        let times = if *times > 1 { format!(" ×{times}") } else { String::new() };
        let line = if *did == Did::Called { Line::new().grey("used ") } else { Line::new() };
        say(line.plain(what).plain(&times));
    }
    let read: Vec<&String> = of(Did::Read).map(|(_, what, _)| what).collect();
    match &*read {
        [] => {}
        [one] => say(Line::new().grey(&format!("read {one}"))),
        many => say(Line::new().grey(&format!("read {}", files(many.len())))),
    }
    let all = parts.len();
    let mut line = Line::new();
    let mut said = 0;
    for part in parts {
        let left = if said + 1 < all { 4 } else { 0 };
        if said > 0 && line.width() + part.width() + left > w {
            break;
        }
        line = line.then(part);
        said += 1;
    }
    if said < all || of(Did::Wrote).count() > 2 {
        line = line.plain(" ").grey("· …");
    }
    line.cut(w)
}

/// The second line of something loud: why, or what rv kept.
fn under(run: &Run, step: &Step, is_small: bool) -> String {
    if let Some(stop) = &step.stop {
        return match lower_start(&stop.harm).trim_end_matches('.') {
            "" => "rv in the box stopped it".to_owned(),
            harm => harm.to_owned(),
        };
    }
    let is_home = step.did == Did::Home;
    match (&step.back, step.did) {
        (Some(back), _) if back.undone && is_small => "put back".to_owned(),
        (Some(back), _) if back.undone => "put back, as it was before".to_owned(),
        (Some(back), _) if is_home && !is_small && back.much == "1 file" => {
            "rv kept the file from before".to_owned()
        }
        (Some(back), _) if is_home && !is_small => format!("rv kept the {} from before", back.much),
        (Some(back), _) if is_small => format!("rv kept {}", back.much),
        (Some(back), _) => format!("rv kept {} first", back.much),
        (_, Did::Used) if !run.in_box && is_small => "it had a stand-in".to_owned(),
        (_, Did::Used) if !run.in_box => "the program only had a stand-in".to_owned(),
        (_, Did::Used) if is_small => "box has a stand-in".to_owned(),
        (_, Did::Used) => "the box itself only holds a stand-in".to_owned(),
        _ if step.no_copy.is_some() => "rv has no copy of what it took away".to_owned(),
        _ => "nothing was there before".to_owned(),
    }
}

/// `Overwrites …` goes on after something, and `HEAD …` keeps its name.
fn lower_start(text: &str) -> String {
    let mut letters = text.chars();
    let is_word = letters.next().is_some_and(char::is_uppercase)
        && letters.next().is_some_and(char::is_lowercase);
    if is_word { lower(text) } else { text.to_owned() }
}

/// One line on the screen, and the row that it is of.
struct Shown {
    of: Option<usize>,
    line: Line,
}

/// Draws the list. Gives the keys, and how many rows are below the window.
pub(super) fn draw(term: &mut Term, out: &mut Vec<Line>) -> (Vec<Bound>, usize) {
    let (columns, rows) = (term.columns, term.rows);
    let (is_wide, w) = (term.is_wide(), columns.saturating_sub(2));
    let lw = if is_wide { w.saturating_sub(SUMMARY + 3) } else { w };
    let all = self::rows(term);
    let me = picked(term, &all).cloned();
    let at = me.as_ref().and_then(|me| all.iter().position(|row| row.key == me.key));
    let is_new = |row: &&Row| row.loud(term).is_some() && row.at > term.seen;
    let new = if term.picked.is_some() { all.iter().filter(is_new).count() } else { 0 };
    out.extend([
        Line::new(),
        Line::new().plain(" ").then(top(term, all.len(), new, w)),
        Line::new(),
    ]);

    let lines = lines(term, &all, at, lw);
    let room = rows.saturating_sub(out.len() + 2);
    let from = scroll(term, &lines, at, me.as_ref().map(|me| &me.key), room);
    let mut last = lines.iter().skip(from).take(room).filter_map(|line| line.of).max();
    let below = lines.iter().skip(from + room).filter_map(|line| line.of);
    let mut below: Vec<usize> = below.filter(|of| last.is_none_or(|last| *of > last)).collect();
    below.dedup();

    let mut view: Vec<Line> = lines
        .into_iter()
        .skip(from)
        .take(room)
        .map(|shown| {
            let line = Line::new().plain(" ").then(shown.line);
            let is_picked = shown.of.is_some() && shown.of == at;
            if is_picked { line.picked(columns) } else { line }
        })
        .collect();
    if all.is_empty() {
        last = None;
        let find = term.find.as_deref().unwrap_or_default();
        let says = if find.trim().is_empty() {
            "Nothing yet.".to_owned()
        } else {
            format!("Nothing matches “{find}”.")
        };
        view.push(Line::new().plain(" ").grey(&says));
    }
    let _ = last;
    if is_wide {
        let side = me.as_ref().map(|me| details::of_row(term, me, SUMMARY)).unwrap_or_default();
        view.resize(room, Line::new());
        let side = side.into_iter().map(Some).chain(std::iter::repeat(None));
        out.extend(view.into_iter().zip(side).map(|(line, side)| side_by_side(line, side, lw + 1)));
    } else {
        out.extend(view);
    }
    (keys(term, me.as_ref(), new), below.len())
}

/// The filters, or what is looked for.
fn top(term: &Term, found: usize, new: usize, w: usize) -> Line {
    if let Some(find) = &term.find {
        let line = Line::new().blue("/").plain(" ").plain(find).plain("_");
        let right = if find.trim().is_empty() {
            "command, file, agent or folder".to_owned()
        } else {
            format!("{} found", count(found, "", ""))
        };
        return line.beside(Line::new().grey(&right), w);
    }
    let is_small = term.columns < SMALL;
    let mut line = Line::new();
    for only in Only::EVERY {
        let name = match only {
            Only::All => "All",
            Only::Stops => "Stopped",
            Only::Back if is_small => "Back",
            Only::Back => "Can come back",
            Only::Keys => "Keys",
        };
        let sign = match only {
            Only::Stops => Line::new().grey_mark(Mark::Stopped).text(),
            Only::Back => Line::new().grey_mark(Mark::Kept).text(),
            _ => String::new(),
        };
        let name = if sign.is_empty() { name.to_owned() } else { format!("{sign} {name}") };
        line = if term.only == only {
            line.pill(None, &name)
        } else {
            line.plain(" ").grey(&name).plain(" ")
        };
        if !is_small {
            line = line.plain(" ");
        }
    }
    let right = if new > 0 {
        Line::new().blue(&format!("{new} new ↑"))
    } else if term.world.runs.iter().any(Run::works) {
        Line::new().beat().plain(" ").grey("live")
    } else {
        Line::new()
    };
    line.beside(right, w)
}

fn lines(term: &Term, all: &[Row], at: Option<usize>, lw: usize) -> Vec<Shown> {
    let is_small = term.columns < SMALL;
    let lead = if is_small { 8 } else { 26 };
    let room = lw.saturating_sub(lead);
    let words = words_of(term);
    let mut out: Vec<Shown> = Vec::new();
    let (mut part, mut before) = ("", None);
    let ahead = |many: usize| Line::new().plain(&" ".repeat(many));
    for (number, row) in all.iter().enumerate() {
        let is_picked = Some(number) == at;
        if row.part != part {
            if !part.is_empty() {
                out.push(Shown { of: None, line: Line::new() });
            }
            (part, before) = (&row.part, None);
            out.push(Shown { of: None, line: heading(part, counts(term, all, part), lw) });
        }
        let Some(run) = term.world.runs.get(row.run) else { continue };
        let is_again = before == Some((&run.who, &run.place)) && !is_picked;
        before = Some((&run.who, &run.place));
        let is_open = term.open.as_ref() == Some(&row.key);
        let who = || {
            let line = Line::new();
            if is_small {
                line
            } else if is_again {
                line.plain(&" ".repeat(17))
            } else {
                let line = highlighted(line, &cut(&run.who, 11), &words, false);
                let line = line.fit(width(&run.who).clamp(9, 11));
                let rest = 17_usize.saturating_sub(line.width());
                line.then(
                    highlighted(Line::new(), &cut(&run.place, rest - 1), &words, false).fit(rest),
                )
            }
        };
        let clock = format!("{}{}", clock(row.at), if is_small { "" } else { "  " });
        let head = |mark: Line| {
            let line = Line::new().grey(&clock);
            let line = if is_small { line.plain(" ") } else { line };
            line.then(who()).then(mark).plain(" ")
        };
        let mut put = |line: Line| out.push(Shown { of: Some(number), line });
        let whose = format!("{} {}", run.who, run.place);
        let mut more: Vec<Line> = Vec::new();
        match &row.what {
            What::Quiet(group) => {
                let since = run.steps.get(group.newest).and_then(|step| term.since(step));
                let many = count(group.many, "step", "steps");
                let live = run.works() && group.is_top;
                let head = head(if live { Line::new().beat() } else { Line::new().plain(" ") });
                if is_small {
                    put(head.then(in_words(group, room)).fit(lw));
                    put(ahead(lead).grey(&format!("{whose} · ")).grey(&many));
                } else {
                    let said = in_words(group, room.saturating_sub(width(&many) + 1));
                    let is_new = since.is_some_and(|since| since.as_millis() < 1500);
                    let many = if is_new {
                        Line::new().new_since(since, &many)
                    } else {
                        Line::new().grey(&many)
                    };
                    put(head.then(said).beside(many, lw));
                }
                if term.all || is_open {
                    let bar = |line| ahead(lead).frame("│").plain(" ").then(line);
                    more.extend(details::whole(group).into_iter().map(bar));
                }
            }
            What::Step(at, times) => {
                let Some(step) = run.steps.get(*at) else { continue };
                if row.loud(term).is_none() {
                    let verb = format!("{} ", step.did.verb());
                    let what = sought(step, &words, room.saturating_sub(width(&verb) + 6));
                    let line = head(Line::new().plain(" ")).grey(&verb);
                    let line = highlighted(line, &what, &words, false);
                    put(if *times > 1 {
                        line.plain(" ").grey(&format!("×{times}"))
                    } else {
                        line
                    });
                    if is_small {
                        put(highlighted(ahead(lead), &whose, &words, true));
                    }
                } else {
                    let (first, second) = loud(term, run, step, &words, room, is_small);
                    let right = if step.is_stop() && !is_small { "stopped" } else { "" };
                    let sign = match step.did {
                        Did::Used => Line::new().head(crate::look::Tone::Grey),
                        _ if step.is_undone() => Line::new().grey_mark(Mark::Kept),
                        _ => Line::new().mark(mark(step)),
                    };
                    put(head(sign).then(first).beside(Line::new().red(right), lw));
                    put(ahead(lead).then(second));
                }
                if is_open && !term.is_wide() {
                    let (before, inner) =
                        if is_small { (2, lw.saturating_sub(2)) } else { (lead, room) };
                    let more_of = details::opened(term, run, step, inner);
                    more.extend(more_of.into_iter().map(|line| ahead(before).then(line)));
                }
            }
        }
        out.extend(more.into_iter().map(|line| Shown { of: None, line }));
    }
    out
}

/// The two lines of something loud, behind the time and the agent.
fn loud(
    term: &Term,
    run: &Run,
    step: &Step,
    words: &[String],
    room: usize,
    is_small: bool,
) -> (Line, Line) {
    let what =
        sought(step, words, room.saturating_sub(if step.is_stop() && !is_small { 9 } else { 0 }));
    let since = term.since(step).filter(|since| since.as_millis() < 1500);
    let first = match since {
        Some(_) => Line::new().new_since(since, &what),
        None => highlighted(Line::new(), &what, words, false),
    };
    // The file that was looked for, when a box brought it home.
    let is_hit = |path: &str| words.iter().any(|word| path.to_lowercase().contains(word));
    let hit = run.files.iter().find(|file| step.did == Did::Home && is_hit(&file.path));
    let says = hit.map_or_else(|| under(run, step, is_small), |file| file.path.clone());
    let mut line = Line::new();
    if is_small {
        let whose = if step.is_stop() {
            format!("{} · ", run.who)
        } else {
            format!("{} {} · ", run.who, run.place)
        };
        line = line.grey(&whose);
    }
    let says = start_of(&says, room.saturating_sub(line.width()));
    (first, highlighted(line, &says, words, true))
}

/// `2 stopped · 1 can come back`, of one part of the list.
fn counts(term: &Term, all: &[Row], part: &str) -> Line {
    let steps = || all.iter().filter(|row| row.part == part).filter_map(|row| row.loud(term));
    let stopped = steps().filter(|step| step.is_stop()).count();
    let back = steps().filter(|step| step.can_come_back()).count();
    let line = Line::new();
    let line = if stopped > 0 { line.red(&format!("{stopped} stopped")) } else { line };
    let line = if stopped > 0 && back > 0 { line.grey(" · ") } else { line };
    if back > 0 { line.blue(&format!("{back} can come back")) } else { line }
}

/// How many lines are above the window. The picked line stays where it is
/// when others come.
fn scroll(
    term: &mut Term,
    lines: &[Shown],
    at: Option<usize>,
    key: Option<&String>,
    room: usize,
) -> usize {
    let is_picked = |line: &Shown| line.of.is_some() && line.of == at;
    let Some(place) = lines.iter().position(is_picked) else {
        term.scroll = Scroll::default();
        return 0;
    };
    let is_open = term.open.is_some();
    let big = lines.iter().filter(|line| is_picked(line)).count() + if is_open { 8 } else { 0 };
    let is_held = term.picked.is_some();
    let lowest = room.saturating_sub(big);
    let mut y = if term.scroll.last.as_ref() == key && is_held {
        term.scroll.y
    } else {
        place.saturating_sub(term.scroll.from).min(lowest.saturating_sub(1)).max(1)
    };
    if is_open {
        y = y.min(lowest).max(1);
    }
    let most = lines.len().saturating_sub(room);
    let mut from = if is_held { place.saturating_sub(y).min(most) } else { 0 };
    // Not from the second line of a row on.
    let of = |at: usize| lines.get(at).and_then(|line| line.of);
    if from > 0 && from < place && of(from).is_some() && of(from) == of(from - 1) {
        from += 1;
    }
    term.scroll = Scroll { from, y: place - from, last: key.cloned() };
    from
}

fn keys(term: &Term, me: Option<&Row>, new: usize) -> Vec<Bound> {
    let is_open = me.is_some_and(|me| term.open.as_ref() == Some(&me.key));
    let run = me.and_then(|me| term.world.runs.get(me.run));
    let enter = match run {
        Some(run) if term.is_wide() && term.find.is_none() => format!("open {}", run.who),
        _ if term.is_wide() => "open".to_owned(),
        _ if is_open => "close".to_owned(),
        _ => "more".to_owned(),
    };
    let mut keys = vec![("↑↓", "move".to_owned(), Act::Arrows), ("⏎", enter, Act::Enter)];
    if term.find.is_some() {
        keys.push(("esc", "clear".to_owned(), Act::Clear));
        return keys;
    }
    keys.extend(term.undo_key());
    keys.extend(Term::copy_key(me.and_then(|me| me.loud(term))));
    if new > 0 {
        keys.push(("g", "newest".to_owned(), Act::Newest));
    }
    keys.push(("←→", "filter".to_owned(), Act::Arrows));
    keys.push(("/", "find".to_owned(), Act::Find));
    if !term.is_wide() || term.all {
        let says = if term.all { "fold" } else { "unfold all" };
        keys.push(("a", says.to_owned(), Act::Unfold));
    }
    keys.push(("⇥", "now".to_owned(), Act::Go(Tab::Now)));
    keys.push(("?", "keys".to_owned(), Act::Help));
    keys
}
