//! A question on one line: `? Let it in?  yes  No`.

use std::io::Write as _;

use console::Term;

use super::paint::{Surface, columns, finish, surface};
use super::tty::{Key, Keys};
use super::{blue, bold, grey};

/// A question with its answers side by side.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Question<'a> {
    pub(crate) ask: &'a str,
    /// The last one changes nothing: Esc gives it.
    pub(crate) answers: &'a [&'a str],
    /// The one that Enter gives when no arrow was pressed.
    pub(crate) usual: usize,
    /// What an answer means, when it must be said.
    pub(crate) note: &'a str,
}

impl<'a> Question<'a> {
    /// For what is easily taken back.
    pub(crate) const fn yes(ask: &'a str) -> Self {
        Self { ask, answers: &["Yes", "no"], usual: 0, note: "" }
    }

    /// For what is not.
    pub(crate) const fn no(ask: &'a str) -> Self {
        Self { ask, answers: &["yes", "No"], usual: 1, note: "" }
    }

    fn line(&self, at: Option<usize>) -> String {
        let mut line = format!("{} {}", blue("?"), self.ask);
        if let Some(at) = at {
            for (number, answer) in self.answers.iter().enumerate() {
                line.push_str("  ");
                line.push_str(&if number == at { bold(&under(answer)) } else { grey(answer) });
            }
            if !self.note.is_empty() {
                line.push_str(&format!("  {}", grey(self.note)));
            }
        }
        line
    }

    fn answered(&self, at: usize) -> String {
        format!("{}  {}", self.line(None), bold(self.answers.get(at).unwrap_or(&"")))
    }

    /// Asks. The answer's place in the list; the last one without a terminal.
    pub(crate) fn put(&self) -> usize {
        let last = self.answers.len().saturating_sub(1);
        let Some(mut keys) = Keys::open() else { return last };
        // An Enter from before the question is no answer to it.
        keys.forget_typed();
        let mut at = self.usual;
        show(&self.line(Some(at)));
        let answer = loop {
            let Some(key) = keys.next() else { continue };
            match key {
                Key::Right | Key::Down => at = if at == last { 0 } else { at + 1 },
                Key::Left | Key::Up => at = at.checked_sub(1).unwrap_or(last),
                Key::Enter => break at,
                Key::Leave => break last,
                Key::Letter(letter) => {
                    let starts = |answer: &&str| {
                        answer.chars().next().is_some_and(|c| c.eq_ignore_ascii_case(&letter))
                    };
                    if let Some(at) = self.answers.iter().position(starts) {
                        break at;
                    }
                }
            }
            show(&self.line(Some(at)));
        };
        show(&self.answered(answer));
        write("\r\n");
        answer
    }
}

/// The picked answer is underlined, so that bold is not all there is to see.
fn under(answer: &str) -> String {
    match surface(&std::io::stdout()) {
        Surface::Colour => format!("\x1b[4m{answer}\x1b[24m"),
        _ => format!("[{answer}]"),
    }
}

fn show(line: &str) {
    let line = finish(line, surface(&std::io::stdout()), columns(&Term::stdout()));
    let width = Term::stdout().size_checked().map_or(80, |(_, width)| usize::from(width));
    write(&format!("\r\x1b[K{}", console::truncate_str(&line, width.saturating_sub(1), "…")));
}

fn write(text: &str) {
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(text.as_bytes()).and_then(|()| out.flush());
}

/// Asks for a word or two. `None` when nothing was typed.
pub(crate) fn words(ask: &str) -> Option<String> {
    write(&asking(ask));
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).ok()?;
    let line = line.trim();
    (!line.is_empty()).then(|| line.to_owned())
}

/// `? Paste the key  it stays hidden  `, for what is typed behind it.
pub(crate) fn asking(ask: &str) -> String {
    finish(&format!("{} {ask}", blue("?")), surface(&std::io::stdout()), 200) + "  "
}

/// Writes this over the line that was just answered.
pub(crate) fn instead(line: &str) {
    if super::is_live() {
        write(&format!("\x1b[1A\r\x1b[K{line}\r\n"));
    }
}
