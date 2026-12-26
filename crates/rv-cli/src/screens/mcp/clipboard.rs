//! What a person copies while rv waits for it.

use std::process::{Command, Stdio};
#[cfg(not(target_os = "macos"))]
use std::time::{Duration, Instant};

/// Long enough to sign up somewhere.
#[cfg(not(target_os = "macos"))]
const MOST: Duration = Duration::from_secs(15 * 60);

/// Waits until something new is copied, and reads it once. What was copied
/// before may be anything, and rv does not look at it.
#[cfg(target_os = "macos")]
pub(super) fn next() -> Option<String> {
    // Reading the clipboard can show a question on the screen; counting how
    // often it changed does not.
    const WAIT: &str = "ObjC.import('AppKit'); \
        const board = $.NSPasteboard.generalPasteboard; const was = board.changeCount; \
        for (let n = 0; n < 3600 && board.changeCount == was; n++) delay(0.25); \
        if (board.changeCount == was) $.exit(1);";
    let waited = Command::new("/usr/bin/osascript")
        .args(["-l", "JavaScript", "-e", WAIT])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    waited.ok()?.success().then(|| read("/usr/bin/pbpaste", &[]))?
}

#[cfg(not(target_os = "macos"))]
pub(super) fn next() -> Option<String> {
    let (program, words) = reader()?;
    let was = read(program, words);
    let since = Instant::now();
    while since.elapsed() < MOST {
        std::thread::sleep(Duration::from_millis(400));
        let now = read(program, words);
        if now.is_some() && now != was {
            return now;
        }
    }
    None
}

#[cfg(not(target_os = "macos"))]
fn reader() -> Option<(&'static str, &'static [&'static str])> {
    let has = |variable: &str| std::env::var_os(variable).is_some_and(|value| !value.is_empty());
    let all: [(&str, &str, &[&str]); 3] = [
        ("WAYLAND_DISPLAY", "wl-paste", &["--no-newline", "--type", "text"]),
        ("DISPLAY", "xclip", &["-o", "-selection", "clipboard"]),
        ("DISPLAY", "xsel", &["--clipboard", "--output"]),
    ];
    let path = std::env::var_os("PATH")?;
    let there = |name: &str| std::env::split_paths(&path).any(|folder| folder.join(name).is_file());
    let found = all.into_iter().find(|(needs, name, _)| has(needs) && there(name));
    found.map(|(_, name, words)| (name, words))
}

fn read(program: &str, words: &[&str]) -> Option<String> {
    let quiet =
        Command::new(program).args(words).stdin(Stdio::null()).stderr(Stdio::null()).output();
    let text = String::from_utf8(quiet.ok()?.stdout).ok()?;
    (!text.trim().is_empty()).then_some(text)
}

/// Empties it, so that a key does not stay where every program can read it.
pub(super) fn wipe() {
    let (program, words): (&str, &[&str]) = if cfg!(target_os = "macos") {
        ("/usr/bin/pbcopy", &[])
    } else if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        ("wl-copy", &["--clear"])
    } else {
        ("xclip", &["-selection", "clipboard"])
    };
    let mut wipe = Command::new(program);
    wipe.args(words).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    let _ = wipe.status();
}
