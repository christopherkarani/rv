//! What stands over the screen: a preview before something comes back, the
//! agents to start, and every key.

use super::SMALL;
use super::details::missing;
use super::draw::wrap;
use super::state::{AGENTS, Act, Bound, Sheet, Term};
use super::world::Did;
use crate::look::{Line, agent, cut, pad, width};

/// Not wider than this.
const WIDEST: usize = 80;

const KEYS: [(&str, &str); 13] = [
    ("↑↓", "move"),
    ("⏎", "open, or say why"),
    ("esc", "back"),
    ("⇥", "Now and Log"),
    ("u", "put it back, after a preview"),
    ("n", "new agent in a box"),
    ("b", "watch a box's browser"),
    ("/", "find a command, file, agent or folder"),
    ("←→", "only stops, copies or keys"),
    ("c", "copy the safer command"),
    ("a", "unfold the quiet steps"),
    ("g", "the newest again"),
    ("q", "leave"),
];

pub(super) fn draw(term: &mut Term, out: &mut [Line]) {
    let Some(sheet) = term.sheet.clone() else { return };
    let w = term.columns.saturating_sub(2).min(WIDEST);
    let inner = w.saturating_sub(4);
    let (title, body, keys) = match &sheet {
        Sheet::Undo { run, step, since } => {
            let is_busy = since.map(|since| since.elapsed());
            undo(term, run, step, is_busy, inner)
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
            ("New agent", body, keys)
        }
        Sheet::Keys => {
            let line = |(key, says): &(&str, &str)| Line::new().bold(&pad(key, 6)).grey(says);
            let keys = vec![("esc", "close".to_owned(), Act::Close)];
            ("Keys", KEYS.iter().map(line).collect(), keys)
        }
    };
    term.keys = keys;
    over(term.columns, w, title, &body, out);
}

fn undo(
    term: &Term,
    run: &str,
    step: &str,
    is_busy: Option<std::time::Duration>,
    w: usize,
) -> (&'static str, Vec<Line>, Vec<Bound>) {
    let gone = || {
        let keys = vec![("esc", "close".to_owned(), Act::Close)];
        ("Put it back?", vec![Line::new().grey("The copy is gone.")], keys)
    };
    let Some(run) = term.world.run(run) else { return gone() };
    let Some(step) = run.step(step) else { return gone() };
    let Some(back) = &step.back else { return gone() };
    let is_home = step.did == Did::Home;
    let (label, of) = if is_home {
        ("A box came home", run.place.clone())
    } else {
        ("After", cut(&step.whole(), w.saturating_sub(10)))
    };
    let mut body = vec![Line::new().grey(label).plain("  ").plain(&of), Line::new()];
    if !back.undone {
        let will = wrap(&back.will, w.saturating_sub(2));
        for (at, line) in will.iter().enumerate() {
            body.push(Line::new().green(if at == 0 { "+ " } else { "  " }).green(line));
        }
    } else if is_home {
        body.push(Line::new().green(&format!("+ {} from the box come in again", back.much)));
    } else {
        body.push(Line::new().red("− ").red(&cut(&back.again, w.saturating_sub(2))));
    }
    let since = term.world.since.get(&back.copy);
    if let Some(since) = since {
        let says = format!("{} {}. That goes too, and rv keeps it.", since.says, since.what);
        body.extend(missing(&says, w));
    } else {
        let says = if term.columns < SMALL {
            "What is there now is kept too."
        } else {
            "What is there now is kept too, so this can be undone."
        };
        body.push(Line::new().grey(says));
    }
    if !back.undone {
        body.extend(missing(&back.missing, w));
    }
    let title = if back.undone { "Undo that?" } else { "Put it back?" };
    if let Some(since) = is_busy {
        let says = if back.undone { "Undoing it" } else { "Putting it back" };
        body.extend([Line::new(), Line::new().spinner(since).plain(" ").grey(says)]);
        return (title, body, Vec::new());
    }
    let says = if back.undone { "undo that" } else { "put it back" };
    let keys = vec![("⏎", says.to_owned(), Act::Yes), ("esc", "leave it".to_owned(), Act::Close)];
    (title, body, keys)
}

/// Puts the sheet over the screen, which goes far behind it.
fn over(columns: usize, w: usize, title: &str, body: &[Line], out: &mut [Line]) {
    // Below the header, and higher where it would not fit.
    let top = out.len().saturating_sub(body.len() + 2).clamp(2, 6);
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
