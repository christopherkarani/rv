//! Asks for something that must not show.
//!
//! It talks to the terminal itself, so a program's input or output may be
//! somewhere else, and it reads letter by letter, because a terminal cuts a
//! pasted line off after 1,024 characters on a Mac.

use std::fs::File;
use std::io::{ErrorKind, Read as _, Write as _};
use std::time::Duration;

use rustix::termios::{
    LocalModes, OptionalActions, SpecialCodeIndex, Termios, tcgetattr, tcsetattr,
};
use rv_core::{Error, Result};
use zeroize::{Zeroize as _, Zeroizing};

use crate::Value;

/// The most rv takes: more than any key fits in a request.
const LONGEST: usize = 16 * 1024;

/// Asks a question and reads the answer without showing it. `None` when the
/// person gave up with Esc or Ctrl-C.
///
/// # Errors
///
/// When there is no terminal.
pub fn hidden_or_none(question: &str) -> Result<Option<Value>> {
    crate::keep_memory_private();
    let nobody = |_| Error::NotHere("rv must ask you something. Run this in a terminal.".into());
    let terminal = File::options().read(true).write(true).open("/dev/tty").map_err(nobody)?;
    let before = tcgetattr(&terminal).map_err(|e| nobody(e.into()))?;
    let mut quiet = before.clone();
    quiet.local_modes.remove(LocalModes::ECHO | LocalModes::ICANON | LocalModes::ISIG);
    quiet.special_codes[SpecialCodeIndex::VMIN] = 1;
    quiet.special_codes[SpecialCodeIndex::VTIME] = 0;
    tcsetattr(&terminal, OptionalActions::Now, &quiet).map_err(|e| nobody(e.into()))?;
    let restore = Restore { terminal: &terminal, before };
    // A question that ends in a space brings its own look.
    let colon = if question.ends_with(' ') { "" } else { ": " };
    // With the cursor, which rv hides while it works.
    let _ = write!(&terminal, "\x1b[?25h{question}{colon}");
    let typed = read(&terminal, || has_more(&terminal));
    // What a paste brings after its first line is no command for the shell.
    let mut rest = [0_u8; 256];
    while has_more(&terminal) {
        if !matches!((&terminal).read(&mut rest), Ok(1..)) {
            break;
        }
    }
    rest.zeroize();
    drop(restore);
    // As many dots every time: the length says something about the key.
    let _ = writeln!(&terminal, "{}", if typed.is_some() { "••••••••" } else { "" });
    Ok(typed.map(Value))
}

/// The same where rv can't go on without it.
///
/// # Errors
///
/// Also when the person gave up.
pub fn hidden(question: &str) -> Result<Value> {
    let stopped = || Error::NotHere("Stopped. Nothing was changed.".into());
    hidden_or_none(question)?.ok_or_else(stopped)
}

/// Shows typing again, however the question ended.
struct Restore<'a> {
    terminal: &'a File,
    before: Termios,
}

impl Drop for Restore<'_> {
    fn drop(&mut self) {
        let _ = tcsetattr(self.terminal, OptionalActions::Now, &self.before);
    }
}

/// Whether more was typed. The rest of an arrow key or a paste is there at
/// once.
fn has_more(terminal: &File) -> bool {
    let waits = || rustix::io::ioctl_fionread(terminal).is_ok_and(|bytes| bytes > 0);
    // A Mac can't be asked to wait for a terminal, so rv looks twice.
    waits() || {
        std::thread::sleep(Duration::from_millis(50));
        waits()
    }
}

/// One line. `None` when the person gave up.
fn read(mut from: impl std::io::Read, has_more: impl Fn() -> bool) -> Option<Zeroizing<String>> {
    let mut line = Zeroizing::new(Vec::with_capacity(LONGEST));
    let mut byte = [0_u8];
    let mut escape = false;
    loop {
        match from.read(&mut byte) {
            Ok(0) => return None,
            Ok(_) => {}
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
        let [typed] = byte;
        if escape {
            // An arrow key, or the marks some terminals put around a paste.
            escape = !(typed.is_ascii_alphabetic() || typed == b'~');
            continue;
        }
        match typed {
            b'\n' | b'\r' => break,
            // Ctrl-C, and Ctrl-D on an empty line.
            0x03 => return None,
            0x04 if line.is_empty() => return None,
            // Esc by itself.
            0x1b if !has_more() => return None,
            0x1b => escape = true,
            // Backspace, and Ctrl-U for the whole line.
            0x7f | 0x08 => {
                line.pop();
            }
            0x15 => line.clear(),
            _ if line.len() < LONGEST => line.push(typed),
            _ => return None,
        }
    }
    let text = std::str::from_utf8(&line).ok()?.trim();
    Some(Zeroizing::new(text.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_is_read_as_a_person_means_it() {
        for (typed, line) in [
            ("abc\nrest", Some("abc")),
            ("  abc \r", Some("abc")),
            ("abx\x7fc\n", Some("abc")),
            ("nope\x15abc\n", Some("abc")),
            ("\x1b[200~abc\x1b[201~\n", Some("abc")),
            ("abc\x03", None),
            ("\x04", None),
            ("cut off", None),
        ] {
            assert_eq!(
                read(typed.as_bytes(), || true).as_deref().map(String::as_str),
                line,
                "{typed:?}"
            );
        }
        let long = "k".repeat(5000);
        assert_eq!(read(format!("{long}\n").as_bytes(), || true).unwrap().len(), 5000);
        assert!(read(&b"abc\x1b\n"[..], || false).is_none(), "Esc alone gives up");
    }
}
