//! The whole window, for a screen that stays open: lines of pieces that each
//! say what they mean, drawn as often as something moves.
//!
//! A screen makes [`Line`]s for a size and knows nothing of colours. So a
//! test can read them as text.

use std::io::Write as _;
use std::time::Duration;

use console::Term;

use super::list::{Back, on, write};
use super::paint::{self, Shade, Surface};
use super::stage::frame;
use super::tty::{Key, Keys};
use super::{Mark, Tone, cut, width};

/// How a piece of a line looks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Ink {
    Plain,
    In(Tone),
    /// Lines around and between things.
    Frame,
    /// The one filled word. Without a tone it is filled with the text's own
    /// colour.
    Pill(Option<Tone>),
    /// What the person looks for.
    Found,
    Italic,
    /// Code between words, on a ground of its own.
    Code,
    /// A line of a block of code, on a fainter one.
    Block(Option<Tone>),
    /// It arrived so long ago.
    New(Duration),
    /// It is good news, since so long ago.
    Shimmer(Duration),
    /// It lives: it comes and goes a little.
    Beats,
}

/// One line of the window.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Line {
    pieces: Vec<(Ink, String)>,
    /// The picked row: where its ground begins, and how many columns it has.
    ground: Option<(usize, usize)>,
}

/// What arrives stands out for so long.
const ARRIVES: Duration = Duration::from_millis(1500);
const SHIMMERS: Duration = Duration::from_millis(1200);

impl Line {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// A line break in a line would write over the next one, and wipe it. So
    /// nothing that a terminal acts on gets into a line, wherever it came from.
    fn with(mut self, ink: Ink, text: &str) -> Self {
        if text.contains(char::is_control) {
            self.pieces.push((ink, super::plain(text)));
        } else if !text.is_empty() {
            self.pieces.push((ink, text.to_owned()));
        }
        self
    }

    pub(crate) fn plain(self, text: &str) -> Self {
        self.with(Ink::Plain, text)
    }

    pub(crate) fn tone(self, tone: Tone, text: &str) -> Self {
        self.with(Ink::In(tone), text)
    }

    pub(crate) fn bold(self, text: &str) -> Self {
        self.tone(Tone::Bold, text)
    }

    pub(crate) fn grey(self, text: &str) -> Self {
        self.tone(Tone::Grey, text)
    }

    pub(crate) fn blue(self, text: &str) -> Self {
        self.tone(Tone::Blue, text)
    }

    pub(crate) fn green(self, text: &str) -> Self {
        self.tone(Tone::Green, text)
    }

    pub(crate) fn red(self, text: &str) -> Self {
        self.tone(Tone::Red, text)
    }

    pub(crate) fn frame(self, text: &str) -> Self {
        self.with(Ink::Frame, text)
    }

    pub(crate) fn mark(self, mark: Mark) -> Self {
        match mark.parts() {
            Some((tone, mark)) => self.tone(tone, mark),
            None => self.plain(" "),
        }
    }

    /// A mark for something that is over.
    pub(crate) fn grey_mark(self, mark: Mark) -> Self {
        self.grey(mark.sign())
    }

    /// The `◆` in front of rv's name.
    pub(crate) fn head(self, tone: Tone) -> Self {
        self.tone(tone, "◆")
    }

    /// The `●` of an agent that works.
    pub(crate) fn beat(self) -> Self {
        self.with(Ink::Beats, "●")
    }

    pub(crate) fn spinner(self, since: Duration) -> Self {
        self.blue(&frame(since).to_string())
    }

    /// The bar beside the one thing that matters.
    pub(crate) fn bar(self, tone: Tone) -> Self {
        self.tone(tone, "▌")
    }

    /// In front of the picked one of a few choices.
    pub(crate) fn pointer(self) -> Self {
        self.plain("> ")
    }

    /// ` STOPPED `
    pub(crate) fn pill(self, tone: Option<Tone>, word: &str) -> Self {
        self.with(Ink::Pill(tone), &format!(" {word} "))
    }

    pub(crate) fn found(self, text: &str) -> Self {
        self.with(Ink::Found, text)
    }

    pub(crate) fn italic(self, text: &str) -> Self {
        self.with(Ink::Italic, text)
    }

    pub(crate) fn code(self, text: &str) -> Self {
        self.with(Ink::Code, text)
    }

    pub(crate) fn block(self, tone: Option<Tone>, text: &str) -> Self {
        self.with(Ink::Block(tone), text)
    }

    /// Plain text that stands out for a moment when it just arrived.
    pub(crate) fn new_since(self, since: Option<Duration>, text: &str) -> Self {
        match since.filter(|since| *since < ARRIVES) {
            Some(since) => self.with(Ink::New(since), text),
            None => self.plain(text),
        }
    }

    pub(crate) fn shimmer(self, since: Duration, text: &str) -> Self {
        self.with(Ink::Shimmer(since), text)
    }

    /// The other line behind this one.
    pub(crate) fn then(mut self, other: Self) -> Self {
        self.pieces.extend(other.pieces);
        self
    }

    /// The picked row: so many columns of it get a ground, from this one on.
    pub(crate) const fn picked(mut self, from: usize, columns: usize) -> Self {
        self.ground = Some((from, columns));
        self
    }

    pub(crate) fn width(&self) -> usize {
        self.pieces.iter().map(|(_, text)| width(text)).sum()
    }

    /// Not wider than so many columns.
    pub(crate) fn cut(self, columns: usize) -> Self {
        if self.width() <= columns {
            return self;
        }
        let mut left = columns;
        let mut pieces = Vec::new();
        for (ink, text) in self.pieces {
            if left == 0 {
                break;
            }
            let wide = width(&text);
            pieces.push((ink, if wide > left { cut(&text, left) } else { text }));
            left = left.saturating_sub(wide);
        }
        Self { pieces, ground: self.ground }
    }

    /// Exactly as wide.
    pub(crate) fn fit(self, columns: usize) -> Self {
        let line = self.cut(columns);
        let rest = columns.saturating_sub(line.width());
        line.plain(&" ".repeat(rest))
    }

    /// With the other one at the right edge. This one gives way.
    pub(crate) fn beside(self, right: Self, columns: usize) -> Self {
        match right.width() {
            0 => self.fit(columns),
            taken => self.fit(columns.saturating_sub(taken + 1)).plain(" ").then(right),
        }
    }

    /// As a test and a sheet above it read it.
    pub(crate) fn text(&self) -> String {
        self.pieces.iter().map(|(_, text)| text.as_str()).collect()
    }

    /// The same line far behind something else.
    pub(crate) fn behind(&self) -> Self {
        Self::new().frame(&self.text().replace('▌', " "))
    }

    /// The columns from `from` on, `many` of them.
    pub(crate) fn part(&self, from: usize, many: usize) -> Self {
        let mut at = 0;
        let mut part = Self::new();
        for (ink, text) in &self.pieces {
            let mut some = String::new();
            for letter in text.chars() {
                if (from..from + many).contains(&at) {
                    some.push(letter);
                }
                at += width(letter.encode_utf8(&mut [0; 4]));
            }
            part = part.with(*ink, &some);
        }
        part.fit(many)
    }

    /// As it goes to the terminal, at a moment of the clock that lets an
    /// agent's dot beat.
    fn paint(&self, on: Surface, columns: usize, clock: Duration) -> String {
        let mut line = self.clone().cut(columns);
        if let Some((from, many)) = line.ground {
            let wide = line.width().max((from + many).min(columns));
            line = line.fit(wide);
        }
        if on != Surface::Colour {
            let text: String =
                line.pieces.iter().map(|(ink, text)| unpainted(*ink, text)).collect();
            let is_picked = self.ground.is_some() && text.starts_with(' ');
            return if is_picked { format!(">{}", text.get(1..).unwrap_or("")) } else { text };
        }
        let (from, many) = line.ground.unwrap_or((0, 0));
        // Where the ground begins and ends, either can be inside of a piece.
        let (mut before, mut left) = (from, many);
        let mut out = String::new();
        for (ink, text) in &line.pieces {
            let (first, rest) = split(text, before);
            before = before.saturating_sub(width(first));
            let (over, rest) = split(rest, if before > 0 { 0 } else { left });
            left = left.saturating_sub(width(over));
            out.push_str(&painted(*ink, first, false, clock));
            out.push_str(&painted(*ink, over, true, clock));
            out.push_str(&painted(*ink, rest, false, clock));
        }
        out
    }
}

/// The text in two: so many columns, and the rest.
fn split(text: &str, columns: usize) -> (&str, &str) {
    if columns == 0 {
        return ("", text);
    }
    let is_there =
        |(at, _): &(usize, char)| text.get(..*at).is_some_and(|text| width(text) >= columns);
    text.split_at(text.char_indices().find(is_there).map_or(text.len(), |(at, _)| at))
}

/// Without colours a filled word gets brackets.
fn unpainted(ink: Ink, text: &str) -> String {
    match ink {
        Ink::Pill(_) => format!("[{}]", text.trim()),
        _ => text.to_owned(),
    }
}

fn painted(ink: Ink, text: &str, on_ground: bool, clock: Duration) -> String {
    let shade = |shade: Shade| paint::shaded(shade, on_ground, text);
    match ink {
        _ if text.is_empty() => String::new(),
        Ink::Plain => shade(Shade::Plain),
        Ink::In(tone) => shade(Shade::In(tone)),
        Ink::Frame => shade(Shade::Frame),
        Ink::Pill(tone) => shade(Shade::Pill(tone)),
        Ink::Found => shade(Shade::Found),
        Ink::Italic => shade(Shade::Italic),
        Ink::Code => shade(Shade::Code),
        Ink::Block(tone) => shade(Shade::Block(tone)),
        Ink::Beats => {
            // Down and up again in 1.8 seconds.
            let at = clock.as_millis() % 1800;
            let part = u8::try_from(at.min(1800 - at) * 100 / 900).unwrap_or(0);
            shade(Shade::Dimmed(Tone::Green, 100 - part * 2 / 3))
        }
        Ink::New(since) => {
            let is_first = since < Duration::from_millis(200);
            let shade = if is_first { Shade::In(Tone::Grey) } else { Shade::Plain };
            let is_lit = since < Duration::from_millis(1100);
            paint::shaded(shade, on_ground || is_lit, text)
        }
        Ink::Shimmer(since) => shimmer(since, on_ground, text),
    }
}

/// One faint light crosses the words once.
fn shimmer(since: Duration, on_ground: bool, text: &str) -> String {
    let bold = |text: &str| paint::shaded(Shade::In(Tone::Bold), on_ground, text);
    if since >= SHIMMERS {
        return bold(text);
    }
    let many = text.chars().count();
    let light = usize::try_from(since.as_millis()).unwrap_or(0) * (many + 4)
        / usize::try_from(SHIMMERS.as_millis()).unwrap_or(1);
    let part = |from: usize, to: usize| -> String {
        text.chars().skip(from).take(to.saturating_sub(from)).collect()
    };
    let (from, to) = (light.saturating_sub(4), light.min(many));
    let lit = paint::shaded(Shade::In(Tone::Green), on_ground, &part(from, to));
    format!("{}{lit}{}", bold(&part(0, from)), bold(&part(to, many)))
}

/// A whole window as somebody without colours sees it.
#[cfg(test)]
pub(crate) fn still(lines: &[Line], columns: usize) -> String {
    let paint = |line: &Line| line.paint(Surface::Plain, columns, Duration::ZERO);
    lines.iter().map(|line| format!("{}\n", paint(line).trim_end())).collect()
}

/// The person's window while a screen has it.
pub(crate) struct Window {
    keys: Keys,
    shown: Vec<String>,
    size: (usize, usize),
    /// After the keys: the window comes back last.
    _back: Back,
}

impl Window {
    /// `None` without a terminal to draw in.
    pub(crate) fn open() -> Option<Self> {
        let mut keys = Keys::open()?.every();
        keys.mark_pastes();
        // It asks the terminal, and that must not wait for the first drawing.
        paint::ready();
        Some(Self { keys, shown: Vec::new(), size: (0, 0), _back: Back::later() })
    }

    /// Columns and rows.
    pub(crate) fn size() -> (usize, usize) {
        let size = Term::stdout().size_checked();
        size.map_or((80, 24), |(rows, columns)| (usize::from(columns), usize::from(rows)))
    }

    /// Shows these lines. Only what differs from the last ones is written.
    pub(crate) fn draw(&mut self, lines: &[Line], clock: Duration) {
        let size = Self::size();
        let is_new = size != self.size;
        self.size = size;
        let mut text = String::from("\x1b[?2026h");
        if is_new {
            self.shown.clear();
            text.push_str("\x1b[2J");
        }
        for (at, line) in lines.iter().enumerate().take(size.1) {
            let line = line.paint(on(), size.0, clock);
            if self.shown.get(at) != Some(&line) {
                text.push_str(&format!("\x1b[{};1H\x1b[0m{line}\x1b[0m\x1b[K", at + 1));
            }
            match self.shown.get_mut(at) {
                Some(old) => *old = line,
                None => self.shown.push(line),
            }
        }
        text.push_str("\x1b[?2026l");
        write(&text);
    }

    /// The next key, or `None` after a tenth of a second.
    pub(crate) fn next(&mut self) -> Option<Key> {
        self.keys.next()
    }
}

/// Puts a text where the person can paste it from. Whether that worked, where
/// one can tell.
pub(crate) fn copy(text: &str) -> bool {
    if cfg!(target_os = "macos") {
        use std::process::{Command, Stdio};
        let mut program = Command::new("/usr/bin/pbcopy");
        let started = program.stdin(Stdio::piped()).stdout(Stdio::null()).spawn();
        return started.is_ok_and(|mut child| {
            let given = child.stdin.take().map(|mut pipe| pipe.write_all(text.as_bytes()));
            given.is_some_and(|given| given.is_ok()) && child.wait().is_ok_and(|end| end.success())
        });
    }
    // The terminal does it, also over a slow line.
    write(&format!("\x1b]52;c;{}\x07", base64(text.as_bytes())));
    true
}

fn base64(bytes: &[u8]) -> String {
    const LETTERS: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for three in bytes.chunks(3) {
        let number = three.iter().fold(0_u32, |all, byte| all << 8 | u32::from(*byte));
        let number = number << (8 * (3 - three.len()));
        for at in 0..4 {
            let letter = LETTERS.get((number >> (18 - 6 * at) & 63) as usize);
            let letter = letter.filter(|_| at <= three.len()).map_or('=', |byte| char::from(*byte));
            out.push(letter);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_gives_way_to_what_stands_at_its_right() {
        let line = Line::new().plain("git push --force ").bold("origin main");
        let right = Line::new().red("stopped");
        assert_eq!(line.clone().beside(right.clone(), 24).text(), "git push --forc… stopped");
        assert_eq!(line.clone().beside(right, 40).width(), 40);
        assert_eq!(line.clone().part(4, 6).text(), "push -");
        assert_eq!(line.cut(18).text(), "git push --force …");
        assert_eq!(Line::new().plain("日本語").cut(5).width(), 5);
    }

    #[test]
    fn a_line_stays_one_line() {
        let line = Line::new().plain("Wrote set -eu\ncd shop").grey("\u{1b}[2K\r");
        let text = line.text();
        assert!(!text.contains(char::is_control), "{text:?}");
        assert!(text.starts_with("Wrote set -eu ⏎ cd shop"), "{text:?}");
    }

    #[test]
    fn without_colours_the_words_say_it() {
        let paint = |line: &Line| line.paint(Surface::Plain, 40, Duration::ZERO);
        let line = Line::new().plain(" ").pill(Some(Tone::Red), "STOPPED").grey(" 4m ago");
        assert_eq!(paint(&line), " [STOPPED] 4m ago");
        assert_eq!(paint(&line.picked(0, 20)), ">[STOPPED] 4m ago   ");
    }

    #[test]
    fn the_ground_ends_where_the_list_does() {
        let line = Line::new().plain(" one").grey(" two three").picked(0, 6);
        let painted = line.paint(Surface::Colour, 40, Duration::ZERO);
        assert_eq!(console::strip_ansi_codes(&painted), " one two three");
        assert!(painted.contains(" t\u{1b}[0m"), "{painted:?}");
    }

    #[test]
    fn a_text_goes_to_the_terminals_clipboard() {
        for (text, code) in [("", ""), ("a", "YQ=="), ("ab", "YWI="), ("git", "Z2l0")] {
            assert_eq!(base64(text.as_bytes()), code);
        }
    }
}
