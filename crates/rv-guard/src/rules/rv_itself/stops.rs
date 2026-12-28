//! Commands that stop rv's processes or take its program away.

use rv_core::paths::COMMAND_NAME;
use rv_shell::Run;

use super::words::{self, glob_matches, is_open};

pub(super) fn stops_rv(run: &Run) -> bool {
    let args: Vec<&str> = run.args().iter().map(|w| w.text.as_str()).collect();
    let plain: Vec<&str> = args.iter().copied().filter(|word| !word.starts_with('-')).collect();
    let verb = plain.first().copied().unwrap_or("");
    let rest = plain.get(1..).unwrap_or(&[]);
    match run.program() {
        "launchctl" => {
            matches!(verb, "unsetenv" | "setenv")
                && rest.iter().any(|word| word.to_lowercase().starts_with("rv_"))
        }
        "pkill" | "killall" => plain.iter().any(|word| aims_at_rv(word)),
        // `kill $(pgrep rv)`: the word keeps what it was written as.
        "kill" => run.args().iter().any(|word| {
            is_open(&word.text)
                && ["pgrep", "pidof", "ps "].iter().any(|look| word.source.contains(look))
                && word.source.split(|c: char| !c.is_ascii_alphanumeric()).any(is_process)
        }),
        "brew" => {
            matches!(verb, "uninstall" | "remove" | "rm" | "unlink" | "services")
                && rest.iter().any(|word| is_process(words::base(word)))
        }
        "cargo" => verb == "uninstall" && rest.iter().any(|word| matches!(*word, "rv" | "rv-cli")),
        _ => false,
    }
}

fn is_process(word: &str) -> bool {
    word.eq_ignore_ascii_case(COMMAND_NAME)
}

/// Whether a `pkill` pattern is meant for rv: `rv`, `rv hook`, `/rv$`. A
/// pattern that also fits other programs, such as `ser` or `r`, is not.
fn aims_at_rv(pattern: &str) -> bool {
    pattern.split_inclusive(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_')).any(
        |part| {
            // A box is called `rv-` and a number. `rv-notes/x.py` is a file.
            let is_folder = part.ends_with('/');
            let part = part
                .trim_end_matches(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'));
            is_process(part) || part.starts_with("rv-") && !is_folder
        },
    ) || pattern.contains(".rv")
        || words::has_glob(pattern) && glob_matches(pattern, COMMAND_NAME)
}
