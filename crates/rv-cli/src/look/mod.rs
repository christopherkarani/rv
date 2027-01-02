//! How rv looks: one place for every colour, mark, step, list, question and
//! error. Screens put words together from what is here and print nothing by
//! themselves (`tests/look.rs` checks that).
//!
//! The rules:
//!
//! 1. The first line says where you are: `◆ rv why`, in the state's colour.
//! 2. The answer comes before the details.
//! 3. One next step, last, ready to copy: `> See why: rv why`.
//! 4. Each colour has one meaning, and a mark or a word beside it.
//! 5. A bar marks the one thing that matters.
//! 6. Work shows itself, then folds into one line.
//! 7. Lists stay open for a person, and print once for everybody else.
//! 8. Success is quiet.
//!
//! Commands and file names come from agents. They go through [`plain`] before
//! they are shown, because they can hold the codes that move a cursor.

mod ask;
mod error;
mod full;
mod list;
mod paint;
mod stage;
mod tick;
mod tty;

use std::io::{IsTerminal as _, Write as _};
use std::path::Path;

use console::{Term, measure_text_width};
use jiff::Timestamp;
use jiff::tz::TimeZone;
use rv_core::Host;
use rv_core::paths::COMMAND_NAME;

pub(crate) use ask::{Question, asking, count_down, instead, meanwhile, paste, text, whether};
pub(crate) use error::{error, is_for_a_person, unknown, wrong, wrong_but};
#[cfg(test)]
pub(crate) use full::still;
pub(crate) use full::{Line, Window, copy};
pub(crate) use list::{List, Row, apart, success, view};
pub(crate) use paint::{SPINNER, Tone, beside, blue, bold, green, grey, paint, red};
pub(crate) use stage::{Arrived, Stage, Step, line, lines, long, megabytes, short};
pub(crate) use tick::{Answer, Tick, print_ticks, ticks, yes_or_no};
pub(crate) use tty::Key;

use paint::{Surface, TEXT, columns, finish_all, pill, surface};

/// Where the text starts behind a label.
const LABEL: usize = 10;

/// What stands in front of a result, so that no meaning is in the colour
/// alone.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mark {
    /// `✓`
    Done,
    /// `✕` stopped, or failed.
    Stopped,
    /// `↶` kept, so that it can come back.
    Kept,
    /// `◐` it needs the person, or is not all there.
    Partly,
    /// `●` on.
    On,
    /// `○` off, or nothing there.
    Off,
    Nothing,
}

impl Mark {
    const fn parts(self) -> Option<(Tone, &'static str)> {
        Some(match self {
            Self::Done => (Tone::Green, "✓"),
            Self::Stopped => (Tone::Red, "✕"),
            Self::Kept => (Tone::Blue, "↶"),
            Self::Partly => (Tone::Amber, "◐"),
            Self::On => (Tone::Green, "●"),
            Self::Off => (Tone::Grey, "○"),
            Self::Nothing => return None,
        })
    }

    /// The sign alone, for a word that has its own colour.
    pub(crate) fn sign(self) -> &'static str {
        self.parts().map_or(" ", |(_, sign)| sign)
    }
}

impl std::fmt::Display for Mark {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.parts() {
            Some((tone, mark)) => f.write_str(&paint(tone, mark)),
            None => f.write_str(" "),
        }
    }
}

/// Prints a line of a screen.
pub(crate) fn say(line: &str) {
    let out = std::io::stdout();
    for line in finish_all(line, surface(&out), &Term::stdout()) {
        let _ = writeln!(out.lock(), "{line}");
    }
}

/// The same on standard error, beside a program that has the output.
pub(crate) fn note(line: &str) {
    let out = std::io::stderr();
    for line in finish_all(line, surface(&out), &Term::stderr()) {
        let _ = writeln!(out.lock(), "{line}");
    }
}

/// Data for a program on standard error.
fn note_data(text: &str) {
    let _ = writeln!(std::io::stderr().lock(), "{text}");
}

/// Prints data for a program: no colour, no width.
pub(crate) fn data(line: &str) {
    let _ = writeln!(std::io::stdout().lock(), "{line}");
}

/// A line of data that goes out at once. `false` when nobody reads any more.
pub(crate) fn data_now(line: &str) -> bool {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{line}").and_then(|()| out.flush()).is_ok()
}

pub(crate) fn blank() {
    say("");
}

/// Whether keys can be read from the terminal, whatever standard input is.
pub(crate) fn has_keyboard() -> bool {
    tty::Keys::open().is_some()
}

/// Whether rows can move: a terminal that is not a very simple one.
pub(crate) fn is_live() -> bool {
    std::io::stdout().is_terminal() && std::env::var_os("TERM").is_none_or(|term| term != "dumb")
}

/// The first line of a screen, and the empty one below it.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Header<'a> {
    /// The word that was typed, such as `log`.
    pub(crate) word: &'a str,
    /// At the right edge.
    pub(crate) right: &'a str,
    /// How it stands, as the colour of the `◆`.
    pub(crate) tone: Tone,
    /// The one filled word, such as `STOPPED`.
    pub(crate) verdict: &'a str,
}

impl<'a> Header<'a> {
    pub(crate) const fn new(word: &'a str, right: &'a str) -> Self {
        Self { word, right, tone: Tone::Bold, verdict: "" }
    }

    pub(crate) const fn tone(self, tone: Tone) -> Self {
        Self { tone, ..self }
    }

    pub(crate) const fn verdict(self, tone: Tone, verdict: &'a str) -> Self {
        Self { tone, verdict, ..self }
    }

    pub(crate) fn line(&self) -> String {
        let space = if self.word.is_empty() { "" } else { " " };
        let mut left =
            format!("{} {}", paint(self.tone, "◆"), bold(&format!("rv{space}{}", self.word)));
        if !self.verdict.is_empty() {
            left = format!("{left}  {}", pill(self.tone, self.verdict));
        }
        beside(&left, &grey(self.right))
    }

    pub(crate) fn print(&self) {
        say(&self.line());
        blank();
    }
}

/// `◆ rv log`
pub(crate) fn header(word: &str, right: &str) {
    Header::new(word, right).print();
}

/// A mark, what happened, and a grey word on it.
pub(crate) fn result(mark: Mark, text: &str, note: &str) {
    let note = if note.is_empty() { String::new() } else { format!("  {}", grey(note)) };
    say(&format!("{mark} {}{note}", bold(text)));
}

/// The heading of a section of setup, after an empty line.
pub(crate) fn section(title: &str) {
    say(&format!("  {}", bold(title)));
}

/// `> Downloading in the background.`: what goes on, or what to know.
pub(crate) fn info(text: &str) {
    say(&info_line(text));
}

/// The line that [`info`] prints.
pub(crate) fn info_line(text: &str) -> String {
    format!("{} {text}", grey(">"))
}

/// `! Notion is not signed in.` and below it what to type, for what is left
/// to the person.
pub(crate) fn left(text: &str, below: &[String]) {
    say(&format!("{} {text}", paint(Tone::Amber, "!")));
    for line in below {
        say(&format!("  {line}"));
    }
}

/// A grey line under a result.
pub(crate) fn detail(text: &str) {
    for line in wrapped(text, 2) {
        say(&format!("  {}", grey(&line)));
    }
}

/// A line under a result that a person must not miss.
pub(crate) fn point(text: &str) {
    say(&format!("  {text}"));
}

/// `  Rule      git/discard-changes`: a grey label and its text. An empty
/// label goes on with the one above.
pub(crate) fn fact(label: &str, text: &str) {
    say(&fact_line(label, text));
}

/// The line that [`fact`] prints.
pub(crate) fn fact_line(label: &str, text: &str) -> String {
    two_columns(&grey(&format!("{label:<LABEL$}")), text)
}

/// Two columns: a label or what can be typed, and what it is. In a narrow
/// window the right one goes on below itself.
pub(crate) fn two_columns(left: &str, right: &str) -> String {
    format!("  {left}{TEXT}{right}")
}

/// `◆ rv  npm test gets a stand-in for STRIPE_SECRET_KEY`: what rv says
/// beside a program that has the screen.
pub(crate) fn aside(tone: Tone, text: &str) {
    note(&format!("{} {}  {}", paint(tone, "◆"), bold("rv"), grey(text)));
}

/// The same for what a person must not miss.
pub(crate) fn aside_plain(tone: Tone, text: &str) {
    note(&format!("{} {}  {text}", paint(tone, "◆"), bold("rv")));
}

/// The same for a sentence, which goes on below itself when it is long.
pub(crate) fn told(label: &str, text: &str, tone: Option<Tone>) {
    for (at, line) in wrapped(text, 2 + LABEL).iter().enumerate() {
        let line = tone.map_or_else(|| line.clone(), |tone| paint(tone, line));
        fact(if at == 0 { label } else { "" }, &line);
    }
}

/// The one thing that matters, with a bar beside it: what it is in bold, and
/// then a sentence.
pub(crate) fn bar(tone: Tone, what: &str, right: &str, why: &str) {
    let bar = paint(tone, "▌");
    for (at, line) in command(what).iter().enumerate() {
        let line = format!("  {bar} {}", bold(line));
        say(&if at == 0 && !right.is_empty() { beside(&line, &grey(right)) } else { line });
    }
    for line in wrapped(why, 4) {
        say(&format!("  {bar} {line}"));
    }
}

/// The one thing that matters, in a line of its own.
pub(crate) fn bar_line(tone: Tone, text: &str) -> String {
    format!("  {} {text}", paint(tone, "▌"))
}

/// A command as it was written, line by line, without the end of a long one.
pub(crate) fn command(text: &str) -> Vec<String> {
    const MOST: usize = 12;
    let all: Vec<&str> = text.trim_end().lines().collect();
    let mut lines: Vec<String> =
        all.iter().take(MOST).flat_map(|line| wrapped(&plain(line), 4)).collect();
    if let Some(more) = all.len().checked_sub(MOST).filter(|more| *more > 0) {
        lines.push(format!("… and {}", count(more, "more line", "more lines")));
    }
    lines
}

/// The text in lines that fit when `before` columns come first. A pipe gets
/// one line.
pub(crate) fn wrapped(text: &str, before: usize) -> Vec<String> {
    let room = match surface(&std::io::stdout()) {
        Surface::Pipe => usize::MAX,
        _ => columns(&Term::stdout()).saturating_sub(before).max(16),
    };
    fold(text, room)
}

/// The text in pieces that fit when `before` columns come first. Unlike
/// [`wrapped`] it keeps every space: for what must be read to the letter.
pub(crate) fn pieces(text: &str, before: usize) -> Vec<String> {
    let room = columns(&Term::stdout()).saturating_sub(before).max(16);
    let mut lines = vec![String::new()];
    let mut taken = 0;
    for letter in text.chars() {
        let wide = measure_text_width(letter.encode_utf8(&mut [0; 4]));
        if taken + wide > room {
            lines.push(String::new());
            taken = 0;
        }
        taken += wide;
        if let Some(line) = lines.last_mut() {
            line.push(letter);
        }
    }
    lines
}

/// The same as [`wrapped`] for standard error.
fn wrapped_beside(text: &str, before: usize) -> Vec<String> {
    fold(text, room_beside(before))
}

/// How many columns are left behind so many.
pub(crate) fn room_beside(before: usize) -> usize {
    match surface(&std::io::stderr()) {
        Surface::Pipe => usize::MAX,
        _ => columns(&Term::stderr()).saturating_sub(before).max(16),
    }
}

/// A path that is wider than the room, folder below folder.
fn at_folders(word: &str, room: usize) -> Vec<String> {
    if measure_text_width(word) <= room {
        return vec![word.to_owned()];
    }
    let mut lines = vec![String::new()];
    for part in word.split_inclusive('/') {
        let line = lines.last().map_or("", String::as_str);
        if !line.is_empty() && measure_text_width(line) + measure_text_width(part) > room {
            lines.push(String::new());
        }
        if let Some(line) = lines.last_mut() {
            line.push_str(part);
        }
    }
    lines
}

/// A word as a shell needs it.
pub(crate) fn quoted(word: &str) -> String {
    let is_safe = |c: char| c.is_ascii_alphanumeric() || "-_./:=@+,".contains(c);
    if !word.is_empty() && word.chars().all(is_safe) {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', r"'\''"))
    }
}

fn fold(text: &str, room: usize) -> Vec<String> {
    let mut lines = Vec::new();
    let mut line = String::new();
    for (at, word) in text.split(' ').enumerate() {
        if !line.trim().is_empty()
            && measure_text_width(&line) + 1 + measure_text_width(word) > room
        {
            lines.push(std::mem::take(&mut line));
        } else if at > 0 {
            line.push(' ');
        }
        line.push_str(word);
    }
    if !line.is_empty() {
        lines.push(line);
    }
    lines
}

/// A command as it can be typed. The screens say `rv undo`, and a build under
/// another name says that one: [`COMMAND_NAME`].
pub(crate) fn typed(command: &str) -> String {
    match command.strip_prefix("rv") {
        Some(rest) if rest.is_empty() || rest.starts_with(' ') => format!("{COMMAND_NAME}{rest}"),
        _ => command.to_owned(),
    }
}

/// `> See why: rv why`, the last line of a screen.
pub(crate) fn next(say: &str, command: &str) {
    blank();
    self::say(&way(say, command));
}

/// The line that [`next`] prints.
pub(crate) fn way(say: &str, command: &str) -> String {
    // `Did you mean log?` ends by itself.
    let colon = if say.ends_with('?') { "" } else { ":" };
    format!("{} {say}{colon} {}", grey(">"), blue(&typed(command)))
}

/// The text, cut to so many columns.
pub(crate) fn cut(text: &str, columns: usize) -> String {
    console::truncate_str(text, columns, "…").into_owned()
}

/// How many columns a text takes.
pub(crate) fn width(text: &str) -> usize {
    measure_text_width(text)
}

/// The text, with spaces up to so many columns.
pub(crate) fn pad(text: &str, columns: usize) -> String {
    let text = cut(text, columns);
    let rest = columns.saturating_sub(measure_text_width(&text));
    format!("{text}{:rest$}", "")
}

/// The text on one line, without anything a terminal acts on or a person
/// cannot see. Line breaks read as `⏎`.
pub(crate) fn plain(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for (at, line) in text.trim_end().lines().enumerate() {
        out.push_str(if at == 0 { "" } else { " ⏎ " });
        for c in line.chars() {
            match c {
                '\t' => out.push(' '),
                // Letters that turn the reading order around, or show nothing.
                '\u{200b}'..='\u{200f}'
                | '\u{2028}'..='\u{202e}'
                | '\u{2060}'..='\u{206f}'
                | '\u{feff}' => out.extend(c.escape_unicode()),
                c if c.is_control() || paint::is_sign(c) => out.extend(c.escape_unicode()),
                c => out.push(c),
            }
        }
    }
    out
}

/// A path as a person writes it: `~/shop/dist`.
pub(crate) fn place(path: &Path, home: &Path) -> String {
    match path.strip_prefix(home) {
        Ok(inside) if inside.as_os_str().is_empty() => "~".to_owned(),
        Ok(inside) => plain(&format!("~/{}", inside.display())),
        Err(_) => plain(&path.display().to_string()),
    }
}

/// An error without the home folder in it.
pub(crate) fn plainly(error: &rv_core::Error, home: &Path) -> String {
    error.to_string().replace(&format!("{}/", home.display()), "~/")
}

/// `24 December`
pub(crate) fn date(at: Timestamp) -> String {
    at.to_zoned_datetime(TimeZone::system()).strftime("%-d %B").to_string()
}

/// `24 Dec`
pub(crate) fn short_date(at: Timestamp) -> String {
    at.to_zoned_datetime(TimeZone::system()).strftime("%-d %b").to_string()
}

/// `4m ago`. After a month, the date.
pub(crate) fn ago(at: Timestamp, now: Timestamp) -> String {
    let minutes = now.duration_since(at).as_mins();
    match minutes {
        // Also a time in the future: a clock was wrong.
        ..1 => "just now".to_owned(),
        1..60 => format!("{minutes}m ago"),
        60..1_440 => format!("{}h ago", minutes / 60),
        1_440..43_200 => format!("{}d ago", minutes / 1_440),
        _ => at.strftime("%-d %b %Y").to_string(),
    }
}

/// `14:32`, on this computer's clock.
pub(crate) fn clock(at: Timestamp) -> String {
    at.to_zoned_datetime(TimeZone::system()).strftime("%H:%M").to_string()
}

/// `Today`, `Yesterday`, `Tuesday 22 December`.
pub(crate) fn day(at: Timestamp, now: Timestamp) -> String {
    let (day, today) = (
        at.to_zoned_datetime(TimeZone::system()).date(),
        now.to_zoned_datetime(TimeZone::system()).date(),
    );
    if day >= today {
        "Today".to_owned()
    } else if today.yesterday().is_ok_and(|yesterday| day == yesterday) {
        "Yesterday".to_owned()
    } else {
        day.strftime("%A %-d %B").to_string()
    }
}

/// The end of an id. `rv undo` and `rv why` take it, and it is what differs
/// between two ids of the same day.
pub(crate) fn short_id(id: &str) -> &str {
    id.char_indices().nth_back(5).and_then(|(at, _)| id.get(at..)).unwrap_or(id)
}

/// `1 file`, `1,203 files`
pub(crate) fn count(number: usize, one: &str, many: &str) -> String {
    let digits = number.to_string();
    let mut grouped = String::new();
    for (at, digit) in digits.chars().enumerate() {
        if at > 0 && (digits.len() - at).is_multiple_of(3) {
            grouped.push(',');
        }
        grouped.push(digit);
    }
    let what = if number == 1 { one } else { many };
    if what.is_empty() { grouped } else { format!("{grouped} {what}") }
}

/// `One`, `Two`, … and digits from ten on.
pub(crate) fn number(number: usize) -> String {
    let words = ["No", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"];
    words.get(number).map_or_else(|| count(number, "", ""), |word| (*word).to_owned())
}

/// `a, b and c`
pub(crate) fn and(parts: &[String]) -> String {
    match parts {
        [rest @ .., last] if !rest.is_empty() => format!("{} and {last}", rest.join(", ")),
        _ => parts.concat(),
    }
}

/// `Claude, Pi and Grok`, or `9 agents` when their names do not fit in a line
/// after `before` columns.
pub(crate) fn agents(names: &[String], before: usize) -> String {
    either(and(names), names.len(), before)
}

/// The same with dots: `Claude · Pi · Grok`.
pub(crate) fn agents_apart(names: &[String], before: usize) -> String {
    either(names.join(" · "), names.len(), before)
}

fn either(names: String, many: usize, before: usize) -> String {
    if wrapped(&names, before).len() > 1 { count(many, "agent", "agents") } else { names }
}

/// With a capital, to stand alone. rv's own name has none.
pub(crate) fn sentence(text: &str) -> String {
    if text.strip_prefix("rv").is_some_and(|rest| !rest.starts_with(char::is_alphanumeric)) {
        return text.to_owned();
    }
    let mut letters = text.chars();
    letters.next().map(|first| first.to_uppercase().chain(letters).collect()).unwrap_or_default()
}

/// Without its capital, to go on after a label.
pub(crate) fn lower(text: &str) -> String {
    let mut letters = text.chars();
    letters.next().map(|first| first.to_lowercase().chain(letters).collect()).unwrap_or_default()
}

/// An agent's name, as its makers write it.
pub(crate) const fn agent(host: Host) -> &'static str {
    match host {
        Host::Claude => "Claude",
        Host::Codex => "Codex",
        Host::Cursor => "Cursor",
        Host::Grok => "Grok",
        Host::Opencode => "OpenCode",
        Host::Pi => "Pi",
        Host::Hermes => "Hermes",
        Host::Openclaw => "OpenClaw",
        Host::Antigravity => "Antigravity",
        Host::Muse => "Muse",
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing)]
mod tests {
    use super::*;

    #[test]
    fn a_sentence_leaves_the_name_of_rv_alone() {
        assert_eq!(sentence("rv's own file is missing"), "rv's own file is missing");
        assert_eq!(sentence("open Codex"), "Open Codex");
    }

    #[test]
    fn a_long_path_goes_on_below_a_folder() {
        assert_eq!(at_folders("~/shop/data", 16), ["~/shop/data"]);
        assert_eq!(at_folders("~/shop/data/of/the/box", 16), ["~/shop/data/of/", "the/box"]);
        assert_eq!(
            at_folders("/a-name-of-more-than-16/x", 16),
            ["/", "a-name-of-more-than-16/", "x"]
        );
        assert_eq!(at_folders("~/shop/data/of/the/box", usize::MAX).len(), 1);
    }

    #[test]
    fn nothing_a_terminal_acts_on_is_shown() {
        for (text, shown) in [
            ("git status\n", "git status"),
            ("a\n\tb\r\nc", "a ⏎  b ⏎ c"),
            ("a\u{1b}[2J\u{7}\u{9b}31mb\rc", "a\\u{1b}[2J\\u{7}\\u{9b}31mb\\u{d}c"),
            ("rm \u{202e}txt.x", "rm \\u{202e}txt.x"),
            ("größe 日本 \u{1f600}", "größe 日本 \u{1f600}"),
        ] {
            assert_eq!(plain(text), shown);
        }
        let home = Path::new("/h/ann");
        assert_eq!(place(Path::new("/h/ann/a\nb"), home), "~/a ⏎ b");
        assert_eq!(place(home, home), "~");
        assert_eq!(place(Path::new("/h/anna"), home), "/h/anna");
    }

    #[test]
    fn a_long_sentence_goes_on_below() {
        assert_eq!(fold("one two three four", 9), ["one two", "three", "four"]);
        assert_eq!(fold("a-word-that-is-too-long x", 5), ["a-word-that-is-too-long", "x"]);
        assert_eq!(fold("", 5), [""; 0]);
        assert_eq!(fold("  indented", 20), ["  indented"]);
        assert_eq!((pad("ab", 4), pad("abcdef", 4)), ("ab  ".to_owned(), "abc…".to_owned()));
    }

    #[test]
    fn times_are_said_short() {
        let at: Timestamp = "2026-12-01T10:00:00Z".parse().unwrap();
        for (now, said) in [
            ("2026-12-01T09:00:00Z", "just now"),
            ("2026-12-01T10:00:59Z", "just now"),
            ("2026-12-01T10:59:59Z", "59m ago"),
            ("2026-12-02T09:59:59Z", "23h ago"),
            ("2026-12-30T10:00:00Z", "29d ago"),
            ("2026-12-31T10:00:00Z", "1 Dec 2026"),
        ] {
            assert_eq!(ago(at, now.parse().unwrap()), said, "{now}");
        }
    }

    #[test]
    fn words_are_joined() {
        assert_eq!(count(1, "file", "files"), "1 file");
        assert_eq!(count(1_234_567, "file", "files"), "1,234,567 files");
        assert_eq!(count(100, "file", "files"), "100 files");
        let words = ["a", "b", "c"].map(str::to_owned);
        assert_eq!(and(&[]), "");
        assert_eq!(and(&words[..1]), "a");
        assert_eq!(and(&words), "a, b and c");
        assert_eq!((short_id("38n9edvx6syv"), short_id("ab")), ("vx6syv", "ab"));
        assert_eq!(sentence("écrit"), "Écrit");
    }
}
