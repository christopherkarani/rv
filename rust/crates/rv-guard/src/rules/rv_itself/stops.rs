//! Commands that stop rv's processes or take its program away.

use rv_shell::Run;

use super::words::{self, glob_matches, is_open};

/// Process names of the Swift rv and of this one.
const PROCESSES: [&str; 5] = ["rv", rv_core::paths::COMMAND_NAME, "rvd", "rv-cli", "rv-judge"];

pub(super) fn stops_rv(run: &Run) -> bool {
    let args: Vec<&str> = run.args().iter().map(|w| w.text.as_str()).collect();
    let plain: Vec<&str> = args.iter().copied().filter(|word| !word.starts_with('-')).collect();
    let verb = plain.first().copied().unwrap_or("");
    let rest = plain.get(1..).unwrap_or(&[]);
    match run.program() {
        "launchctl" => {
            matches!(
                verb,
                "bootout"
                    | "unload"
                    | "remove"
                    | "kill"
                    | "disable"
                    | "stop"
                    | "unsetenv"
                    | "setenv"
            ) && rest.iter().any(|word| {
                let word = word.to_lowercase();
                word.contains("dev.rv") || word.starts_with("rv_") || word.contains("/rvd")
            })
        }
        "systemctl" => {
            matches!(verb, "stop" | "disable" | "mask" | "kill" | "restart" | "revert")
                && rest.iter().any(|word| word.starts_with("rvd") || glob_word(word, "rvd.service"))
        }
        "pkill" | "killall" => plain.iter().any(|word| aims_at_rv(word)),
        // `kill $(pgrep rvd)`: the word keeps what it was written as.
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

/// Whether a `pkill` pattern is meant for rv: `rvd`, `rv hook`, `/rv$`. A
/// pattern that also fits other programs, such as `ser` or `r`, is not.
fn aims_at_rv(pattern: &str) -> bool {
    pattern
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '-' || c == '_'))
        .any(|part| is_process(part) || part.eq_ignore_ascii_case("rv-") || part.starts_with("rv-"))
        || pattern.contains(".rv2")
        || PROCESSES.iter().any(|name| words::has_glob(pattern) && glob_matches(pattern, name))
}

fn glob_word(word: &str, name: &str) -> bool {
    words::has_glob(word) && word != "*" && glob_matches(word, name)
}
