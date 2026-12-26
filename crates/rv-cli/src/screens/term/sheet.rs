//! What stands over the screen: a preview before something comes back, the
//! agents to start, and every key.

use super::draw::wrap;
use super::side::barred;
use super::state::{AGENTS, Act, Bound, Sheet, Term};
use super::world::{Did, Step, much_of};
use crate::look::{Line, Tone, agent, cut, pad, width};

/// Not wider than this.
const WIDEST: usize = 78;

const KEYS: [(&str, &str); 12] = [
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
