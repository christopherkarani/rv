//! How rv looks in a terminal: a `◆ rv` header, one mark per result, one
//! next step. `anstream` takes the colours out for a pipe and `NO_COLOR`.

use anstream::{eprintln, println};
use anstyle::{AnsiColor, Style};
use rv_core::Error;

pub(crate) const BOLD: Style = Style::new().bold();
pub(crate) const GREY: Style = Style::new().dimmed();
const RED: Style = AnsiColor::Red.on_default().bold();
const GREEN: Style = AnsiColor::Green.on_default().bold();
const BLUE: Style = AnsiColor::Blue.on_default();

/// `◆ rv test`
pub(crate) fn header(what: &str) {
    println!("{BOLD}◆ rv{BOLD:#} {GREY}{what}{GREY:#}\n");
}

/// `✓ Runs`
pub(crate) fn done(text: &str) {
    println!("{GREEN}✓{GREEN:#} {BOLD}{text}{BOLD:#}");
}

/// `✕ Stopped · deletes your home folder`
pub(crate) fn stopped(text: &str) {
    println!("{RED}✕{RED:#} {BOLD}{text}{BOLD:#}");
}

/// A grey line under a result.
pub(crate) fn detail(text: &str) {
    println!("  {GREY}{text}{GREY:#}");
}

/// `→ rv why`, the last line of a screen.
pub(crate) fn next(say: &str, command: &str) {
    println!("\n{GREY}→ {say}{GREY:#} {BLUE}{command}{BLUE:#}");
}

/// An error on standard error, with the way out when there is one.
pub(crate) fn error(error: &Error) {
    eprintln!("{RED}✕{RED:#} {BOLD}{error}{BOLD:#}");
    if let Error::NotFound { try_this: Some(way), .. } | Error::Usage { try_this: Some(way), .. } =
        error
    {
        eprintln!("\n{GREY}→{GREY:#} {BLUE}{way}{BLUE:#}");
    }
}
