//! A list that stays open: the arrows move, a key acts, Esc leaves it on the
//! screen. In a pipe the same rows print once.

use std::io::Write as _;
use std::time::{Duration, Instant};

use console::{Term, truncate_str};

use rv_box::terminal::Quiet;

use super::paint::{self, SPINNER, Surface, columns, finish, finish_within, picked, surface};
use super::stage::{BETWEEN_FRAMES, frame};
use super::tty::{Key, Keys};
use super::{Header, Tone, grey};

/// One line of a list.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Row {
    /// Whose line it is, when lines come and go by themselves. The picked one
    /// stays picked wherever it moves.
    pub(crate) id: String,
    /// A grey line above it, such as `Elsewhere`.
    pub(crate) top: String,
    /// Whether an empty line goes before that heading.
    pub(crate) is_apart: bool,
    /// The line. A [`SPINNER`] in it turns.
    pub(crate) text: String,
    /// What the keys do here, when it is not the same on every line.
    pub(crate) foot: String,
}

impl Row {
    pub(crate) fn new(text: String) -> Self {
        Self { text, ..Self::default() }
    }
}

/// The list on the screen.
pub(crate) struct List {
    /// The header, when it is the list's own and changes with it.
    header: String,
    rows: Vec<Row>,
    /// `↑↓ move   ⏎ open   esc`
    foot: String,
    at: usize,
    first: usize,
    painted: usize,
    began: Instant,
    /// When the picked line went away by itself and another took its place.
    slid: Option<Instant>,
}

/// How long the keys that act wait after that. Whoever presses one just then
/// means the line that was there.
const AFTER_SLIDE: Duration = Duration::from_millis(900);

/// What stands below the rows for the one that is picked.
pub(crate) type View<'a> = &'a dyn Fn(usize) -> Vec<String>;

impl List {
    pub(crate) fn new(rows: Vec<Row>, foot: &str) -> Self {
        Self {
            header: String::new(),
            rows,
            foot: foot.to_owned(),
            at: 0,
            first: 0,
            painted: 0,
            began: Instant::now(),
            slid: None,
        }
    }

    pub(crate) fn change(&mut self, rows: Vec<Row>) {
        let was = self.rows.get(self.at).map(|row| row.id.clone()).filter(|id| !id.is_empty());
        self.rows = rows;
        if let Some(was) = was {
            match self.rows.iter().position(|row| row.id == was) {
                Some(at) => self.at = at,
                None => self.slid = Some(Instant::now()),
            }
        }
        self.at = self.at.min(self.rows.len().saturating_sub(1));
    }

    /// Puts a header above the rows, which goes when the list does.
    pub(crate) fn head(&mut self, header: &Header<'_>) {
        self.header = header.line();
    }

    pub(crate) fn pick(&mut self, at: usize) {
        self.at = at.min(self.rows.len().saturating_sub(1));
    }

    /// Waits for one of these keys, or for the person to leave. The list
    /// stays on the screen; see [`Self::clear`] and [`Self::leave`].
    pub(crate) fn wait(&mut self, keys: &[Key], view: View<'_>) -> (usize, Key) {
        self.watch(keys, view, None)
    }

    /// The same, with rows that are looked at again twice a second.
    pub(crate) fn watch(
        &mut self,
        keys: &[Key],
        view: View<'_>,
        now: Option<&dyn Fn() -> Vec<Row>>,
    ) -> (usize, Key) {
        /// A read of the keys gives up after a tenth of a second.
        const READS: u8 = 5;
        let Some(mut typed) = Keys::open() else { return (self.at, Key::Leave) };
        typed.mark_pastes();
        let mut reads = 0_u8;
        write("\x1b[?25l");
        let _shows = Shows;
        self.paint(view);
        loop {
            let key = typed.next();
            let mut is_new = false;
            reads = if key.is_none() { reads.saturating_add(1) } else { reads };
            if let Some(now) = now.filter(|_| reads >= READS) {
                reads = 0;
                let rows = now();
                is_new = rows != self.rows;
                self.change(rows);
            }
            let moves = self.rows.iter().any(|row| row.text.contains(SPINNER));
            let last = self.rows.len().saturating_sub(1);
            match key {
                None if !moves && !is_new => continue,
                None => {}
                Some(Key::Down | Key::Letter('j')) => {
                    self.at = if self.at == last { 0 } else { self.at + 1 };
                }
                Some(Key::Up | Key::Letter('k')) => {
                    self.at = self.at.checked_sub(1).unwrap_or(last)
                }
                Some(Key::Leave | Key::Letter('q')) => return (self.at, Key::Leave),
                Some(key) if keys.contains(&key) => {
                    if self.slid.is_none_or(|at| at.elapsed() > AFTER_SLIDE) {
                        return (self.at, key);
                    }
                }
                Some(_) => {}
            }
            self.paint(view);
        }
    }

    /// Takes the list off the screen, for what comes in its place.
    pub(crate) fn clear(&mut self) {
        self.write(&[]);
    }

    /// Leaves the rows on the screen, and nothing that waits for a key.
    pub(crate) fn leave(&mut self) {
        let lines = self.lines(None, &[], usize::MAX, columns(&Term::stdout()), on());
        self.write(&lines);
        self.painted = 0;
    }

    fn paint(&mut self, view: View<'_>) {
        let term = Term::stdout();
        let height = term.size_checked().map_or(24, |(height, _)| usize::from(height));
        let width = columns(&term);
        let mut below = vec![String::new()];
        let shown = view(self.at);
        below.extend(shown.iter().flat_map(|line| finish_within(line, on(), width)));
        if below.len() > 1 {
            below.push(String::new());
        }
        // The header, a blank line and the line the cursor is on.
        let tops = self.rows.iter().filter(|row| !row.top.is_empty());
        let tops: usize = tops.map(|row| 1 + usize::from(row.is_apart)).sum();
        let room = height.saturating_sub(below.len() + 5 + tops).max(3);
        self.first = self.first.min(self.at).max((self.at + 1).saturating_sub(room));
        let own = self.rows.get(self.at).map(|row| &row.foot).filter(|foot| !foot.is_empty());
        let mut foot = format!("  {}", grey(own.unwrap_or(&self.foot)));
        if self.rows.len() > room {
            foot = format!("{foot}   {}", grey(&format!("{} of {}", self.at + 1, self.rows.len())));
        }
        below.push(finish(&foot, on(), width));
        let lines = self.lines(Some(self.at), &below, room, width, on());
        self.write(&lines);
    }

    /// Each line as it goes to the terminal. `below` is finished already.
    fn lines(
        &self,
        at: Option<usize>,
        below: &[String],
        room: usize,
        columns: usize,
        on: Surface,
    ) -> Vec<String> {
        let first = if room == usize::MAX { 0 } else { self.first };
        let spinner = paint::paint(Tone::Green, &frame(self.began.elapsed()).to_string());
        let resting = paint::paint(Tone::Green, "●");
        let mut lines = Vec::new();
        for (number, row) in self.rows.iter().enumerate().skip(first).take(room) {
            if !row.top.is_empty() {
                if row.is_apart && !lines.is_empty() {
                    lines.push(String::new());
                }
                lines.push(finish(&format!("  {}", grey(&row.top)), on, columns));
            }
            let turns = if at.is_some() { &spinner } else { &resting };
            let text = finish(&row.text, on, columns).replace(SPINNER, turns);
            lines.push(if at == Some(number) { picked(&text, on, columns) } else { text });
        }
        lines.extend(below.iter().cloned());
        if !self.header.is_empty() {
            lines.splice(0..0, [finish(&self.header, on, columns), String::new()]);
        }
        let width = columns + paint::margin(on).len();
        lines.iter().map(|line| truncate_str(line, width, "…").into_owned()).collect()
    }

    fn write(&mut self, lines: &[String]) {
        let mut text = String::new();
        if self.painted > 0 {
            text = format!("\x1b[{}A\r\x1b[J", self.painted);
        }
        for line in lines {
            text.push_str(line);
            text.push_str("\r\n");
        }
        self.painted = lines.len();
        write(&text);
    }
}

/// Shows something in the place of the whole window until one of these keys is
/// pressed, or the person goes back. Then the window is as it was, with the
/// list at the same row.
pub(crate) fn view(draw: impl FnOnce(), foot: &str, keys: &[Key]) -> Key {
    let Some(mut typed) = Keys::open() else { return Key::Leave };
    typed.mark_pastes();
    let _back = Back::later();
    draw();
    super::blank();
    super::say(&format!("  {}", grey(foot)));
    loop {
        match typed.next() {
            Some(Key::Leave | Key::Letter('q')) => return Key::Leave,
            Some(key) if keys.contains(&key) => return key,
            _ => {}
        }
    }
}

/// The same for something that waits for keys by itself, such as a list.
pub(crate) fn apart<T>(show: impl FnOnce() -> T) -> T {
    let _back = Back::later();
    show()
}

/// Gives the window back, however the view ends.
pub(super) struct Back;

impl Back {
    /// Clears the window, and gives it back later.
    pub(super) fn later() -> Self {
        write("\x1b[?1049h\x1b[?25l\x1b[H\x1b[2J");
        Self
    }
}

impl Drop for Back {
    fn drop(&mut self) {
        write(if Quiet::is_now() { "\x1b[?1049l" } else { "\x1b[?25h\x1b[?1049l" });
    }
}

pub(super) fn on() -> Surface {
    surface(&std::io::stdout())
}

/// Shows the cursor again, however the list ends.
struct Shows;

impl Drop for Shows {
    fn drop(&mut self) {
        if !Quiet::is_now() {
            write("\x1b[?25h");
        }
    }
}

pub(super) fn write(text: &str) {
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(text.as_bytes()).and_then(|()| out.flush());
}

/// `✓ dist is back  2 files`: the check pops in and one faint light crosses
/// the words. Elsewhere it is one line.
pub(crate) fn success(text: &str, note: &str) {
    let line = |mark: &str, text: &str| format!("{mark} {text}  {}", grey(note));
    let done = line(&super::green("✓"), &super::bold(text));
    if on() == Surface::Colour && super::is_live() && measure(&done) < columns(&Term::stdout()) {
        let letters: Vec<char> = text.chars().collect();
        let last = letters.len() + 4;
        // The whole of it takes about half a second.
        let steps = 14_usize;
        for step in 0..=steps {
            let light = step * last / steps;
            let (mut before, mut lit, mut after) = (String::new(), String::new(), String::new());
            for (at, letter) in letters.iter().enumerate() {
                match at {
                    _ if at + 4 < light => before.push(*letter),
                    _ if at < light => lit.push(*letter),
                    _ => after.push(*letter),
                }
            }
            let mark = if step < 2 { grey("✓") } else { super::green("✓") };
            let words =
                format!("{}{}{}", super::bold(&before), super::green(&lit), super::bold(&after));
            write(&format!("\r\x1b[K{}{}", paint::MARGIN, line(&mark, &words)));
            std::thread::sleep(BETWEEN_FRAMES / 2);
        }
        write("\r\x1b[K");
    }
    super::say(&done);
}

fn measure(line: &str) -> usize {
    console::measure_text_width(line)
}

#[cfg(test)]
mod tests {
    use super::super::beside;
    use super::*;

    #[test]
    fn the_picked_line_stays_picked_when_others_come_and_go() {
        let rows = |ids: &str| -> Vec<Row> {
            let row = |id: char| Row { id: id.to_string(), ..Row::new(format!("  {id}")) };
            ids.chars().map(row).collect()
        };
        let mut list = List::new(rows("abc"), "x close");
        list.pick(1);
        list.change(rows("bc"));
        assert_eq!((list.at, list.slid), (0, None));
        list.change(rows("zabc"));
        assert_eq!((list.at, list.slid), (2, None));
        // It went away itself: another is picked, and keys wait a moment.
        list.change(rows("zac"));
        assert_eq!(list.at, 2);
        assert!(list.slid.is_some());
        list.change(rows(""));
        assert_eq!(list.at, 0);
    }

    #[test]
    fn a_list_shows_its_picked_row_and_a_window_of_the_rest() {
        let row = |n: usize| Row::new(beside(&format!("  row {n}"), "now"));
        let mut list = List::new((0..9).map(row).collect(), "↑↓ move   esc");
        list.rows[0].top = "Here".to_owned();
        let below = [String::new(), finish(&format!("  {}", grey(&list.foot)), Surface::Plain, 20)];
        let lines = list.lines(Some(1), &below, 3, 20, Surface::Plain);
        assert_eq!(
            lines,
            [
                "   Here",
                "   row 0          now",
                " > row 1          now",
                "   row 2          now",
                "",
                "   ↑↓ move   esc"
            ]
        );
        list.rows[2].top = "There".to_owned();
        list.rows[2].is_apart = true;
        let lines = list.lines(Some(1), &below, 3, 20, Surface::Plain);
        assert_eq!(lines[2..6], [" > row 1          now", "", "   There", "   row 2          now"]);
        list.first = 6;
        let lines = list.lines(None, &[], usize::MAX, 20, Surface::Plain);
        assert_eq!(lines.len(), 12);
        list.head(&Header::new("mcp", "2 on"));
        let lines = list.lines(Some(1), &below, 3, 20, Surface::Plain);
        assert_eq!(lines[..3], [" ◆ rv mcp        2 on", "", "   row 6          now"]);
    }
}
