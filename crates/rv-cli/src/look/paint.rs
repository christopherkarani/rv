//! Colours, and what becomes of a line on a terminal, on one without colours
//! and in a pipe.
//!
//! A screen writes each line once, with colours and with the three signs
//! below. [`finish`] turns it into what the reader can use.

use std::sync::OnceLock;
use std::time::Duration;

use anstyle::{Ansi256Color, AnsiColor, Color, RgbColor, Style};
use console::{Term, measure_text_width, strip_ansi_codes, truncate_str};

use super::tty;

/// Where a filled verdict starts and ends. On a terminal without colours it
/// gets brackets, and in a pipe nothing.
const PILL: (char, char) = ('\u{e000}', '\u{e001}');
/// What follows stands at the right edge.
const RIGHT: char = '\u{e002}';
/// A spinner's place in a row of a list.
pub(crate) const SPINNER: char = '\u{e003}';
/// Where the text behind a label starts. In a narrow window it goes on there.
pub(super) const TEXT: char = '\u{e004}';

/// The signs of this file. A file name must not hold one.
pub(super) const fn is_sign(c: char) -> bool {
    matches!(c, '\u{e000}'..='\u{e004}')
}

/// A screen is this wide, or as wide as a narrower window.
const WIDTH: usize = 80;

/// On a terminal every line of rv starts one column in, away from the edge
/// of the window. A pipe gets no margin, and what fills a whole window has it
/// in its own lines.
pub(super) const MARGIN: &str = " ";

/// The margin as this reader gets it.
pub(super) const fn margin(on: Surface) -> &'static str {
    match on {
        Surface::Pipe => "",
        Surface::Colour | Surface::Plain => MARGIN,
    }
}

/// A colour, by what it says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Tone {
    /// It works.
    Green,
    /// It was stopped, or it failed.
    Red,
    /// It needs the person.
    Amber,
    /// It can be typed, or it can come back.
    Blue,
    /// Beside the point.
    Grey,
    /// The text's own colour, heavier.
    Bold,
}

/// How many colours the terminal has, and whether it is light.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Palette {
    depth: Depth,
    is_light: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Depth {
    True,
    Two56,
    Sixteen,
}

impl Palette {
    fn now() -> Self {
        static NOW: OnceLock<Palette> = OnceLock::new();
        *NOW.get_or_init(|| {
            let says = |name: &str, what: &[&str]| {
                std::env::var(name).is_ok_and(|value| what.iter().any(|w| value.contains(w)))
            };
            let depth = if says("COLORTERM", &["truecolor", "24bit"]) {
                Depth::True
            } else if says("TERM", &["256color"]) {
                Depth::Two56
            } else {
                Depth::Sixteen
            };
            // Sixteen colours are the person's own, and fit their background.
            let is_seen = surface(&std::io::stdout()) == Surface::Colour
                || surface(&std::io::stderr()) == Surface::Colour;
            let is_light = depth != Depth::Sixteen && is_seen && tty::is_light();
            Self { depth, is_light }
        })
    }

    const fn colour(self, tone: Tone) -> Option<Color> {
        // Dark and light, and the nearest of 256 and of sixteen.
        let (dark, light, near, basic) = match tone {
            Tone::Green => ((69, 212, 131), (16, 125, 56), (78, 28), AnsiColor::Green),
            Tone::Red => ((255, 99, 105), (203, 42, 47), (203, 160), AnsiColor::Red),
            Tone::Amber => ((255, 178, 36), (163, 82, 0), (214, 130), AnsiColor::Yellow),
            Tone::Blue => ((82, 168, 255), (0, 98, 209), (75, 26), AnsiColor::Blue),
            Tone::Grey => ((140, 140, 140), (107, 107, 107), (245, 242), AnsiColor::BrightBlack),
            Tone::Bold => return None,
        };
        Some(match self.depth {
            Depth::True => {
                let (r, g, b) = if self.is_light { light } else { dark };
                Color::Rgb(RgbColor(r, g, b))
            }
            Depth::Two56 => {
                Color::Ansi256(Ansi256Color(if self.is_light { near.1 } else { near.0 }))
            }
            Depth::Sixteen => Color::Ansi(basic),
        })
    }

    /// Lines around and between things: only just there.
    const fn frame(self) -> Color {
        match (self.depth, self.is_light) {
            (Depth::True, false) => Color::Rgb(RgbColor(61, 61, 64)),
            (Depth::True, true) => Color::Rgb(RgbColor(201, 201, 201)),
            (Depth::Two56, false) => Color::Ansi256(Ansi256Color(238)),
            (Depth::Two56, true) => Color::Ansi256(Ansi256Color(251)),
            (Depth::Sixteen, _) => Color::Ansi(AnsiColor::BrightBlack),
        }
    }

    /// A colour on its way to the background. With fewer colours there is
    /// only on and off.
    fn dimmed(self, tone: Tone, percent: u8) -> Option<Color> {
        match self.colour(tone) {
            Some(Color::Rgb(RgbColor(r, g, b))) => {
                let back = if self.is_light { 255 } else { 11 };
                let mix = |part: u8| {
                    let mixed = u16::from(part) * u16::from(percent)
                        + back * (100 - u16::from(percent.min(100)));
                    u8::try_from(mixed / 100).unwrap_or(part)
                };
                Some(Color::Rgb(RgbColor(mix(r), mix(g), mix(b))))
            }
            _ if percent < 50 => Some(self.frame()),
            colour => colour,
        }
    }

    /// Below the row that is picked.
    const fn picked(self) -> Style {
        let back = match (self.depth, self.is_light) {
            (Depth::True, false) => Color::Rgb(RgbColor(35, 35, 38)),
            (Depth::True, true) => Color::Rgb(RgbColor(238, 238, 238)),
            (Depth::Two56, false) => Color::Ansi256(Ansi256Color(235)),
            (Depth::Two56, true) => Color::Ansi256(Ansi256Color(255)),
            (Depth::Sixteen, _) => return Style::new().invert(),
        };
        Style::new().bg_color(Some(back))
    }

    /// Below a block of code: fainter than below the picked row.
    const fn block(self) -> Style {
        let back = match (self.depth, self.is_light) {
            (Depth::True, false) => Color::Rgb(RgbColor(21, 21, 23)),
            (Depth::True, true) => Color::Rgb(RgbColor(246, 246, 246)),
            (Depth::Two56, false) => Color::Ansi256(Ansi256Color(233)),
            (Depth::Two56, true) => Color::Ansi256(Ansi256Color(255)),
            // Its indent has to do.
            (Depth::Sixteen, _) => return Style::new(),
        };
        Style::new().bg_color(Some(back))
    }

    /// Below code between words.
    const fn code(self) -> Style {
        match self.depth {
            // Turned around it would shout.
            Depth::Sixteen => Style::new().bold(),
            _ => self.picked(),
        }
    }

    /// On a filled verdict.
    const fn on_pill(self) -> Color {
        match (self.depth, self.is_light) {
            (Depth::True, false) => Color::Rgb(RgbColor(11, 11, 12)),
            (Depth::True, true) => Color::Rgb(RgbColor(255, 255, 255)),
            (Depth::Two56, true) => Color::Ansi256(Ansi256Color(231)),
            (Depth::Two56, false) => Color::Ansi256(Ansi256Color(232)),
            (Depth::Sixteen, _) => Color::Ansi(AnsiColor::Black),
        }
    }
}

/// How a piece of a full window is drawn.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Shade {
    Plain,
    In(Tone),
    /// Not all of the colour, in percent.
    Dimmed(Tone, u8),
    Frame,
    Pill(Option<Tone>),
    Found,
    Italic,
    Code,
    Block(Option<Tone>),
}

/// Looks at the terminal once, before something is drawn in it.
pub(super) fn ready() {
    let _ = Palette::now();
}

/// Text of a full window, on the ground of the picked row or on none.
pub(super) fn shaded(shade: Shade, on_ground: bool, text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    let palette = Palette::now();
    let style = if on_ground { palette.picked() } else { Style::new() };
    let style = match shade {
        Shade::Plain | Shade::In(Tone::Bold) | Shade::Dimmed(Tone::Bold, _) => {
            if shade == Shade::Plain { style } else { style.bold() }
        }
        Shade::In(tone) => style.fg_color(palette.colour(tone)),
        Shade::Dimmed(tone, percent) => style.fg_color(palette.dimmed(tone, percent)),
        Shade::Frame => style.fg_color(Some(palette.frame())),
        Shade::Pill(Some(tone)) => {
            Style::new().bold().bg_color(palette.colour(tone)).fg_color(Some(palette.on_pill()))
        }
        // The text's own colour behind it, whichever that is.
        Shade::Pill(None) => Style::new().bold().invert(),
        Shade::Italic => style.italic(),
        Shade::Code => palette.code(),
        Shade::Block(tone) => palette.block().fg_color(tone.and_then(|tone| palette.colour(tone))),
        Shade::Found => style.bold().underline().fg_color(palette.colour(Tone::Amber)),
    };
    format!("{style}{text}{style:#}")
}

/// Text in a colour. Colours do not nest: put the pieces side by side.
pub(crate) fn paint(tone: Tone, text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    let style = match Palette::now().colour(tone) {
        Some(colour) => Style::new().fg_color(Some(colour)),
        None => Style::new().bold(),
    };
    format!("{style}{text}{style:#}")
}

pub(crate) fn grey(text: &str) -> String {
    paint(Tone::Grey, text)
}

/// Grey words with a light that goes over them again and again, from left to
/// right. With sixteen colours there is no light.
pub(super) fn shine(text: &str, since: Duration) -> String {
    const PER_LETTER: u128 = 42;
    /// How far the light reaches to each side.
    const REACH: usize = 6;
    /// The steps from grey to the text's own colour, in 256 colours.
    const DARK: [u8; 4] = [245, 248, 251, 255];
    const LIGHT: [u8; 4] = [242, 239, 236, 233];
    let palette = Palette::now();
    if palette.depth == Depth::Sixteen {
        return grey(text);
    }
    let all = text.chars().count() + 2 * REACH + 2;
    let at = usize::try_from(since.as_millis() / PER_LETTER).unwrap_or(0) % all;
    let near = |letter: usize| REACH.saturating_sub((letter + REACH).abs_diff(at));
    let colour = |near: usize| {
        let mix = |from: usize, to: usize| {
            u8::try_from((from * (REACH - near) + to * near) / REACH).unwrap_or(u8::MAX)
        };
        if palette.depth == Depth::Two56 {
            let steps = if palette.is_light { LIGHT } else { DARK };
            let step = steps.get(near * 3 / REACH).copied().unwrap_or(steps[0]);
            return Color::Ansi256(Ansi256Color(step));
        }
        let grey = if palette.is_light { mix(107, 17) } else { mix(140, 245) };
        Color::Rgb(RgbColor(grey, grey, grey))
    };
    let mut done = String::new();
    let mut last = None;
    for (letter, c) in text.chars().enumerate() {
        let colour = Some(colour(near(letter)));
        if last != colour {
            done.push_str(&Style::new().fg_color(colour).to_string());
            last = colour;
        }
        done.push(c);
    }
    format!("{done}{}", anstyle::Reset)
}

pub(crate) fn blue(text: &str) -> String {
    paint(Tone::Blue, text)
}

pub(crate) fn green(text: &str) -> String {
    paint(Tone::Green, text)
}

pub(crate) fn red(text: &str) -> String {
    paint(Tone::Red, text)
}

pub(crate) fn bold(text: &str) -> String {
    paint(Tone::Bold, text)
}

/// The one filled word of a screen: ` STOPPED `.
pub(super) fn pill(tone: Tone, word: &str) -> String {
    let palette = Palette::now();
    let style =
        Style::new().bold().bg_color(palette.colour(tone)).fg_color(Some(palette.on_pill()));
    format!("{style}{}{word}{}{style:#}", PILL.0, PILL.1)
}

/// Puts a short text at the right edge. The left one gives way when both do
/// not fit. In a pipe they stand next to each other, whole.
pub(crate) fn beside(left: &str, right: &str) -> String {
    format!("{left}{RIGHT}{right}")
}

/// What reads a line.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Surface {
    Colour,
    /// A terminal of a person who wants no colours, or that has none.
    Plain,
    /// A program, a file or an agent.
    Pipe,
}

pub(super) fn surface<S: anstream::stream::RawStream>(stream: &S) -> Surface {
    if !stream.is_terminal() {
        // `CLICOLOR_FORCE` is for people who page a screen.
        return match std::env::var("CLICOLOR_FORCE") {
            Ok(force) if force != "0" => Surface::Colour,
            _ => Surface::Pipe,
        };
    }
    match anstream::AutoStream::choice(stream) {
        anstream::ColorChoice::Never => Surface::Plain,
        _ => Surface::Colour,
    }
}

/// How many columns a screen has for its text in this window: the margin is
/// not in them.
pub(super) fn columns(term: &Term) -> usize {
    let width = term.size_checked().map_or(WIDTH, |(_, width)| usize::from(width));
    width.clamp(24, WIDTH) - MARGIN.len()
}

/// The same line, or more than one in a window that is too narrow for it: a
/// terminal would break it in the middle of a word.
pub(super) fn finish_all(line: &str, on: Surface, term: &Term) -> Vec<String> {
    let width = term.size_checked().map_or(usize::MAX, |(_, width)| usize::from(width));
    fold(line, on, columns(term), width.max(24))
}

/// The same where nothing may be wider than a screen.
pub(super) fn finish_within(line: &str, on: Surface, columns: usize) -> Vec<String> {
    fold(line, on, columns, columns + margin(on).len())
}

fn fold(line: &str, on: Surface, columns: usize, width: usize) -> Vec<String> {
    let done = finish(line, on, columns);
    if on == Surface::Pipe || line.contains(RIGHT) || measure_text_width(&done) <= width {
        return vec![done];
    }
    let text = strip_ansi_codes(&done);
    let indent = text.chars().take_while(|c| *c == ' ').count();
    let first: String = text.trim_start().chars().take(2).collect();
    // `▌ text` goes on with a bar, and `✓ text` below its text.
    let bar = first.starts_with('▌').then(|| done.split_once('▌')).flatten();
    let bar = bar.map(|(before, _)| match on {
        Surface::Colour => format!("{before}▌\u{1b}[0m "),
        _ => format!("{before}▌ "),
    });
    let under = match line.split_once(TEXT) {
        Some((label, _)) => margin(on).len() + measure_text_width(label),
        None if first.starts_with(|c| "✓✕↶◐●○▌>?!".contains(c)) => indent + 2,
        None => indent,
    };
    // Text needs some room of its own.
    let under = if under + 16 > width { indent } else { under };
    let ahead = bar.unwrap_or_else(|| " ".repeat(under));
    let mut lines = Vec::new();
    let mut rest = done;
    while let Some((line, more)) = broken(&rest, under, width) {
        lines.push(line);
        rest = format!("{ahead}{more}");
    }
    lines.push(rest);
    lines
}

/// The part of a line that fits, and what is left of it, each in its colours.
/// `None` when all of it fits, or it has no space to break at.
fn broken(line: &str, under: usize, width: usize) -> Option<(String, String)> {
    let (mut column, mut style, mut at) = (0, String::new(), None);
    let mut letters = line.char_indices();
    while let Some((byte, c)) = letters.next() {
        if c == '\u{1b}' {
            let code: String = letters.by_ref().map(|(_, c)| c).take_while(|c| *c != 'm').collect();
            if code == "[0" {
                style.clear();
            } else {
                style.push_str(&format!("\u{1b}{code}m"));
            }
            continue;
        }
        if c == ' ' && column > under {
            at = Some((byte, style.clone()));
        }
        column += console::measure_text_width(c.encode_utf8(&mut [0; 4]));
        if column > width {
            break;
        }
    }
    let (at, style) = at.filter(|_| column > width)?;
    let (line, more) = line.split_at(at);
    let end = if style.is_empty() { "" } else { "\u{1b}[0m" };
    Some((format!("{}{end}", line.trim_end()), format!("{style}{}", more.trim_start())))
}

/// The line as its reader gets it: its text in so many columns, behind the
/// margin.
pub(super) fn finish(line: &str, on: Surface, columns: usize) -> String {
    let done = finished(line, on, columns);
    if done.is_empty() { done } else { format!("{}{done}", margin(on)) }
}

fn finished(line: &str, on: Surface, columns: usize) -> String {
    // A pill's ends are as wide as what they become.
    let line = line.replace(TEXT, "");
    let line = match on {
        Surface::Plain => line.replace(PILL.0, "[ ").replace(PILL.1, " ]"),
        _ => line,
    };
    let line = match line.split_once(RIGHT) {
        Some((left, right)) => match on {
            Surface::Pipe if right.is_empty() => left.to_owned(),
            Surface::Pipe => format!("{}  {right}", left.trim_end()),
            // The name of a screen and its verdict stay whole.
            _ if strip_ansi_codes(left).starts_with('◆') => {
                let room = columns.saturating_sub(measure_text_width(left) + 2);
                at_right(left, &truncate_str(right, room, "…"), columns)
            }
            _ => at_right(left, right, columns),
        },
        None => line,
    };
    match on {
        Surface::Colour => line.replace([PILL.0, PILL.1], " "),
        Surface::Plain => strip_ansi_codes(&line).into_owned(),
        Surface::Pipe => {
            let line = strip_ansi_codes(&line).replace([PILL.0, PILL.1, SPINNER], "");
            let line = line.strip_prefix("◆ ").unwrap_or(&line);
            // A bar holds no word.
            let text = line.trim_start_matches(' ');
            let line = match text.strip_prefix('▌') {
                Some(rest) => {
                    format!("{}  {}", &line[..line.len() - text.len()], rest.trim_start())
                }
                None => line.to_owned(),
            };
            line.trim_end().to_owned()
        }
    }
}

fn at_right(left: &str, right: &str, columns: usize) -> String {
    let taken = measure_text_width(right);
    if taken == 0 {
        return truncate_str(left, columns, "…").into_owned();
    }
    let room = columns.saturating_sub(taken + 2);
    // In a very narrow window what stands at the right is what goes.
    if room < 12 {
        return truncate_str(left, columns, "…").into_owned();
    }
    let left = truncate_str(left, room, "…");
    let gap = columns.saturating_sub(measure_text_width(&left) + taken).max(2);
    format!("{left}{:gap$}{right}", "")
}

/// The row under the cursor: a ground of its own, or a `>` without colours.
/// The ground starts behind the margin.
pub(super) fn picked(line: &str, on: Surface, columns: usize) -> String {
    let ahead = margin(on);
    let line = line.strip_prefix(ahead).unwrap_or(line);
    if on != Surface::Colour {
        return format!("{ahead}>{}", line.strip_prefix(' ').unwrap_or(line));
    }
    let style = Palette::now().picked();
    let line = truncate_str(line, columns, "…");
    let rest = columns.saturating_sub(measure_text_width(&line));
    // Every colour in the row ends with a reset, which ends the ground too.
    let line = line.replace("\u{1b}[0m", &format!("\u{1b}[0m{style}"));
    format!("{ahead}{style}{line}{:rest$}{style:#}", "")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_reader_gets_what_it_can_use() {
        let head = format!("{} {}", paint(Tone::Red, "◆"), bold("rv why"));
        let line = beside(&format!("{head}  {}", pill(Tone::Red, "STOPPED")), &grey("4m ago"));
        assert_eq!(finish(&line, Surface::Pipe, 80), "rv why  STOPPED  4m ago");
        let plain = finish(&line, Surface::Plain, 40);
        assert_eq!(plain, " ◆ rv why  [ STOPPED ]             4m ago");
        let colour = finish(&line, Surface::Colour, 40);
        assert_eq!(strip_ansi_codes(&colour), " ◆ rv why   STOPPED                4m ago");
        assert!(colour.contains("\u{1b}["), "{colour:?}");
        assert_eq!(finish(&line, Surface::Plain, 28), " ◆ rv why  [ STOPPED ]  4m a…");
        let bar = format!("  {} git push", paint(Tone::Red, "▌"));
        assert_eq!(finish(&bar, Surface::Pipe, 80), "    git push");
        assert_eq!(finish(&bar, Surface::Plain, 80), "   ▌ git push");
    }

    #[test]
    fn a_long_line_goes_on_below_its_text() {
        let label = format!("  {}{TEXT}", grey("Safer     "));
        let line = format!("{label}{} and then some more", blue("git stash push"));
        // The text has a column less than the window: the margin is in front.
        let shown = |on, width| fold(&line, on, width - 1, width);
        assert_eq!(shown(Surface::Pipe, 30).len(), 1);
        assert_eq!(shown(Surface::Plain, 80).len(), 1);
        assert_eq!(
            shown(Surface::Plain, 31),
            ["   Safer     git stash push and", "             then some more"]
        );
        // A colour that goes on below ends with the line and starts again.
        let line = format!("{label}{}", blue("one two three four five six"));
        let lines = fold(&line, Surface::Colour, 28, 29);
        assert_eq!(lines.len(), 2, "{lines:?}");
        assert!(lines.iter().all(|line| line.ends_with("\u{1b}[0m")), "{lines:?}");
        assert!(strip_ansi_codes(&lines[1]) == "             four five six", "{lines:?}");
        let bar = format!("  {} one two three four", paint(Tone::Red, "▌"));
        assert_eq!(fold(&bar, Surface::Plain, 23, 18), ["   ▌ one two three", "   ▌ four"]);
        // Nothing to break at.
        let word = "a-single-word-that-is-too-long";
        assert_eq!(fold(word, Surface::Plain, 23, 24), [format!(" {word}")]);
    }

    #[test]
    fn the_left_side_gives_way() {
        let line = beside("a very long command that goes on and on", "kept");
        assert_eq!(finish(&line, Surface::Plain, 30), " a very long command tha…  kept");
        assert_eq!(finish(&line, Surface::Plain, 16), " a very long com…");
        assert!(finish(&line, Surface::Pipe, 30).ends_with("on and on  kept"));
    }

    #[test]
    fn the_picked_row_is_told_without_colour_too() {
        assert_eq!(picked("   one", Surface::Plain, 20), " > one");
        let row = picked(&format!("   {}", grey("one")), Surface::Colour, 20);
        // The ground starts behind the margin.
        assert!(row.starts_with(' '), "{row:?}");
        assert_eq!(measure_text_width(&row), 21);
        // The ground goes on after the grey ends.
        assert_eq!(row.matches("48;").count() + row.matches("\u{1b}[7m").count(), 2, "{row:?}");
    }
}
