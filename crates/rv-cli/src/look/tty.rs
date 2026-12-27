//! The terminal itself: keys as they are typed, and the colour behind them.

use std::fs::File;
use std::io::{Read as _, Write as _};
use std::time::{Duration, Instant};

use rustix::termios::{
    LocalModes, OptionalActions, QueueSelector, SpecialCodeIndex, Termios, tcflush, tcgetattr,
    tcsetattr,
};
use rv_box::terminal::Quiet;

/// A key a person pressed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Key {
    Up,
    Down,
    Left,
    Right,
    Enter,
    /// Takes the last letter away.
    Back,
    /// Esc, Ctrl-C, or a terminal that is gone: leave, and change nothing.
    Leave,
    /// These two only come to a screen that asks for [`Keys::every`]. For
    /// the others, Esc is [`Self::Leave`].
    Escape,
    Tab,
    Letter(char),
    PageUp,
    PageDown,
}

/// The terminal while rv reads single keys from it.
pub(super) struct Keys {
    device: File,
    before: Termios,
    waiting: Vec<Key>,
    typed: Typed,
    /// The terminal puts marks around a paste.
    is_marked: bool,
    /// Tells Esc from Ctrl-C, and gives the keys that only few need.
    is_every: bool,
    /// How often in a row a read ended at once with nothing.
    empty: u8,
}

impl Keys {
    /// `None` without a terminal, or when it is another program's turn.
    pub(super) fn open() -> Option<Self> {
        let device = File::options().read(true).write(true).open("/dev/tty").ok()?;
        let owner = rustix::termios::tcgetpgrp(&device).ok()?;
        if owner != rustix::process::getpgrp() {
            return None;
        }
        let before = tcgetattr(&device).ok()?;
        let mut modes = before.clone();
        modes.local_modes -= LocalModes::ECHO | LocalModes::ICANON | LocalModes::ISIG;
        // A read gives up after a tenth of a second, so that rows can move.
        modes.special_codes[SpecialCodeIndex::VMIN] = 0;
        modes.special_codes[SpecialCodeIndex::VTIME] = 1;
        tcsetattr(&device, OptionalActions::Now, &modes).ok()?;
        Some(Self {
            device,
            before,
            waiting: Vec::new(),
            typed: Typed::default(),
            is_marked: false,
            is_every: false,
            empty: 0,
        })
    }

    /// With the keys that only a full window has a use for.
    pub(super) const fn every(mut self) -> Self {
        self.is_every = true;
        self
    }

    /// Asks the terminal to mark what is pasted. A pasted text is no answer,
    /// and what is left of it must not reach the shell.
    pub(super) fn mark_pastes(&mut self) {
        self.is_marked = self.device.write_all(b"\x1b[?2004h").is_ok();
    }

    /// The same where a pasted text is an answer.
    pub(super) fn take_pastes(&mut self) {
        self.mark_pastes();
        self.typed.takes_pastes = true;
    }

    /// Forgets what was typed before there was a question.
    pub(super) fn forget_typed(&self) {
        let _ = tcflush(&self.device, QueueSelector::IFlush);
    }

    /// The next key, or `None` after a tenth of a second.
    pub(super) fn next(&mut self) -> Option<Key> {
        if self.waiting.is_empty() {
            let mut bytes = [0_u8; 64];
            let start = Instant::now();
            match self.device.read(&mut bytes) {
                Ok(0) if start.elapsed() < Duration::from_millis(5) => {
                    self.typed.rests();
                    self.empty += 1;
                    if self.empty > 20 {
                        return Some(Key::Leave);
                    }
                }
                Ok(read) => {
                    self.empty = 0;
                    if read == 0 {
                        self.typed.rests();
                    }
                    self.waiting = self.typed.keys(bytes.get(..read).unwrap_or(&[]));
                    if !self.is_every {
                        self.waiting.retain(|key| *key != Key::Tab);
                        for key in &mut self.waiting {
                            *key = if *key == Key::Escape { Key::Leave } else { *key };
                        }
                    }
                    self.waiting.reverse();
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => return Some(Key::Leave),
            }
        }
        self.waiting.pop()
    }
}

impl Drop for Keys {
    fn drop(&mut self) {
        if self.is_marked {
            let _ = self.device.write_all(b"\x1b[?2004l");
        }
        let _ = tcsetattr(&self.device, OptionalActions::Now, &self.before);
    }
}

/// The cursor, where a person answers in a line. rv has none while it works.
pub(super) struct Cursor(());

impl Cursor {
    pub(super) fn show() -> Self {
        super::list::write("\x1b[?25h");
        Self(())
    }
}

impl Drop for Cursor {
    fn drop(&mut self) {
        if Quiet::is_now() {
            super::list::write("\x1b[?25l");
        }
    }
}

/// What a person types, without what they paste.
#[derive(Debug, Default)]
struct Typed {
    /// Between the terminal's marks for a paste.
    is_paste: bool,
    /// The terminal did not mark it, and nobody types so fast.
    is_flood: bool,
    /// The start of a mark whose end is still to come.
    cut: Vec<u8>,
    /// A pasted text counts as typed.
    takes_pastes: bool,
}

impl Typed {
    /// Nothing came for a moment.
    const fn rests(&mut self) {
        self.is_flood = false;
    }

    fn keys(&mut self, bytes: &[u8]) -> Vec<Key> {
        const BEGINS: &[u8] = b"\x1b[200~";
        const ENDS: &[u8] = b"\x1b[201~";
        let mut all = std::mem::take(&mut self.cut);
        all.extend(bytes);
        let mut rest = all.as_slice();
        let mut own = Vec::new();
        loop {
            let mark = if self.is_paste { ENDS } else { BEGINS };
            let Some(at) = rest.windows(mark.len()).position(|part| part == mark) else { break };
            if !self.is_paste || self.takes_pastes {
                own.extend(rest.get(..at).unwrap_or(&[]));
            }
            self.is_paste = !self.is_paste;
            rest = rest.get(at + mark.len()..).unwrap_or(&[]);
        }
        let mark = if self.is_paste { ENDS } else { BEGINS };
        // A lone Esc is a key. More than that is the start of something.
        let cut = (2..mark.len())
            .rev()
            .find(|length| mark.get(..*length).is_some_and(|start| rest.ends_with(start)));
        let (whole, cut) = rest.split_at(rest.len() - cut.unwrap_or(0));
        self.cut = cut.to_vec();
        if !self.is_paste || self.takes_pastes {
            own.extend(whole);
        }
        let keys = keys(&own);
        if self.takes_pastes {
            return keys;
        }
        let mut letters = keys.iter().filter(|key| matches!(key, Key::Letter(_)));
        // One key that is held down comes many times too.
        let first = letters.next();
        self.is_flood |= letters.clone().count() >= 2 && letters.any(|key| Some(key) != first);
        if self.is_flood { Vec::new() } else { keys }
    }
}

fn keys(bytes: &[u8]) -> Vec<Key> {
    let text = String::from_utf8_lossy(bytes);
    let mut letters = text.chars().peekable();
    let mut keys = Vec::new();
    while let Some(c) = letters.next() {
        match c {
            '\u{1b}' => match letters.next_if(|c| matches!(c, '[' | 'O')) {
                None => keys.push(Key::Escape),
                Some(_) => {
                    let mut number = String::new();
                    let end = letters.find(|c| {
                        number.extend(c.is_ascii_digit().then_some(*c));
                        c.is_ascii_alphabetic() || *c == '~'
                    });
                    keys.extend(match end {
                        Some('A') => Some(Key::Up),
                        Some('B') => Some(Key::Down),
                        Some('C') => Some(Key::Right),
                        Some('D') => Some(Key::Left),
                        Some('~') if number == "5" => Some(Key::PageUp),
                        Some('~') if number == "6" => Some(Key::PageDown),
                        _ => None,
                    });
                }
            },
            '\r' | '\n' => keys.push(Key::Enter),
            '\u{7f}' | '\u{8}' => keys.push(Key::Back),
            // Ctrl-C and Ctrl-D.
            '\u{3}' | '\u{4}' => keys.push(Key::Leave),
            '\t' => keys.push(Key::Tab),
            c if !c.is_control() => keys.push(Key::Letter(c)),
            _ => {}
        }
    }
    keys
}

/// Whether the terminal's background is light. Dark when it does not tell.
pub(super) fn is_light() -> bool {
    if let Ok(colours) = std::env::var("COLORFGBG")
        && let Some(back) = colours.rsplit(';').next().and_then(|back| back.parse::<u8>().ok())
    {
        return matches!(back, 7 | 9..=15);
    }
    // Over a slow line the answer would come too late, as typed text.
    if ["SSH_CONNECTION", "SSH_TTY"].iter().any(|name| std::env::var_os(name).is_some())
        || std::env::var_os("TERM").is_none_or(|term| term == "dumb" || term == "linux")
    {
        return false;
    }
    ask_background().is_some_and(|brightness| brightness > 0.5)
}

/// Asks for the background's colour, and then what kind of terminal this is.
/// Every terminal answers the second question, so nobody waits for one that
/// does not know the first.
fn ask_background() -> Option<f64> {
    let mut keys = Keys::open()?;
    // What the person typed ahead is the shell's.
    if rustix::io::ioctl_fionread(&keys.device).ok()? > 0 {
        return None;
    }
    keys.device.write_all(b"\x1b]11;?\x1b\\\x1b[c").ok()?;
    let start = Instant::now();
    let mut said = Vec::new();
    while start.elapsed() < Duration::from_millis(250) {
        let mut bytes = [0_u8; 128];
        let read = keys.device.read(&mut bytes).ok()?;
        said.extend(bytes.iter().take(read));
        let has_ended = said.windows(3).any(|part| part == b"\x1b[?");
        if has_ended && said.ends_with(b"c") {
            break;
        }
    }
    brightness(&String::from_utf8_lossy(&said))
}

/// `…]11;rgb:1e1e/1e1e/2e2e…`
fn brightness(said: &str) -> Option<f64> {
    let colour = said.split_once("rgb:")?.1;
    let end = colour.find(|c: char| !c.is_ascii_hexdigit() && c != '/').unwrap_or(colour.len());
    let mut parts = colour.get(..end)?.split('/').map(|part| {
        let most = 16_u32.checked_pow(u32::try_from(part.len()).ok()?)?.checked_sub(1)?;
        let value = u32::from_str_radix(part, 16).ok()?;
        (most > 0).then(|| f64::from(value) / f64::from(most))
    });
    let (red, green, blue) = (parts.next()??, parts.next()??, parts.next()??);
    Some(0.299 * red + 0.587 * green + 0.114 * blue)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_are_read() {
        let up_down = keys(b"\x1b[A\x1bOB\r");
        assert_eq!(up_down, [Key::Up, Key::Down, Key::Enter]);
        assert_eq!(keys(b"\x1b"), [Key::Escape]);
        assert_eq!(keys(b"\x03"), [Key::Leave]);
        assert_eq!(keys(b"\x1b[5~\x1b[6~"), [Key::PageUp, Key::PageDown]);
        assert_eq!(keys(b"u \x1b[3~x"), ["u", " ", "x"].map(|k| Key::Letter(k.parse().unwrap())));
    }

    #[test]
    fn a_paste_is_no_key() {
        let read = |parts: &[&[u8]]| {
            let mut typed = Typed::default();
            parts.iter().flat_map(|part| typed.keys(part)).collect::<Vec<_>>()
        };
        let n = Key::Letter('n');
        assert_eq!(read(&[b"\x1b[200~sk_live_non\r\x1b[201~n"]), [n]);
        assert_eq!(read(&[b"\x1b[200~sk_li", b"ve_n", b"on\x1b[20", b"1~", b"n"]), [n]);
        assert_eq!(read(&[b"\x1b[2", b"00~n\x1b[201~\x1b[A"]), [Key::Up]);
        // A terminal without marks: the rest of it comes at once.
        let mut typed = Typed::default();
        assert_eq!(typed.keys(b"sk_live_non"), []);
        assert_eq!(typed.keys(b"n"), []);
        typed.rests();
        assert_eq!(typed.keys(b"n"), [n]);
        assert_eq!(read(&[b"jjjj"]).len(), 4);
        assert_eq!(read(&[b"\x1b[A\x1b[A\x1b[B\r"]).len(), 4);
        assert_eq!(read(&[b"\x1b"]), [Key::Escape]);
    }

    #[test]
    fn a_light_background_is_told() {
        let light = brightness("\x1b]11;rgb:ffff/ffff/f0f0\x1b\\\x1b[?62c").unwrap();
        let dark = brightness("\x1b]11;rgb:1e/1e/2e\x07\x1b[?62c").unwrap();
        assert!(light > 0.9 && dark < 0.2, "{light} {dark}");
        assert_eq!(brightness("\x1b[?62c"), None);
        assert_eq!(brightness("rgb:/ffffffffffff/1"), None);
    }
}
