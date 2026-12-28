//! A question on one line: `? Let it in?  (y/N)`.

use std::io::Write as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use console::{Term, measure_text_width};

use super::paint::{MARGIN, Surface, columns, finish, surface};
use super::tty::{Cursor, Key, Keys};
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

    /// `(y/N)`, or `Yes  paste again  no` when there is more to choose.
    fn choice(&self, at: usize) -> String {
        if self.is_yes_or_no() {
            return grey(if at == 0 { "(Y/n)" } else { "(y/N)" });
        }
        let answers = self.answers.iter().enumerate();
        let answers = answers
            .map(|(number, one)| if number == at { bold(&under(one)) } else { grey(one) })
            .collect::<Vec<_>>();
        answers.join("  ")
    }

    fn is_yes_or_no(&self) -> bool {
        matches!(self.answers, [yes, no] if yes.eq_ignore_ascii_case("yes") && no.eq_ignore_ascii_case("no"))
    }

    /// Asks. The answer's place in the list; the last one without a terminal.
    pub(crate) fn put(&self) -> usize {
        let last = self.answers.len().saturating_sub(1);
        let Some(mut keys) = Keys::open() else { return last };
        // An Enter from before the question is no answer to it.
        keys.forget_typed();
        keys.mark_pastes();
        let _cursor = Cursor::show();
        let mut at = self.usual;
        let mut ask = format!("{}  ", question(self.ask));
        let room = width().saturating_sub(MARGIN.len());
        if measure_text_width(&ask) + measure_text_width(&self.choice(at)) >= room {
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
                Key::Tab | Key::Back | Key::PageUp | Key::PageDown => {}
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
        let word = self.answers.get(answer).unwrap_or(&"").to_lowercase();
        show(&format!("{ask}{}", grey(&word)));
        write("\r\n\x1b[J");
        answer
    }
}

/// `? Let it in?`, bold up to where it brings a colour of its own.
pub(super) fn question(ask: &str) -> String {
    let (plain, own) = ask.split_at(ask.find('\x1b').unwrap_or(ask.len()));
    format!("{} {}{own}", grey("?"), bold(plain))
}

/// `Run rv doctor?`, with what it is about in blue.
pub(crate) fn whether(verb: &str, thing: &str) -> String {
    format!("{} {}{}", bold(verb), blue(thing), bold("?"))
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
    let _cursor = Cursor::show();
    let mut typed = String::new();
    let line = |typed: &str| {
        let end = if typed.is_empty() { grey(hint) } else { bold(&super::plain(typed)) };
        format!("{}  {end}", question(ask))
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

/// Asks for a text that can have many lines, such as a setup from a site.
/// Enter ends it. `copied` is looked at all the while: what it finds is the
/// answer too. `shows` says what of the text can be seen. `None` when the
/// person gave up.
pub(crate) fn paste(
    ask: &str,
    hint: &str,
    mut copied: impl FnMut() -> Option<String>,
    shows: impl Fn(&str) -> String,
) -> Option<String> {
    const LONGEST: usize = 100_000;
    let mut keys = Keys::open()?;
    keys.forget_typed();
    keys.take_pastes();
    let _cursor = Cursor::show();
    let line = |text: &str| {
        let end = if text.trim().is_empty() { grey(hint) } else { grey(&shows(text)) };
        format!("{}  {end}", question(ask))
    };
    let mut text = String::new();
    let mut ahead = None;
    let mut shown = line("");
    show(&shown);
    let is_done = loop {
        match ahead.take().or_else(|| keys.next()) {
            None => {
                if let Some(new) = copied() {
                    text = new;
                    break true;
                }
                // Not before a pause: half of a key is not known for one.
                let now = line(&text);
                if now != shown {
                    show(&now);
                    shown = now;
                }
            }
            Some(Key::Leave) => break false,
            Some(Key::Enter) => {
                // Inside of a paste the next line follows at once.
                ahead = keys.next();
                if ahead.is_none() && !text.trim().is_empty() {
                    break true;
                }
                text.push('\n');
            }
            Some(Key::Letter(letter)) if text.len() < LONGEST => text.push(letter),
            Some(Key::Back) => _ = text.pop(),
            Some(_) => {}
        }
    };
    show(&line(&text));
    write("\r\n");
    is_done.then_some(text)
}

/// Does something that takes long, while a person can press keys. Without a
/// terminal there are none.
pub(crate) fn meanwhile<T>(on_key: impl Fn(Key) + Sync, work: impl FnOnce() -> T) -> T {
    /// Also when the work panics, or its end would wait for the keys.
    struct Ends<'a>(&'a AtomicBool);
    impl Drop for Ends<'_> {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
        }
    }
    if !super::is_live() {
        return work();
    }
    let is_over = AtomicBool::new(false);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let Some(mut keys) = Keys::open() else { return };
            keys.forget_typed();
            keys.mark_pastes();
            while !is_over.load(Ordering::Relaxed) {
                if let Some(key) = keys.next() {
                    on_key(key);
                }
            }
        });
        let _ends = Ends(&is_over);
        work()
    })
}

/// `? Paste the key  it stays hidden  `, for what is typed behind it.
pub(crate) fn asking(ask: &str) -> String {
    finish(&question(ask), surface(&std::io::stdout()), 200) + "  "
}

/// Writes this over the line that was just answered.
pub(crate) fn instead(line: &str) {
    if super::is_live() {
        write(&format!("\x1b[1A\r\x1b[K{line}\r\n"));
    }
}
