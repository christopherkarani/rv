//! What a person copies while rv waits for it.

use std::io::Write as _;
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
    let Some((program, words)) = writer() else { return };
    let words: &[&str] = match program {
        "wl-copy" => &["--clear"],
        "xsel" => &["--clipboard", "--clear"],
        _ => words,
    };
    let mut wipe = Command::new(program);
    wipe.args(words).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    let _ = wipe.status();
}

/// Whether the clipboard holds this, and it is empty now. It stays when the
/// person copied something else since.
pub(super) fn wipe_if(text: &str) -> bool {
    let is_there = now().is_some_and(|there| there.trim() == text.trim());
    if is_there {
        wipe();
    }
    // Whoever says that it is empty has looked.
    is_there && now().is_none_or(|there| there.trim() != text.trim())
}

/// Puts a text there. It goes in as input, where no other program sees it.
pub(super) fn put(text: &str) -> bool {
    let Some((program, words)) = writer() else { return false };
    let mut put = Command::new(program);
    put.args(words).stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
    let Ok(mut child) = put.spawn() else { return false };
    let is_in =
        child.stdin.take().is_some_and(|mut input| input.write_all(text.as_bytes()).is_ok());
    child.wait().is_ok_and(|status| status.success()) && is_in
}

#[cfg(target_os = "macos")]
fn now() -> Option<String> {
    read("/usr/bin/pbpaste", &[])
}

#[cfg(not(target_os = "macos"))]
fn now() -> Option<String> {
    let (program, words) = reader()?;
    read(program, words)
}

#[cfg(target_os = "macos")]
const fn writer() -> Option<(&'static str, &'static [&'static str])> {
    Some(("/usr/bin/pbcopy", &[]))
}

#[cfg(not(target_os = "macos"))]
fn writer() -> Option<(&'static str, &'static [&'static str])> {
    // Whoever can read it comes with one that writes it.
    Some(match reader()?.0 {
        "wl-paste" => ("wl-copy", &[]),
        "xsel" => ("xsel", &["--clipboard", "--input"]),
        _ => ("xclip", &["-selection", "clipboard"]),
    })
}
