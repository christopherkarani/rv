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

/// Options whose value is text, per program. Git's are per command: `-S` is
/// a search in `git log` and the staged files in `git restore`.
const TEXT_OPTIONS: [(&str, &[&str], &[&str]); 9] = [
    (
        "git",
        &["commit", "tag", "merge", "notes", "stash", "revert", "interpret-trailers"],
        &["-m", "--message", "--trailer", "--author"],
    ),
    (
        "git",
        &["log", "show", "diff", "shortlog", "reflog", "rev-list", "whatchanged"],
        &["-S", "-G", "--grep", "--grep-reflog", "--author"],
    ),
    ("git", &["grep"], &["-e"]),
    ("git", &["clean"], &["-e", "--exclude"]),
    ("git", &[], &["--pretty", "--format"]),
    ("gh", &[], &["-t", "--title", "-b", "--body", "-m", "--message"]),
    ("hg", &[], &["-m", "--message"]),
    ("find", &[], &["-name", "-iname", "-path", "-ipath", "-regex", "-iregex"]),
    ("sed", &[], &["-e", "--expression"]),
];

/// Options that are left out of the text altogether, name and all, because
/// they make a command safer: a push with a lease refuses to overwrite work
/// that nobody has seen.
const SAFER_OPTIONS: [&str; 2] = ["--force-with-lease", "--force-if-includes"];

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
    let asks_rv =
        is_rv(run) && run.first_plain_arg().is_some_and(|word| ASKS_ABOUT.contains(&word));
    if asks_rv || ALL_DATA.contains(&program) {
        return Run { words: vec![Word::plain(program)], ..run.clone() }.line();
    }
    let hidden = hidden_args(program, run);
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

/// Whether this is the installed rv. `./rv` and `/tmp/rv` are somebody
/// else's program until shown otherwise.
fn is_rv(run: &Run) -> bool {
    let name = run.words.first().map_or("", |w| w.text.as_str());
    let installed = ["rv", rv_core::paths::COMMAND_NAME].contains(&run.program());
    installed
        && (!name.contains('/')
            || name.ends_with(".local/bin/rv")
            || name.ends_with("/.rv2/bin/rv"))
}

fn hidden_args(program: &str, run: &Run) -> Vec<bool> {
    let args = run.args();
    let mut hidden = vec![false; args.len()];
    let command = args
        .iter()
        .map(|w| w.text.as_str())
        .find(|text| program == "git" && !text.starts_with('-') && !text.contains(['/', '=']));
    let options: Vec<&str> = TEXT_OPTIONS
        .iter()
        .filter(|(name, commands, _)| {
            *name == program
                && (commands.is_empty() || command.is_some_and(|c| commands.contains(&c)))
        })
        .flat_map(|(.., options)| options.iter().copied())
        .collect();
    // `git grep` searches; its first plain argument after `grep` is a pattern.
    let mut before_grep = command == Some("grep");
    let mut pattern_seen = !(SEARCHES.contains(&program) || before_grep);
    let mut value_next = false;
    for (at, (word, hide)) in args.iter().zip(&mut hidden).enumerate() {
        let text = word.text.as_str();
        // `-am TEXT` ends in an option that takes text.
        let ends_in = |name: &&str| {
            name.len() == 2
                && !text.starts_with("--")
                && text.starts_with('-')
                && name.get(1..).is_some_and(|letter| text.ends_with(letter))
        };
        let holds = |name: &&str| {
            text.strip_prefix(name).is_some_and(|value| {
                value.starts_with('=') || name.len() == 2 && value.contains(' ')
            })
        };
        if before_grep {
            before_grep = text != "grep";
        } else if SAFER_OPTIONS.iter().any(|name| *name == text || holds(name))
            && command == Some("push")
        {
            *hide = true;
        } else if std::mem::take(&mut value_next) || run.code == Some(at + 1) {
            *hide = true;
        } else if options.iter().any(ends_in) || options.contains(&text) {
            value_next = true;
        } else if options.iter().any(holds) || !pattern_seen && !text.starts_with('-') {
            pattern_seen = true;
            *hide = true;
        } else if run.code.is_some() && matches!(text, "-e" | "-E") {
            // A second piece of a program: `perl -e A -e B`.
            value_next = true;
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
        assert!(!seen("git commit -am 'rm -rf /'").contains("rm"));
        assert!(!seen("git push --force-with-lease=a:b origin").contains("force"));
        assert!(!seen("perl -e 'rm -rf /' -e 'rm -rf /' f").contains("rm"));
        assert!(seen("rv run git push --force").contains("push --force"));
        assert!(seen("./rv test 'git reset --hard'").contains("reset"));
        assert!(seen("git commit -m x --amend").contains("--amend"));
        assert!(seen("git restore -S -W a").contains("-W a"));
        assert!(seen("git branch -m a b").contains("-m a b"));
    }
}
