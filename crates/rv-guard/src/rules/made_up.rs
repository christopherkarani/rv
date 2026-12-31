//! Files of keys that the same command made up, in a temporary folder:
//! `echo A=1 > /tmp/t/.env && cat /tmp/t/.env`. The agent wrote what is in
//! them, so there is nothing to hide from it.

use std::path::PathBuf;

use rv_core::ToolCall;
use rv_shell::{Joint, RedirectKind, Run};

use crate::{Around, places};

/// Programs that write only what the command says.
const WRITERS: [&str; 3] = ["echo", "printf", "cat"];
/// Programs that may be about such a file afterwards, or before.
const HARMLESS: [&str; 18] = [
    ":", "[", "cat", "cd", "diff", "sleep", "chmod", "echo", "grep", "head", "ls", "mkdir",
    "printf", "stat", "tail", "test", "wc", "rg",
];

/// The files that hold nothing but what was written by hand, when the command
/// at `at` starts.
pub(super) fn files(at: usize, runs: &[Run], call: &ToolCall, around: &Around) -> Vec<PathBuf> {
    let before = runs.get(..at).unwrap_or(&[]);
    let Some(run) = runs.get(at) else { return Vec::new() };
    let written = before.iter().enumerate().filter_map(|(at, writer)| {
        let place = by_hand(writer, call, around)?;
        let since = before.get(at + 1..).unwrap_or(&[]).iter().chain([run]);
        // `false && echo A=1 > f; cat f` shows what was there before.
        let is_sure = !place.exists() || matches!(writer.joint, Joint::First | Joint::Then);
        let all_and = since.clone().all(|run| run.joint == Joint::And);
        let in_order =
            since.clone().all(|run| matches!(run.joint, Joint::And | Joint::Then | Joint::Pipe));
        let same_text = since.clone().all(|run| run.depth == writer.depth);
        // `tar xf a.tar -C /tmp/t` can put another one there without a word.
        let is_calm =
            before.get(at + 1..).unwrap_or(&[]).iter().all(|run| HARMLESS.contains(&run.program()));
        ((all_and || is_sure) && in_order && same_text && is_calm).then_some(place)
    });
    written
        .filter(|place| {
            let name = place.file_name().and_then(|name| name.to_str()).unwrap_or("");
            before.iter().all(|run| {
                let is_link = matches!(run.program(), "ln" | "link" | "mv" | "cp" | "mount");
                let says = |text: &str| text.contains(name);
                let is_about = run.words.iter().any(|word| says(&word.text) || says(&word.source))
                    || run.redirects.iter().any(|to| says(&to.target.text));
                !is_link
                    && (!is_about
                        || HARMLESS.contains(&run.program()) && writes_by_hand_or_not(run))
            })
        })
        .collect()
}

/// The file that a command fills with a text that stands there: `echo A=1 >`,
/// `cat > f <<'E'`.
fn by_hand(run: &Run, call: &ToolCall, around: &Around) -> Option<PathBuf> {
    let mut into = run.redirects.iter().filter(|to| to.kind != RedirectKind::Read);
    let (to, more) = (into.next()?, into.next());
    if more.is_some() || to.kind != RedirectKind::Overwrite || !to.target.exact || !is_said(run) {
        return None;
    }
    let place = places::of_word(&to.target.text, run, call, around)?;
    let is_temporary = |place: &PathBuf| {
        places::depth_in_temp(place).is_some_and(|depth| depth > 0)
            && !places::is_in(place, &around.home)
    };
    // A link there may lead to a real one.
    (is_temporary(&place) && is_temporary(&places::real(&place))).then_some(place)
}

/// Whether all that a command prints stands in it.
fn is_said(run: &Run) -> bool {
    let no_file = || run.args().is_empty() || run.args().iter().all(|word| word.text == "-");
    let says = match run.program() {
        "cat" => run.fed.as_deref().is_some_and(is_plain) && no_file(),
        "echo" | "printf" => true,
        _ => false,
    };
    says && WRITERS.contains(&run.program())
        && run.under.is_empty()
        && run.args().iter().all(|word| word.exact && is_plain(&word.text))
        && run.args().iter().all(|word| is_plain(&word.source) || word.source.starts_with('\''))
        && run.redirects.iter().all(|to| to.kind != RedirectKind::Read)
}

fn is_plain(text: &str) -> bool {
    !text.contains(['$', '`'])
}

/// Whether a command that names the file writes nothing else into it.
fn writes_by_hand_or_not(run: &Run) -> bool {
    run.redirects.iter().all(|to| to.kind == RedirectKind::Read) || is_said(run)
}
