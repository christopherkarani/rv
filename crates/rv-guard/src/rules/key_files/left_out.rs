//! What a copy or an archive leaves out: `tar --exclude auth.json ~/.codex`.
//!
//! A pattern counts only when it names the key file in a way that every one of
//! these programs reads alike. A login that may still be in the copy counts as
//! copied.

use rv_shell::Run;

use crate::args;
use crate::rules::rv_itself::words::glob_matches;

/// The patterns in a command that leave files out.
pub(super) fn by(run: &Run) -> Vec<&str> {
    let words = run.args();
    let texts = || words.iter().map(|word| word.text.as_str());
    match run.program() {
        // Its patterns are about the whole name: `-x auth.json` leaves out
        // only a file in the folder that zip runs in.
        "zip" => {
            let patterns = texts().skip_while(|word| !matches!(*word, "-x" | "--exclude")).skip(1);
            let patterns = patterns.take_while(|word| !word.starts_with('-'));
            patterns.filter(|pattern| pattern.starts_with('*')).collect()
        }
        "tar" | "rsync" => {
            let args = args::split(words, &["exclude", "include", "filter"]);
            // `rsync --include auth.json --exclude '*.json'` copies it.
            let is_unsure = args.has(&["include", "include-from", "filter", "anchored"])
                || args.has(&["no-wildcards", "no-wildcards-match-slash"])
                || run.program() == "rsync" && args.has(&["f", "F"]);
            let patterns = args.options.iter().filter(|(name, _)| *name == "exclude" && !is_unsure);
            patterns.filter_map(|(_, value)| *value).collect()
        }
        _ => Vec::new(),
    }
}

/// Whether one of the patterns leaves out this file, written
/// `.codex/auth.json`.
pub(super) fn has(patterns: &[&str], path: &str) -> bool {
    let names: Vec<&str> = path.split('/').collect();
    patterns.iter().any(|pattern| {
        // `/auth.json` counts from the folder that is copied.
        let is_free = !pattern.starts_with(['/', '~', '$', '!', '-', '+']);
        let parts: Vec<&str> =
            pattern.split('/').skip_while(|part| matches!(*part, "*" | "**" | ".")).collect();
        let ends = names.len().checked_sub(parts.len()).and_then(|at| names.get(at..));
        let fits =
            |ends: &[&str]| ends.iter().zip(&parts).all(|(name, part)| glob_matches(part, name));
        is_free && !parts.is_empty() && ends.is_some_and(fits)
    })
}
