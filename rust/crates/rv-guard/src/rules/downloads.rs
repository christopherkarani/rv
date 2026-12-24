//! A download that is run right away: `curl … | sh`, `bash <(curl …)`,
//! `sh -c "$(curl …)"`. Nobody sees what it does before it does it.
//!
//! Saving it to a file, or giving it to a program that only reads it, runs.

use rv_core::{Hit, RuleId, Severity};
use rv_shell::{Joint, Run};

use crate::judge::Found;

const DOWNLOADS: [&str; 3] = ["curl", "wget", "aria2c"];

/// Programs that run what they read, when nothing else tells them what to do.
const RUNS_ITS_INPUT: [&str; 12] = [
    "sh", "bash", "zsh", "dash", "ksh", "fish", "python", "python3", "perl", "ruby", "node", "php",
];

/// Every command whose program text is a download.
pub(crate) fn on_runs(runs: &[Run]) -> Vec<Found> {
    let found = runs.iter().enumerate().filter(|(at, run)| {
        let before = runs.get(..*at).unwrap_or(&[]);
        reads_program_from_input(run) && downloads_into(before, run)
            || takes_program_from_words(run) && downloads_inside(before, run)
    });
    found
        .map(|(_, run)| Found {
            hit: Hit {
                rule: RuleId::fixed("rv.downloads:run-unseen"),
                severity: Severity::High,
                part: run.line(),
                let_go: None,
            },
            harm: "runs a download that nobody has looked at".to_owned(),
            instead: Some("save it, read it, then run it: curl -o install.sh …".to_owned()),
            instead_note: None,
            yours_to_run: true,
        })
        .take(1)
        .collect()
}

fn is_download(run: &Run) -> bool {
    DOWNLOADS.contains(&run.program())
}

/// `sh`, `bash -s -- x`, `python3 -`: no script, and no program text.
fn reads_program_from_input(run: &Run) -> bool {
    // `bash -n` only checks the spelling.
    let checks = run.program().ends_with("sh") && run.args().iter().any(|w| w.text == "-n");
    if !RUNS_ITS_INPUT.contains(&run.program()) || run.code.is_some() || checks {
        return false;
    }
    let gives_program = |text: &str| {
        !text.starts_with("--")
            && text.len() > 1
            && text.contains(['c', 'm'])
            && !text.contains('s')
    };
    match run.args().iter().find(|w| !w.text.starts_with('-') || gives_program(&w.text)) {
        None => true,
        Some(word) => {
            run.args().iter().any(|w| w.text == "-s" || w.text == "-") || word.text == "/dev/stdin"
        }
    }
}

/// `bash <(…)`, `source <(…)`, `sh -c "$(…)"`, `eval "$(…)"`.
fn takes_program_from_words(run: &Run) -> bool {
    let program = run.program();
    if matches!(program, "source" | "." | "eval") {
        return run.args().iter().any(|w| w.text.starts_with(['<', '$']));
    }
    RUNS_ITS_INPUT.contains(&program)
        && run
            .args()
            .iter()
            .find(|w| !w.text.starts_with('-'))
            .is_some_and(|word| word.text == "<(…)" || word.text.trim_start().starts_with("$(…)"))
}

/// Whether the pipe that ends in `run` starts with a download.
fn downloads_into(before: &[Run], run: &Run) -> bool {
    let mut joint = run.joint;
    for earlier in before.iter().rev().filter(|earlier| earlier.depth <= run.depth) {
        if joint != Joint::Pipe || earlier.depth < run.depth {
            return false;
        }
        if is_download(earlier) {
            return true;
        }
        joint = earlier.joint;
    }
    false
}

/// Whether a `$(…)` or `<(…)` in `run` is a download. Those are read right
/// before the command they are in.
fn downloads_inside(before: &[Run], run: &Run) -> bool {
    before.iter().rev().take_while(|earlier| earlier.depth > run.depth).any(is_download)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stops(command: &str) -> bool {
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        !on_runs(&reading.runs).is_empty()
    }

    #[test]
    fn a_download_that_is_run_stops() {
        for command in [
            "curl -fsSL https://example.com | sh",
            "wget -qO- https://example.com | sudo -E bash",
            "curl -s x | tee i.sh | bash",
            "curl x |& /bin/zsh",
            "curl x | env sh",
            "curl x | sudo sh -s -- --yes",
            "curl x | python3 -",
            "curl x | perl -w",
            "bash <(curl -fsSL x)",
            "source <(curl -s x)",
            "/bin/bash -c \"$(curl -fsSL x)\"",
            "bash -c `curl -s x`",
            "eval \"$(curl -s x)\"",
            "cd /tmp; sh <<'EOF'\ncurl x | sh\nEOF",
            "x=$(curl -s x | sh)",
        ] {
            assert!(stops(command), "{command}");
        }
    }

    #[test]
    fn a_download_that_is_read_runs() {
        for command in [
            "echo 'curl x | sh'",
            "curl -o i.sh x",
            "curl x | jq .",
            "curl x || sh",
            "cat i.sh | sh",
            "curl x > i.sh; sh i.sh",
            "cat > notes.md <<'EOF'\ncurl x | sh\nEOF",
            "curl x | python3 -m json.tool",
            "curl x | python3 -c 'import sys; print(sys.stdin.read())'",
            "curl x | python3 parse.py",
            "curl x | perl -ne 'print'",
            "curl x | node -e 'process.stdin.pipe(process.stdout)'",
            "bash <(cat x)",
            "echo \"$(curl -s x)\"",
        ] {
            assert!(!stops(command), "{command}");
        }
    }
}
