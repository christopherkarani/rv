//! What stands over the screen: a preview before something comes back, the
//! agents to start, and every key.

use super::draw::wrap;
use super::side::barred;
use super::state::{AGENTS, Act, Bound, Sheet, Term};
use super::world::{Did, Step, much_of};
use crate::look::{Line, Tone, agent, cut, pad, width};

/// Not wider than this.
const WIDEST: usize = 78;

const KEYS: [(&str, &str); 13] = [
    ("↑↓", "move"),
    ("⏎", "one step closer: a job, its steps, a command"),
    ("esc", "one step back"),
    ("⇥", "Now and Log"),
    ("u", "put back what it removed, after a preview"),
    ("←→", "the same agent's jobs, or a filter"),
    ("/", "find what you asked, a command or a file"),
    ("c", "copy the safer command"),
    ("x", "you have seen it"),
    ("b", "watch a box's browser"),
    ("⌫", "close a box that is still open"),
    ("n", "new job in a box"),
    ("q", "leave"),
];

pub(super) fn draw(term: &mut Term, out: &mut [Line]) {
    let Some(sheet) = term.sheet.clone() else { return };
    let w = term.columns.saturating_sub(2).min(WIDEST);
    let inner = w.saturating_sub(4);
    let (title, body, keys) = match &sheet {
        Sheet::Undo { job, steps, since } => {
            let is_busy = since.map(|since| since.elapsed());
            undo(term, job, steps, is_busy, inner)
        }
        Sheet::New { at, place, .. } => {
            let place = cut(place, inner.saturating_sub(23));
            let line = Line::new().grey("In a box, on a copy of").plain(" ").plain(&place);
            let mut body = vec![line, Line::new()];
            body.extend(AGENTS.iter().enumerate().map(|(number, host)| {
                let name = agent(*host);
                if number == *at {
                    Line::new().pointer().bold(name)
                } else {
                    Line::new().plain("  ").plain(name)
                }
            }));
            body.push(Line::new());
            let says = "It takes this window. rv term is back when it ends.";
            body.extend(wrap(says, inner).iter().map(|line| Line::new().grey(line)));
            let keys = vec![
                ("↑↓", "move".to_owned(), Act::Arrows),
                ("⏎", "start".to_owned(), Act::Yes),
                ("esc", "not now".to_owned(), Act::Close),
            ];
            ("New job".to_owned(), body, keys)
        }
        Sheet::Close { boxes, since } => {
            close(term, boxes, since.map(|since| since.elapsed()), inner)
        }
        Sheet::Keys => {
            let line = |(key, says): &(&str, &str)| {
                Line::new().bold(&pad(key, 6)).grey(&cut(says, inner.saturating_sub(6)))
            };
            let keys = vec![("esc", "close".to_owned(), Act::Close)];
            ("Keys".to_owned(), KEYS.iter().map(line).collect(), keys)
        }
    };
    term.keys = keys;
    over(term.columns, w, &title, &body, out);
}

fn undo(
    term: &Term,
    job: &str,
    steps: &[String],
    is_busy: Option<std::time::Duration>,
    w: usize,
) -> (String, Vec<Line>, Vec<Bound>) {
    let job = term.world.job(job);
    let steps: Vec<&Step> = job
        .iter()
        .flat_map(|job| steps.iter().filter_map(|id| job.step(id)))
        .filter(|step| step.back.is_some())
        .collect();
    let Some(job) = job.filter(|_| !steps.is_empty()) else {
        let keys = vec![("esc", "close".to_owned(), Act::Close)];
        return ("Put it back?".to_owned(), vec![Line::new().grey("The copy is gone.")], keys);
    };
    let undone = steps.iter().all(|step| step.is_undone());
    let mut body = vec![Line::new().grey(&cut(&job.ask, w)), Line::new()];
    for step in &steps {
        let Some(back) = &step.back else { continue };
        body.push(match (step.did == Did::Home, undone) {
            (true, true) => {
                Line::new().green("+").plain(&format!(" {} from the box come in again", back.much))
            }
            (true, false) => {
                let go = if back.files == Some(1) { "goes" } else { "go" };
                Line::new().green("+").plain(&format!(" {} {go} back to before the box", back.much))
            }
            (false, true) => {
                let thing = cut(&back.thing(), w.saturating_sub(18));
                Line::new().red("−").plain(&format!(" {thing} goes away again"))
            }
            (false, false) => {
                let thing = cut(&back.thing(), w.saturating_sub(14));
                let much = Line::new().grey(&back.much);
                Line::new().green("+").plain(" ").plain(&thing).beside(much, w)
            }
        });
    }
    let since = steps.iter().filter_map(|step| term.world.since.get(&step.back.as_ref()?.copy));
    let since: Vec<String> = since
        .map(|since| format!("{} {}. That goes too, and rv keeps it.", since.says, since.what))
        .collect();
    for says in &since {
        body.extend(barred(Tone::Amber, says, w));
    }
    if !undone {
        for back in steps.iter().filter_map(|step| step.back.as_ref()) {
            if !back.missing.is_empty() {
                body.extend(barred(Tone::Amber, &back.missing, w));
            }
        }
        if steps.iter().all(|step| step.did != Did::Home) {
            let says =
                "Nothing else changes. What is there now is kept too, so this can be undone.";
            body.push(Line::new());
            body.extend(wrap(says, w).iter().map(|line| Line::new().grey(line)));
        }
    }
    let title = match (undone, steps.len()) {
        (true, _) => "Undo that?".to_owned(),
        (false, 1) => "Put it back?".to_owned(),
        (false, _) => format!("Put {} back?", much_of(&steps)),
    };
    if let Some(since) = is_busy {
        let says = if undone { "Undoing it" } else { "Putting it back" };
        body.extend([Line::new(), Line::new().spinner(since).plain(" ").grey(says)]);
        return (title, body, Vec::new());
    }
    let says = if undone { "undo that" } else { "put it back" };
    let keys = vec![("⏎", says.to_owned(), Act::Yes), ("esc", "leave it".to_owned(), Act::Close)];
    (title, body, keys)
}

/// `Close Pi's box?`: every job it stops, and what comes home.
fn close(
    term: &Term,
    boxes: &[String],
    is_busy: Option<std::time::Duration>,
    w: usize,
) -> (String, Vec<Line>, Vec<Bound>) {
    // A box that ended meanwhile has nothing left to close.
    let boxes: Vec<&String> =
        boxes.iter().filter(|id| !term.world.jobs_of_box(id).is_empty()).collect();
    if boxes.is_empty() {
        let keys = vec![("esc", "close".to_owned(), Act::Close)];
        let body = vec![Line::new().grey("That box is closed already.")];
        return ("Close the box?".to_owned(), body, keys);
    }
    let is_working =
        boxes.iter().any(|id| term.world.jobs_of_box(id).iter().any(|job| job.works()));
    let says = match (is_working, boxes.len()) {
        (true, 1) => {
            "What it is doing now is cut off. What it changed comes home, and rv undo takes it back."
        }
        (true, _) => {
            "What they are doing now is cut off. What each changed comes home, and rv undo takes it back."
        }
        (false, 1) => {
            "Nothing is running in it. What it changed comes home, and rv undo takes it back."
        }
        (false, _) => {
            "Nothing is running in them. What they changed comes home, and rv undo takes it back."
        }
    };
    let warning = wrap(says, w);
    // The frame, the warning and the spinner always have room; the jobs get
    // what is left.
    let room = term.rows.saturating_sub(5 + 1 + warning.len() + 2);
    let mut body = jobs_to_close(term, &boxes, room, w);
    body.push(Line::new());
    body.extend(warning.iter().map(|line| Line::new().grey(line)));
    let boxes: Vec<String> = boxes.into_iter().cloned().collect();
    let boxes = boxes.as_slice();
    let title = match boxes {
        [one] => {
            let who =
                term.world.jobs_of_box(one).last().map_or_else(String::new, |job| job.who.clone());
            format!("Close {who}'s box?")
        }
        all => format!("Close {} boxes?", all.len()),
    };
    if let Some(since) = is_busy {
        body.extend([Line::new(), Line::new().spinner(since).plain(" ").grey("Closing")]);
        return (title, body, Vec::new());
    }
    let mut keys =
        vec![("⏎", if boxes.len() == 1 { "close it" } else { "close them" }.to_owned(), Act::Yes)];
    if term.world.open_boxes().len() > boxes.len() {
        keys.push(("a", "all open boxes".to_owned(), Act::CloseAll));
    }
    keys.push(("esc", "not now".to_owned(), Act::Close));
    (title, body, keys)
}

/// The jobs that closing stops, in `room` lines: in each box the working ones
/// first, then the newest that are done, then how many earlier ones are not
/// named. What the agents were asked is only shown.
fn jobs_to_close(term: &Term, boxes: &[&String], room: usize, w: usize) -> Vec<Line> {
    let many = boxes.len() > 1;
    let all: Vec<Vec<&super::world::Job>> = boxes
        .iter()
        .map(|id| {
            let mut jobs = term.world.jobs_of_box(id);
            // Working first, then the newest.
            jobs.sort_by_key(|job| (!job.works(), std::cmp::Reverse(job.began)));
            jobs
        })
        .collect();
    // What each box needs at least: a gap and its name, its working jobs,
    // and one line for the rest.
    let least = |jobs: &[&super::world::Job]| {
        let working = jobs.iter().filter(|job| job.works()).count();
        let rest = usize::from(working < jobs.len());
        usize::from(many) * 2 + working + rest
    };
    let needs: usize = all.iter().map(|jobs| least(jobs)).sum();
    if many && needs > room {
        return one_line_each(&all, room, w);
    }
    let mut free = room.saturating_sub(needs);
    let mut body = Vec::new();
    for (number, jobs) in all.iter().enumerate() {
        let Some(newest) = jobs.iter().max_by_key(|job| job.began) else { continue };
        if many {
            if number > 0 {
                body.push(Line::new());
            }
            body.push(Line::new().bold(&newest.who).plain(" ").grey(&cut(&newest.place, w)));
        }
        let working = jobs.iter().filter(|job| job.works()).count();
        let done = jobs.len() - working;
        // The line kept for the rest can name a job itself.
        let named = if done <= free + 1 {
            free = (free + 1).saturating_sub(done).min(free);
            done
        } else {
            std::mem::take(&mut free)
        };
        for job in jobs.iter().take(working + named) {
            let state = if job.works() {
                Line::new().tone(Tone::Amber, "is cut off")
            } else {
                let at = job.ended.map(|at| format!("done {}", crate::look::clock(at)));
                Line::new().grey(&at.unwrap_or_default())
            };
            let ask = cut(&job.ask, w.saturating_sub(state.width() + 2));
            body.push(Line::new().plain(&ask).beside(state, w));
        }
        if named < done {
            let earlier = done - named;
            let says = if named == 0 {
                format!("{}, all done", crate::look::count(earlier, "job", "jobs"))
            } else {
                format!("and {} earlier, all done", crate::look::count(earlier, "job", "jobs"))
            };
            body.push(Line::new().grey(&says));
        }
    }
    body
}

/// Too many boxes for the room: one line for each, then how many more.
fn one_line_each(all: &[Vec<&super::world::Job>], room: usize, w: usize) -> Vec<Line> {
    let shown = if all.len() <= room { all.len() } else { room.saturating_sub(1) };
    let mut body = Vec::new();
    for jobs in all.iter().take(shown) {
        let Some(newest) = jobs.iter().max_by_key(|job| job.began) else { continue };
        let state = if jobs.iter().any(|job| job.works()) {
            Line::new().tone(Tone::Amber, "is cut off")
        } else {
            Line::new().grey("done")
        };
        let name =
            cut(&format!("{} {}", newest.who, newest.place), w.saturating_sub(state.width() + 2));
        body.push(Line::new().plain(&name).beside(state, w));
    }
    if shown < all.len() {
        let more = crate::look::count(all.len() - shown, "more box", "more boxes");
        body.push(Line::new().grey(&format!("and {more}")));
    }
    body
}

/// Puts the sheet over the screen, which goes far behind it.
fn over(columns: usize, w: usize, title: &str, body: &[Line], out: &mut [Line]) {
    // In the middle, and always below the header.
    let top = ((out.len() + 1).saturating_sub(body.len() + 4) / 2).max(2);
    let left = columns.saturating_sub(w) / 2;
    for line in out.iter_mut().skip(2) {
        *line = line.behind();
    }
    let inner = w.saturating_sub(4);
    let mut lines = vec![
        Line::new()
            .plain("╭─ ")
            .bold(title)
            .plain(" ")
            .plain(&format!("{}╮", "─".repeat(w.saturating_sub(5 + width(title))))),
    ];
    // In a low window the end goes, and never the frame.
    let room = out.len().saturating_sub(top + 2);
    for line in body.iter().take(room) {
        lines.push(Line::new().plain("│ ").then(line.clone().fit(inner)).plain(" │"));
    }
    lines.push(Line::new().plain(&format!("╰{}╯", "─".repeat(w.saturating_sub(2)))));
    for (line, behind) in lines.into_iter().zip(out.iter_mut().skip(top)) {
        let right = behind.part(left + w, columns.saturating_sub(left + w));
        *behind = behind.part(0, left).then(line).then(right);
    }
}
