//! Where the names go that a command prints.
//!
//! `grep -l KEY .env` shows a name and no key. In `grep -l KEY .env | xargs
//! cat` the name is what opens the file.

use rv_shell::{Joint, RedirectKind, Run};

/// Programs that only show the lines they are given.
const SHOW: [&str; 14] = [
    "head", "tail", "wc", "sort", "uniq", "cat", "grep", "cut", "tr", "nl", "less", "more", "true",
    "column",
];
/// Programs that take names from what they are given.
const TAKE: [&str; 9] =
    ["read", "mapfile", "readarray", "sh", "bash", "zsh", "parallel", "xargs", "source"];

/// Whether the names that the command at `at` prints may be opened by another
/// one. What rv cannot follow counts as a yes.
pub(super) fn go_on(at: usize, runs: &[Run]) -> bool {
    let Some(run) = runs.get(at) else { return true };
    // `cat $(grep -l …)`, `for f in $(…)`, `read f < <(…)`
    let is_inside = run.depth > 0;
    let is_kept = run.redirects.iter().any(|redirect| {
        redirect.kind != RedirectKind::Read && !redirect.target.text.starts_with("/dev/")
    });
    let after = runs.get(at + 1..).unwrap_or(&[]);
    let mut piped = after.iter().take_while(|next| next.joint == Joint::Pipe);
    // `{ grep -l …; date; } | xargs cat`
    let takes = |next: &Run| {
        TAKE.contains(&next.program()) || next.under.iter().any(|w| TAKE.contains(&&**w))
    };
    is_inside || is_kept || !piped.all(only_shows) || after.iter().any(takes)
}

/// `| head -5`, and no `| sort --files0-from=-`.
fn only_shows(run: &Run) -> bool {
    let opens = |text: &str| text.starts_with("--files0");
    let mut args = run.args().iter();
    run.under.is_empty()
        && !run.is_function
        && SHOW.contains(&run.program())
        && run.redirects.iter().all(|redirect| redirect.target.text.starts_with("/dev/"))
        && args.all(|word| {
            !opens(&word.text) && (run.program() != "cat" || word.text.starts_with('-'))
        })
}
