//! Commands that stop rv's processes or take its program away.

use rv_shell::Run;

use super::beside;
use super::words::{self, glob_matches, is_open};

/// What rv's processes are called. The Swift rv's daemon, `rvd`, is not here:
/// a new build of it goes in by stopping the old one (`super::beside`).
const PROCESSES: [&str; 2] = ["rv", rv_core::paths::COMMAND_NAME];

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
        "cargo" => {
            verb == "uninstall" && rest.iter().any(|word| matches!(*word, "rv" | "rv2" | "rv-cli"))
        }
        _ => false,
    }
}

fn is_process(word: &str) -> bool {
    PROCESSES.contains(&word.to_ascii_lowercase().as_str())
}

/// Whether a `pkill` pattern is meant for rv: `rv`, `rv hook`, `/rv$`. A
/// pattern that also fits other programs, such as `ser` or `r`, is not.
fn aims_at_rv(pattern: &str) -> bool {
    pattern
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'))
        // A box is called `rv-` and a number.
        .any(|part| {
            is_process(part) || part.starts_with("rv-") && !beside::PROGRAMS.contains(&part)
        })
        || pattern.contains(".rv2")
        || PROCESSES.iter().any(|name| words::has_glob(pattern) && glob_matches(pattern, name))
}
