//! Commands that show what the keys in a file are called and no key:
//! `cut -d= -f1 .env`, `grep -v '^#' .env | sed 's/=.*//'`.
//!
//! Each of them shows a whole line when no `=` stands in it, so the file has
//! to be asked too (`key_files::dotenv`).

use rv_shell::{Joint, Run};

use crate::args;

/// Whether a command shows only what stands in front of the first `=`.
pub(super) fn only(run: &Run) -> bool {
    let words = run.args();
    let is_exact = run.under.is_empty() && !run.is_function && words.iter().all(|w| w.exact);
    is_exact
        && match run.program() {
            "cut" => {
                let args = args::split(words, &["d", "f", "b", "c", "delimiter", "fields"]);
                let is_known = |(name, _): &(&str, _)| {
                    matches!(*name, "d" | "f" | "s" | "delimiter" | "fields" | "only-delimited")
                };
                args.options.iter().all(is_known)
                    && args.value(&["d", "delimiter"]) == Some("=")
                    && args.value(&["f", "fields"]) == Some("1")
            }
            "sed" => {
                let args = args::split(words, &["e", "expression"]);
                let script = args.value(&["e", "expression"]);
                let script = script.or_else(|| args.plain.first().map(|word| word.text.as_str()));
                let is_known =
                    |(name, _): &(&str, _)| matches!(*name, "e" | "E" | "r" | "expression");
                let once = args.options.iter().filter(|(_, value)| value.is_some()).count() <= 1;
                args.options.iter().all(is_known) && once && script.is_some_and(hides_values)
            }
            "awk" | "gawk" | "mawk" => {
                let args = args::split(words, &["F"]);
                let script = args.plain.first().map_or("", |word| word.text.as_str());
                args.options.iter().all(|(name, _)| *name == "F")
                    && args.value(&["F"]) == Some("=")
                    && prints_first(script)
            }
            "grep" | "egrep" | "ggrep" | "rg" => {
                let args = args::split(words, &["e"]);
                let pattern = args.value(&["e"]);
                let pattern = pattern.or_else(|| args.plain.first().map(|w| w.text.as_str()));
                let is_known = |(name, _): &(&str, _)| "oEnhHe".contains(name);
                args.has(&["o"])
                    && args.options.iter().all(is_known)
                    && args.options.iter().filter(|(name, _)| *name == "e").count() <= 1
                    && pattern.is_some_and(finds_names)
            }
            _ => false,
        }
}

/// Whether what the command at `at` prints goes to such a command and
/// nowhere else.
pub(super) fn only_next(at: usize, runs: &[Run]) -> bool {
    let Some(run) = runs.get(at) else { return false };
    let is_plain = run.redirects.iter().all(|to| to.target.text.starts_with("/dev/null"));
    let shows = matches!(run.program(), "cat" | "grep" | "egrep" | "head" | "tail" | "sort");
    let mut next = runs.get(at + 1..).unwrap_or(&[]).iter();
    let mut piped = next.by_ref().take_while(|run| run.joint == Joint::Pipe);
    // `cat .env | grep -v '^#' | cut -d= -f1`
    let filters = |run: &&Run| {
        matches!(run.program(), "grep" | "egrep" | "sort" | "head" | "tail")
            && !run.args().iter().any(|word| matches!(&*word.text, "-r" | "-f" | "-o"))
            && run.redirects.iter().all(|to| to.target.text.starts_with("/dev/null"))
            && run.under.is_empty()
            && !run.is_function
    };
    shows && is_plain && piped.find(|run| !filters(run) || only(run)).is_some_and(only)
}

/// `s/=.*//`, `s/=.*$/=***/`: nothing of the value is put back.
fn hides_values(script: &str) -> bool {
    let Some(rest) = script.trim().strip_prefix('s') else { return false };
    let Some(mark) = rest.chars().next().filter(char::is_ascii_punctuation) else { return false };
    let parts: Vec<&str> = rest.split(mark).collect();
    let [_, pattern, shown, flags] = parts.as_slice() else { return false };
    matches!(*pattern, "=.*" | "=.*$" | " *=.*" | "=..*")
        && !shown.contains(['&', '\\', '\n'])
        && matches!(*flags, "" | "g")
}

/// `{print $1}`, also behind a condition: `/^[A-Z]/ {print $1}`.
fn prints_first(script: &str) -> bool {
    let script: String = script.chars().filter(|c| !c.is_whitespace()).collect();
    let script = script.trim_end_matches('}').trim_end_matches(';');
    script.split_once('{').is_some_and(|(when, does)| {
        matches!(does, "print$1" | "print($1)") && !when.contains(['"', '|', '(', '=', '>'])
    })
}

/// `^[A-Z_]+=`, `^[^=]*`: letters from the start of the line up to the `=`.
fn finds_names(pattern: &str) -> bool {
    let Some(mut rest) = pattern.strip_prefix('^') else { return false };
    let mut classes = 0;
    while let Some(inner) = rest.strip_prefix('[') {
        let Some((class, after)) = inner.split_once(']') else { return false };
        let is_safe = match class.strip_prefix('^') {
            Some(not) => not.contains('='),
            None => class.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-')),
        };
        if !is_safe {
            return false;
        }
        rest = ["\\+", "+", "*"].iter().find_map(|m| after.strip_prefix(m)).unwrap_or(after);
        classes += 1;
    }
    classes > 0 && matches!(rest, "" | "=")
}
