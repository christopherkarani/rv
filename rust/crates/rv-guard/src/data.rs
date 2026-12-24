//! Arguments that are data, not commands.
//!
//! `git commit -m "remove rm -rf /"` deletes nothing. For the programs below
//! the pack patterns see the command without the text it only prints, searches
//! for or stores. The table mirrors `Sources/RVEngine/NormalizeMasking.swift`.

use rv_shell::{Run, Word};

/// Programs whose every argument is text.
const ALL_DATA: [&str; 9] =
    ["echo", "printf", "man", "tldr", "whatis", "apropos", "awk", "gawk", "jq"];

/// Programs whose first plain argument is a search pattern.
const SEARCHES: [&str; 7] = ["grep", "egrep", "fgrep", "rg", "ag", "ack", "ugrep"];

/// rv's own words that take a command and never run it.
const ASKS_ABOUT: [&str; 2] = ["test", "why"];

/// Options whose value is text, per program.
const TEXT_OPTIONS: [(&str, &[&str]); 5] = [
    (
        "git",
        &[
            "-m",
            "--message",
            "--grep",
            "--grep-reflog",
            "-e",
            "-S",
            "-G",
            "--pretty",
            "--format",
            "--trailer",
        ],
    ),
    ("gh", &["-t", "--title", "-b", "--body", "-m", "--message"]),
    ("hg", &["-m", "--message"]),
    ("find", &["-name", "-iname", "-path", "-ipath", "-regex", "-iregex"]),
    ("sed", &["-e", "--expression"]),
];

/// `mkfs --help` formats nothing: a program with only these words prints.
pub(crate) fn asks_for_help(run: &Run) -> bool {
    !run.args().is_empty()
        && run.redirects.is_empty()
        && run
            .args()
            .iter()
            .all(|w| matches!(&*w.text, "--help" | "-h" | "--version" | "-V" | "-?"))
}

/// The command's line with data arguments left out.
pub(crate) fn without_data(run: &Run) -> String {
    let program = run.program();
    let asks_rv = matches!(program, "rv" | rv_core::paths::COMMAND_NAME)
        && run.first_plain_arg().is_some_and(|word| ASKS_ABOUT.contains(&word));
    if asks_rv || ALL_DATA.contains(&program) {
        return Run { words: vec![Word::plain(program)], ..run.clone() }.line();
    }
    let mut hidden = hidden_args(program, run.args());
    if let Some(hide) = run.code.and_then(|at| hidden.get_mut(at - 1)) {
        *hide = true;
    }
    if hidden.iter().all(|h| !h) {
        return run.line();
    }
    let kept = run
        .words
        .iter()
        .zip(std::iter::once(&false).chain(&hidden))
        .map(|(word, hide)| if *hide { Word::plain("…") } else { word.clone() })
        .collect();
    Run { words: kept, ..run.clone() }.line()
}

fn hidden_args(program: &str, args: &[Word]) -> Vec<bool> {
    let mut hidden = vec![false; args.len()];
    // `git grep` searches; its first plain argument after `grep` is a pattern.
    let git_grep = program == "git" && args.iter().any(|w| w.text == "grep");
    let mut before_grep = git_grep;
    let options = TEXT_OPTIONS.iter().find(|(name, _)| *name == program).map(|(_, o)| *o);
    let mut pattern_seen = !(SEARCHES.contains(&program) || git_grep);
    let sed_script = matches!(program, "sed" | "gsed");
    let mut script_seen = args.iter().any(|w| matches!(&*w.text, "-e" | "--expression"));
    let mut value_next = false;
    for (word, hide) in args.iter().zip(&mut hidden) {
        let text = word.text.as_str();
        if before_grep {
            before_grep = text != "grep";
        } else if value_next {
            *hide = true;
            value_next = false;
        } else if options.is_some_and(|o| o.contains(&text)) {
            value_next = true;
        } else if options.is_some_and(|o| {
            o.iter().any(|name| {
                let value = text.strip_prefix(name).unwrap_or("");
                value.starts_with('=')
                    || name.len() == 2 && !value.is_empty() && value.contains(' ')
            })
        }) || sed_script
            && !text.starts_with('-')
            && !std::mem::replace(&mut script_seen, true)
            || !pattern_seen && !text.starts_with('-')
        {
            pattern_seen = true;
            *hide = true;
        }
    }
    hidden
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seen(command: &str) -> String {
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        reading.runs.iter().map(without_data).collect::<Vec<_>>().join("\n")
    }

    #[test]
    fn text_is_left_out_and_commands_are_not() {
        assert!(!seen("rv test 'git reset --hard'").contains("reset"));
        assert!(!seen("rv2 why \"rm -rf ~\"").contains("rm"));
        assert!(!seen("git commit -m 'rm -rf /'").contains("rm"));
        assert!(!seen("grep 'git push --force' notes.md").contains("push"));
        assert!(seen("rv run git push --force").contains("push --force"));
        assert!(seen("git commit -m x --amend").contains("--amend"));
    }
}
