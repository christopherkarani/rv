//! A question on one line: `? Let it in?  yes  No`.

use std::io::Write as _;
use std::time::{Duration, Instant};

use console::{Term, measure_text_width};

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

    /// `yes  No`
    fn choice(&self, at: usize) -> String {
        let answers = self.answers.iter().enumerate();
        let answers = answers
            .map(|(number, one)| if number == at { bold(&under(one)) } else { grey(one) })
            .collect::<Vec<_>>();
        answers.join("  ")
    }

    /// Asks. The answer's place in the list; the last one without a terminal.
    pub(crate) fn put(&self) -> usize {
        let last = self.answers.len().saturating_sub(1);
        let Some(mut keys) = Keys::open() else { return last };
        // An Enter from before the question is no answer to it.
        keys.forget_typed();
        keys.mark_pastes();
        let mut at = self.usual;
        let mut ask = format!("{} {}  ", blue("?"), self.ask);
        if measure_text_width(&ask) + measure_text_width(&self.choice(at)) >= width() {
            // The answers get a line of their own, so that they can be seen.
            super::say(ask.trim_end());
            ask = "  ".to_owned();
        }
        show(&format!("{ask}{}", self.choice(at)));
        if !self.note.is_empty() {
            // Below the question, where the cursor does not stay.
            write("\r\n");
            show(&format!("  {}", grey(self.note)));
            write("\x1b[1A");
            show(&format!("{ask}{}", self.choice(at)));
        }
        let answer = loop {
            let Some(key) = keys.next() else { continue };
            match key {
                Key::Right | Key::Down => at = if at == last { 0 } else { at + 1 },
                Key::Left | Key::Up => at = at.checked_sub(1).unwrap_or(last),
                Key::Enter => break at,
                Key::Leave | Key::Escape => break last,
                Key::Tab | Key::Back => {}
                Key::Letter(letter) => {
                    let starts = |answer: &&str| {
                        answer.chars().next().is_some_and(|c| c.eq_ignore_ascii_case(&letter))
                    };
                    if let Some(at) = self.answers.iter().position(starts) {
                        break at;
                    }
                }
            }
            show(&format!("{ask}{}", self.choice(at)));
        };
        show(&format!("{ask}{}", bold(self.answers.get(answer).unwrap_or(&""))));
        write("\r\n\x1b[J");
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
    write(&format!("\r\x1b[K{}", console::truncate_str(&line, width().saturating_sub(1), "…")));
}

fn width() -> usize {
    Term::stdout().size_checked().map_or(80, |(_, width)| usize::from(width))
}

fn write(text: &str) {
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(text.as_bytes()).and_then(|()| out.flush());
}

/// Asks for something that may show, such as a site. `hint` stands there until
/// the first letter. `None` when the person gave up.
pub(crate) fn text(ask: &str, hint: &str) -> Option<String> {
    const LONGEST: usize = 500;
    let mut keys = Keys::open()?;
    keys.forget_typed();
    keys.take_pastes();
    let mut typed = String::new();
    let line = |typed: &str| {
        let end = if typed.is_empty() { grey(hint) } else { bold(&super::plain(typed)) };
        format!("{} {ask}  {end}", blue("?"))
    };
    show(&line(""));
    let is_done = loop {
        match keys.next() {
            None => continue,
            Some(Key::Leave) => break false,
            Some(Key::Enter) if !typed.trim().is_empty() => break true,
            Some(Key::Letter(letter)) if typed.len() < LONGEST => typed.push(letter),
            Some(Key::Back) => _ = typed.pop(),
            Some(_) => {}
        }
        show(&line(&typed));
    };
    write("\r\n");
    is_done.then(|| typed.trim().to_owned())
}

/// A grey line that changes each second until the time is over, or a person
/// presses Esc. Then `after` happens, and what it says stands in its place.
pub(crate) fn count_down(
    seconds: u64,
    says: impl Fn(u64) -> String,
    after: impl FnOnce() -> String,
) {
    let mut keys = Keys::open();
    if let Some(keys) = &mut keys {
        keys.mark_pastes();
    }
    let began = Instant::now();
    while let Some(left) = seconds.checked_sub(began.elapsed().as_secs()).filter(|left| *left > 0) {
        show(&format!("  {}", grey(&says(left))));
        let Some(keys) = &mut keys else {
            std::thread::sleep(Duration::from_millis(100));
            continue;
        };
        if keys.next() == Some(Key::Leave) {
            break;
        }
    }
    show(&format!("  {}", grey(&after())));
    write("\r\n");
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
