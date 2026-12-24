//! How rv looks in a terminal: a `◆ rv` header, one mark per result, one
//! next step. `anstream` takes the colours out for a pipe and `NO_COLOR`.
//!
//! Commands and file names come from agents. They go through [`plain`] before
//! they are shown, because they can hold the codes that move a cursor.

use std::path::Path;

use anstream::{eprintln, println};
use anstyle::{AnsiColor, Style};
use console::{Term, measure_text_width, truncate_str};
use jiff::Timestamp;
use rv_core::paths::COMMAND_NAME;
use rv_core::{Error, Host};

pub(crate) const BOLD: Style = Style::new().bold();
pub(crate) const GREY: Style = Style::new().dimmed();
const RED: Style = AnsiColor::Red.on_default().bold();
const GREEN: Style = AnsiColor::Green.on_default().bold();
const YELLOW: Style = AnsiColor::Yellow.on_default().bold();
const BLUE: Style = AnsiColor::Blue.on_default();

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
    /// `◐` not all of it.
    Partly,
    /// `○` off, or nothing there.
    Off,
    Nothing,
}

impl std::fmt::Display for Mark {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (style, mark) = match self {
            Self::Done => (GREEN, '✓'),
            Self::Stopped => (RED, '✕'),
            Self::Kept => (BLUE, '↶'),
            Self::Partly => (YELLOW, '◐'),
            Self::Off => (GREY, '○'),
            Self::Nothing => return f.write_str(" "),
        };
        write!(f, "{style}{mark}{style:#}")
    }
}

/// `◆ rv test`, and `◆ rv` alone.
pub(crate) fn header(what: &str) {
    let space = if what.is_empty() { "" } else { " " };
    println!("{BOLD}◆ rv{BOLD:#}{space}{GREY}{what}{GREY:#}\n");
}

/// `✓ Runs`
pub(crate) fn done(text: &str) {
    result(Mark::Done, text);
}

/// `✕ Stopped · deletes your home folder`
pub(crate) fn stopped(text: &str) {
    result(Mark::Stopped, text);
}

/// A mark, and what happened.
pub(crate) fn result(mark: Mark, text: &str) {
    println!("{mark} {BOLD}{text}{BOLD:#}");
}

/// A grey line under a result.
pub(crate) fn detail(text: &str) {
    println!("  {GREY}{text}{GREY:#}");
}

/// A line under a result that a person must not miss.
pub(crate) fn point(text: &str) {
    println!("  {text}");
}

/// `  Rule    git/discard-changes`
pub(crate) fn row(label: &str, text: &str) {
    println!("  {GREY}{label:<8}{GREY:#}{text}");
}

/// `✓ Guarded   Claude and Codex`: one of a few facts below each other.
pub(crate) fn fact(mark: Mark, label: &str, text: &str) {
    println!("{mark} {GREY}{label:<9}{GREY:#}{}", fit(text, 11));
}

/// A command as it was written, line by line, without the end of a long one.
pub(crate) fn command(text: &str) {
    const MOST: usize = 12;
    let lines: Vec<&str> = text.trim_end().lines().collect();
    for line in lines.iter().take(MOST) {
        println!("  {}", plain(line));
    }
    if let Some(more) = lines.len().checked_sub(MOST).filter(|more| *more > 0) {
        detail(&format!("… and {}", count(more, "more line", "more lines")));
    }
}

/// A command as it can be typed. The screens say `rv undo`; until the switch
/// that is another program, and this one's name is [`COMMAND_NAME`].
pub(crate) fn typed(command: &str) -> String {
    match command.strip_prefix("rv") {
        Some(rest) if rest.is_empty() || rest.starts_with(' ') => format!("{COMMAND_NAME}{rest}"),
        _ => command.to_owned(),
    }
}

/// `→ rv why`, the last line of a screen.
pub(crate) fn next(say: &str, command: &str) {
    println!("\n{}", way(say, command));
}

/// `→ Why it was stopped: rv why`
pub(crate) fn way(say: &str, command: &str) -> String {
    let command = typed(command);
    format!("{GREY}→ {say}{GREY:#} {BLUE}{command}{BLUE:#}")
}

/// The same, with a word on what the command does.
pub(crate) fn next_with(say: &str, command: &str, note: &str) {
    let command = typed(command);
    println!("\n{GREY}→ {say}{GREY:#} {BLUE}{command}{BLUE:#}  {GREY}({note}){GREY:#}");
}

/// An error on standard error, with the way out when there is one.
pub(crate) fn error(error: &Error) {
    eprintln!("{RED}✕{RED:#} {BOLD}{error}{BOLD:#}");
    if let Error::NotFound { try_this: Some(way), .. } | Error::Usage { try_this: Some(way), .. } =
        error
    {
        eprintln!("\n{GREY}→{GREY:#} {BLUE}{}{BLUE:#}", typed(way));
    }
}

/// One line of a list: `✕ x7k2p9  4m ago  claude  git reset --hard`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Item {
    pub(crate) mark: Mark,
    /// See [`short_id`].
    pub(crate) id: String,
    /// See [`ago`].
    pub(crate) when: String,
    pub(crate) who: &'static str,
    pub(crate) text: String,
    /// A second line below the text.
    pub(crate) under: Option<String>,
    /// Nothing to look at: all of it is grey.
    pub(crate) quiet: bool,
}

/// Prints a list in columns. In a terminal every line fits; a pipe gets all
/// of it.
pub(crate) fn list(items: &[Item]) {
    let widest = |column: fn(&Item) -> &str| {
        items.iter().map(|item| measure_text_width(column(item))).max().unwrap_or(0)
    };
    let (id, when, who) = (widest(|i| &i.id), widest(|i| &i.when), widest(|i| i.who));
    for item in items {
        let ahead = format!("{:<id$}  {:<when$}  {:<who$}", item.id, item.when, item.who);
        let indent = 2 + measure_text_width(&ahead) + 2;
        let text = fit(&item.text, indent);
        let of_text = if item.quiet { GREY } else { Style::new() };
        println!("{} {GREY}{ahead}{GREY:#}  {of_text}{text}{of_text:#}", item.mark);
        if let Some(under) = &item.under {
            println!("{:indent$}{GREY}{}{GREY:#}", "", fit(under, indent));
        }
    }
}

/// The text, cut so that it ends at the edge of the terminal when `before`
/// columns come first.
pub(crate) fn fit(text: &str, before: usize) -> String {
    let term = Term::stdout();
    let width = term.size_checked().filter(|_| term.is_term()).map(|(_, width)| usize::from(width));
    match width {
        // In a very narrow window lines wrap.
        Some(width) if width > before + 16 => cut(text, width - before),
        _ => text.to_owned(),
    }
}

/// The text, cut to so many columns.
pub(crate) fn cut(text: &str, columns: usize) -> String {
    truncate_str(text, columns, "…").into_owned()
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
                c if c.is_control() => out.extend(c.escape_unicode()),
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
    format!("{grouped} {}", if number == 1 { one } else { many })
}

/// `a, b and c`
pub(crate) fn and(parts: &[String]) -> String {
    match parts {
        [rest @ .., last] if !rest.is_empty() => format!("{} and {last}", rest.join(", ")),
        _ => parts.concat(),
    }
}

/// With a capital, to stand alone.
pub(crate) fn sentence(text: &str) -> String {
    let mut letters = text.chars();
    letters.next().map(|first| first.to_uppercase().chain(letters).collect()).unwrap_or_default()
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
