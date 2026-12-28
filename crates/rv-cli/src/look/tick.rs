//! A list that comes ticked the way rv suggests, and a one-key question.
//!
//! ```text
//! ? Which servers should every agent and box get?
//!   Found in your apps, picked · space select, enter confirm, a toggle all
//! ❯◉ Linear             Claude, Cursor · you sign in once
//!  ◯ Postgres           ~/shop/.mcp.json · look before you add it
//! ```
//!
//! Once answered, the question stays on its line with the answer in grey,
//! and the rows go away. A long list shows one row per place: space ticks
//! the whole place, → opens it, and typing searches all of them.

use std::io::Write as _;

use console::{Term, measure_text_width, truncate_str};

use super::ask::question;
use super::paint::{Tone, columns, finish, finish_within, surface};
use super::tty::{Cursor, Key, Keys};
use super::{blue, green, grey, pad, paint, say};

/// More rows than this, and in more than one place, and the list shows the
/// places.
const FLAT: usize = 12;
/// Rows that show at once.
const SHOWN: usize = 8;
/// The column of names: as wide as the longest, between these.
const NAME: (usize, usize) = (19, 30);
const PLACE: usize = 22;

/// One row.
#[derive(Debug, Clone)]
pub(crate) struct Tick {
    pub(crate) name: String,
    pub(crate) note: String,
    pub(crate) on: bool,
    /// Where it is: `In Claude`. Rows of a place stand together.
    pub(crate) place: String,
}

/// A place with its rows, in the list of places.
struct Place {
    name: String,
    note: String,
    rows: Vec<usize>,
}

/// How a list or a question is answered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Answer {
    /// A person, on the terminal.
    Asked,
    /// What rv suggests, and nobody is asked: `--yes`.
    Suggested,
}

/// Asks which rows to take. `None` when the person left.
/// `unit` is what a row is, many of them: `servers`.
pub(crate) fn ticks(
    ask: &str,
    hint: &str,
    rows: &mut [Tick],
    places: &[(String, String)],
    unit: &str,
    how: Answer,
) -> Option<()> {
    if how == Answer::Suggested {
        answered(ask, &picked(ask, rows));
        return Some(());
    }
    let mut keys = Keys::open()?;
    keys.forget_typed();
    keys.mark_pastes();
    let mut list = Open::new(ask, hint, rows, places);
    list.unit = unit;
    list.draw();
    let is_done = loop {
        let Some(key) = keys.next() else { continue };
        match list.press(key) {
            Pressed::Again => list.draw(),
            Pressed::Done => break true,
            Pressed::Left => break false,
        }
    };
    list.clear();
    drop(keys);
    let answer = match (is_done, list.places.is_empty()) {
        (false, _) => "stopped".to_owned(),
        (true, true) => picked(ask, list.rows),
        (true, false) => list.count(),
    };
    answered(ask, &answer);
    is_done.then_some(())
}

/// The rows once, for a program or an agent: nothing is asked.
pub(crate) fn print_ticks(ask: &str, rows: &[Tick]) {
    let wide = name_column(rows);
    say(&question(ask));
    for row in rows {
        let mark = if row.on { "◉" } else { "◯" };
        say(&format!("  {mark} {}{}", column(&row.name, wide), grey(&row.note)));
    }
}

/// `(Y/n)`: one key, and the answer stays on the line. `None` when the person
/// left.
pub(crate) fn yes_or_no(ask: &str, usual: bool, how: Answer) -> Option<bool> {
    let word = |yes: bool| if yes { "yes" } else { "no" };
    if how == Answer::Suggested {
        answered(ask, word(usual));
        return Some(usual);
    }
    let Some(mut keys) = Keys::open() else {
        answered(ask, word(usual));
        return Some(usual);
    };
    keys.forget_typed();
    keys.mark_pastes();
    let cursor = Cursor::show();
    let tail = if usual { "(Y/n)" } else { "(y/N)" };
    // A long question goes on below itself, and its end stays in sight.
    let on = surface(&std::io::stdout());
    let lines =
        finish_within(&format!("{}  {}", question(ask), grey(tail)), on, columns(&Term::stdout()));
    write(&format!("\r\x1b[K{}", lines.join("\r\n")));
    let answer = loop {
        match keys.next() {
            Some(Key::Letter('y' | 'Y')) => break Some(true),
            Some(Key::Letter('n' | 'N')) => break Some(false),
            Some(Key::Enter) => break Some(usual),
            Some(Key::Leave) => break None,
            _ => {}
        }
    };
    drop((keys, cursor));
    match lines.len() {
        0 | 1 => write("\r\x1b[J"),
        many => write(&format!("\x1b[{}A\r\x1b[J", many - 1)),
    }
    answered(ask, answer.map_or("stopped", word));
    answer
}

/// `? Which servers…  Linear, Notion and 3 more`
fn answered(ask: &str, answer: &str) {
    say(&format!("{}  {}", question(ask), grey(answer)));
}

/// How wide the names stand: the longest and two spaces, and a name too
/// long for the most is cut with one space left after it.
fn name_column(rows: &[Tick]) -> usize {
    let longest = rows.iter().map(|row| measure_text_width(&row.name)).max().unwrap_or(0);
    (longest + 2).clamp(NAME.0, NAME.1)
}

/// A name in its column, with a space after it however long it is.
fn column(name: &str, wide: usize) -> String {
    format!("{} ", pad(name, wide.saturating_sub(1)))
}

/// The picked names, as many as fit beside the question.
fn picked(ask: &str, rows: &[Tick]) -> String {
    let names: Vec<&str> = rows.iter().filter(|row| row.on).map(|row| row.name.as_str()).collect();
    if names.is_empty() {
        return "none".to_owned();
    }
    let room = columns(&Term::stdout()).saturating_sub(measure_text_width(ask) + 6);
    let said = |many: usize| {
        let shown = names.iter().take(many).copied().collect::<Vec<_>>().join(", ");
        match names.len().saturating_sub(many) {
            0 => shown,
            more => format!("{shown} and {more} more"),
        }
    };
    let fits = (1..=names.len()).rev().find(|many| measure_text_width(&said(*many)) <= room);
    said(fits.unwrap_or(1))
}

enum Pressed {
    Again,
    Done,
    Left,
}

/// A list on the screen.
struct Open<'a> {
    ask: &'a str,
    hint: &'a str,
    rows: &'a mut [Tick],
    /// Empty when the rows are few.
    places: Vec<Place>,
    /// The place that is open.
    inside: Option<usize>,
    find: String,
    at: usize,
    top: usize,
    painted: usize,
    unit: &'a str,
    /// The terminal's rows: the list never needs more.
    height: usize,
}

impl<'a> Open<'a> {
    fn new(ask: &'a str, hint: &'a str, rows: &'a mut [Tick], notes: &[(String, String)]) -> Self {
        let mut places: Vec<Place> = Vec::new();
        for (at, row) in rows.iter().enumerate() {
            match places.iter_mut().find(|place| place.name == row.place) {
                Some(place) => place.rows.push(at),
                None => {
                    let note = notes.iter().find(|(name, _)| *name == row.place);
                    let note = note.map(|(_, note)| note.clone()).unwrap_or_default();
                    places.push(Place { name: row.place.clone(), note, rows: vec![at] });
                }
            }
        }
        if rows.len() <= FLAT || places.len() < 2 {
            places.clear();
        }
        Self {
            ask,
            hint,
            rows,
            places,
            inside: None,
            find: String::new(),
            at: 0,
            top: 0,
            painted: 0,
            unit: "",
            height: Term::stdout().size_checked().map_or(24, |(height, _)| usize::from(height)),
        }
    }

    /// `12 of 100`
    fn count(&self) -> String {
        let on = self.rows.iter().filter(|row| row.on).count();
        format!("{on} of {}", self.rows.len())
    }

    /// What the cursor moves over: places, or rows.
    fn shown(&self) -> Vec<Item> {
        if !self.find.is_empty() {
            let lower = self.find.to_lowercase();
            let has = |row: &&Tick| row.name.to_lowercase().contains(&lower);
            let found = self.rows.iter().enumerate().filter(|(_, row)| has(row));
            return found.map(|(at, _)| Item::Row(at)).collect();
        }
        match (self.places.is_empty(), self.inside) {
            (true, _) => (0..self.rows.len()).map(Item::Row).collect(),
            (false, Some(place)) => {
                let rows = self.places.get(place).map(|place| place.rows.clone());
                rows.unwrap_or_default().into_iter().map(Item::Row).collect()
            }
            (false, None) => (0..self.places.len()).map(Item::Place).collect(),
        }
    }

    fn press(&mut self, key: Key) -> Pressed {
        let shown = self.shown();
        match key {
            Key::Enter => return Pressed::Done,
            Key::Leave => return Pressed::Left,
            Key::Down => self.at = (self.at + 1).min(shown.len().saturating_sub(1)),
            Key::Up => self.at = self.at.saturating_sub(1),
            Key::Letter(' ') => match shown.get(self.at) {
                Some(Item::Row(at)) => {
                    if let Some(row) = self.rows.get_mut(*at) {
                        row.on = !row.on;
                    }
                }
                Some(Item::Place(at)) => {
                    let rows = self.places.get(*at).map(|place| place.rows.clone());
                    let rows = rows.unwrap_or_default();
                    let on = !rows.iter().all(|at| self.rows.get(*at).is_some_and(|row| row.on));
                    for at in rows {
                        if let Some(row) = self.rows.get_mut(at) {
                            row.on = on;
                        }
                    }
                }
                None => {}
            },
            Key::Letter('a') if self.places.is_empty() => {
                let on = !self.rows.iter().all(|row| row.on);
                self.rows.iter_mut().for_each(|row| row.on = on);
            }
            Key::Right if self.find.is_empty() && self.inside.is_none() => {
                if let Some(Item::Place(at)) = shown.get(self.at) {
                    self.inside = Some(*at);
                    (self.at, self.top) = (0, 0);
                }
            }
            Key::Left if !self.find.is_empty() || self.inside.is_some() => {
                if self.find.is_empty() {
                    self.at = self.inside.take().unwrap_or(0);
                } else {
                    self.find.clear();
                    self.at = 0;
                }
                self.top = 0;
            }
            Key::Back => {
                self.find.pop();
                (self.at, self.top) = (0, 0);
            }
            Key::Letter(letter) if !self.places.is_empty() && letter.is_alphanumeric() => {
                self.find.push(letter);
                (self.at, self.top) = (0, 0);
            }
            _ => {}
        }
        Pressed::Again
    }

    /// How many rows show at once. Beside them stand the question, the keys,
    /// `↓ N more` and the line that the cursor waits on, and it goes up over
    /// all of them again.
    fn at_once(&self) -> usize {
        let room = self.height.saturating_sub(4).max(1);
        if self.places.is_empty() { room } else { SHOWN.min(room) }
    }

    fn lines(&mut self) -> Vec<String> {
        let shown = self.shown();
        let at_once = self.at_once();
        self.at = self.at.min(shown.len().saturating_sub(1));
        if self.at < self.top {
            self.top = self.at;
        }
        if self.at >= self.top + at_once {
            self.top = self.at + 1 - at_once;
        }
        let is_big = !self.places.is_empty();
        let wide = name_column(self.rows);
        let mut head = question(self.ask);
        if !self.find.is_empty() {
            head = format!("{head}  {}", blue(&self.find));
        } else if let Some(place) = self.inside.and_then(|at| self.places.get(at)) {
            head = format!("{head}  {}", grey(&format!("› {}", place.name)));
        }
        let keys = if !is_big {
            format!("{} · space select, enter confirm, a toggle all", self.hint)
        } else {
            let on = self.rows.iter().filter(|row| row.on).count();
            let back =
                if self.find.is_empty() && self.inside.is_none() { "→ open" } else { "← back" };
            format!(
                "{} found, {on} picked · type to search, space select, {back}, enter confirm",
                self.rows.len()
            )
        };
        let room = columns(&Term::stdout()).saturating_sub(2);
        let keys = if measure_text_width(&keys) > room {
            keys.split_once(" · ").map_or(keys.clone(), |(_, keys)| keys.to_owned())
        } else {
            keys
        };
        let mut lines = vec![head, format!("  {}", grey(&keys))];
        let window = shown.iter().enumerate().skip(self.top).take(at_once);
        for (at, item) in window {
            let is_here = at == self.at;
            let cursor = if is_here { blue("❯") } else { " ".to_owned() };
            let named = |name: &str, wide: usize| {
                let name = column(name, wide);
                if is_here { blue(&name) } else { name }
            };
            lines.push(match item {
                Item::Row(at) => {
                    let Some(row) = self.rows.get(*at) else { continue };
                    let mark = if row.on { green("◉") } else { grey("◯") };
                    format!("{cursor}{mark} {}{}", named(&row.name, wide), grey(&row.note))
                }
                Item::Place(at) => {
                    let Some(place) = self.places.get(*at) else { continue };
                    let on = place
                        .rows
                        .iter()
                        .filter(|at| self.rows.get(**at).is_some_and(|row| row.on));
                    let on = on.count();
                    let mark = match on {
                        0 => grey("◯"),
                        _ if on == place.rows.len() => green("◉"),
                        _ => paint(Tone::Amber, "◐"),
                    };
                    let many = place.rows.len();
                    let one = self.unit.strip_suffix('s').unwrap_or(self.unit);
                    let size =
                        pad(&format!("{many} {}", if many == 1 { one } else { self.unit }), 13);
                    format!(
                        "{cursor}{mark} {}{size}{}",
                        named(&place.name, PLACE),
                        grey(&place.note)
                    )
                }
            });
        }
        let left = shown.len().saturating_sub(self.top + at_once);
        if left > 0 {
            lines.push(format!("  {}", grey(&format!("↓ {left} more"))));
        } else if shown.is_empty() {
            lines.push(format!("  {}", grey("Nothing has that in its name.")));
        }
        lines
    }

    fn draw(&mut self) {
        let on = surface(&std::io::stdout());
        let width = columns(&Term::stdout());
        let lines = self.lines();
        let mut text = self.up();
        for line in &lines {
            let line = finish(line, on, width);
            let line = truncate_str(&line, width + 1, "…");
            text.push_str(&format!("{line}\r\n"));
        }
        self.painted = lines.len();
        write(&text);
    }

    /// Back to where the list began, with nothing below.
    fn up(&self) -> String {
        if self.painted == 0 {
            "\r\x1b[J".to_owned()
        } else {
            format!("\x1b[{}A\r\x1b[J", self.painted)
        }
    }

    fn clear(&mut self) {
        write(&self.up());
        self.painted = 0;
    }
}

#[derive(Debug, Clone, Copy)]
enum Item {
    Row(usize),
    Place(usize),
}

fn write(text: &str) {
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(text.as_bytes()).and_then(|()| out.flush());
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rows(many: usize) -> Vec<Tick> {
        (0..many)
            .map(|at| Tick {
                name: format!("server{at}"),
                note: String::new(),
                on: at % 2 == 0,
                place: if at < many / 2 { "In Claude".to_owned() } else { "In Cursor".to_owned() },
            })
            .collect()
    }

    #[test]
    fn few_rows_show_as_they_are_and_space_ticks_one() {
        let mut all = rows(4);
        let mut list = Open::new("Which?", "Found", &mut all, &[]);
        let lines = list.lines();
        assert_eq!(lines.len(), 6, "{lines:?}");
        assert!(console::strip_ansi_codes(&lines[2]).starts_with("❯◉ server0"), "{lines:?}");
        list.press(Key::Down);
        list.press(Key::Letter(' '));
        assert!(list.rows[1].on);
        list.press(Key::Letter('a'));
        assert!(list.rows.iter().all(|row| row.on));
    }

    #[test]
    fn many_rows_show_their_places_and_open_and_search() {
        let mut all = rows(40);
        let notes = [("In Claude".to_owned(), "12 want a sign-in".to_owned())];
        let mut list = Open::new("Which?", "Found", &mut all, &notes);
        let lines = list.lines();
        assert_eq!(lines.len(), 4, "{lines:?}");
        assert!(console::strip_ansi_codes(&lines[2]).contains("In Claude"), "{lines:?}");
        assert!(console::strip_ansi_codes(&lines[2]).ends_with("12 want a sign-in"), "{lines:?}");
        // The whole place.
        list.press(Key::Letter(' '));
        assert!(list.rows[..20].iter().all(|row| row.on));
        list.press(Key::Right);
        let lines = list.lines();
        assert_eq!(lines.len(), 2 + SHOWN + 1, "{lines:?}");
        assert!(console::strip_ansi_codes(&lines[10]).contains("↓ 12 more"), "{lines:?}");
        list.press(Key::Left);
        for letter in "server3".chars() {
            list.press(Key::Letter(letter));
        }
        assert_eq!(list.shown().len(), 11, "server3 and server30 to 39");
        assert_eq!(list.count(), "30 of 40");
    }

    /// 40 servers all in Claude are one place: no places, but a window.
    #[test]
    fn a_long_list_in_one_place_fits_the_terminal() {
        for height in [24, 12] {
            let mut all = rows(40);
            all.iter_mut().for_each(|row| row.place = "In Claude".to_owned());
            let mut list = Open::new("Which?", "Found", &mut all, &[]);
            list.height = height;
            let lines = list.lines();
            assert_eq!(lines.len(), height - 1, "{lines:?}");
            let more = 40 - (height - 4);
            let last = console::strip_ansi_codes(&lines[height - 2]).to_string();
            assert!(last.contains(&format!("↓ {more} more")), "{lines:?}");
            for _ in 0..39 {
                list.press(Key::Down);
            }
            let lines = list.lines();
            assert_eq!(lines.len(), height - 2, "{lines:?}");
            let last = console::strip_ansi_codes(&lines[height - 3]).to_string();
            assert!(last.starts_with("❯◯ server39"), "{lines:?}");
        }
    }

    #[test]
    fn a_long_name_gets_its_room_and_a_space() {
        let mut all = rows(2);
        all[0].name = "SUPABASE_ACCESS_TOKEN".to_owned();
        all[0].note = "Supabase".to_owned();
        assert!(
            console::strip_ansi_codes(&column(&all[0].name, name_column(&all)))
                .ends_with("TOKEN  ")
        );
        all[0].name = "A_NAME_THAT_IS_FAR_TOO_LONG_TO_SHOW".to_owned();
        let shown = column(&all[0].name, name_column(&all));
        assert!(shown.ends_with("… "), "{shown}");
        assert_eq!(measure_text_width(&shown), NAME.1);
    }

    #[test]
    fn the_answer_names_as_many_as_fit() {
        let all = rows(30);
        let said = picked("Which servers should every agent and box get?", &all);
        assert!(said.starts_with("server0, server2") && said.contains(" more"), "{said}");
        assert_eq!(picked("Which?", &rows(1)), "server0");
        assert_eq!(picked("Which?", &[]), "none");
    }
}
