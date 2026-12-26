//! What `find` finds, as patterns the keeper looks up.

use std::path::PathBuf;

use rv_shell::{Run, Word};

use super::Here;

const RUNS: [&str; 7] = ["-exec", "-execdir", "-ok", "-okdir", "-x", "--exec", "-X"];

/// Whether the command is a search that runs other commands on what it finds.
pub(super) fn runs_commands(run: &Run) -> bool {
    matches!(run.program(), "find" | "gfind" | "fd" | "fdfind")
        && run.args().iter().any(|w| RUNS.contains(&w.text.as_str()))
}

/// What a `find` runs on what it finds: the command with the names in place
/// of `{}`, or `None` for its own `-delete`.
pub(super) fn commands(run: &Run, here: &Here<'_>) -> Vec<(Option<Vec<Word>>, Vec<PathBuf>)> {
    let names = names(run, here);
    if names.is_empty() {
        return Vec::new();
    }
    let mut found = Vec::new();
    let mut rest = run.args();
    if rest.iter().any(|w| w.text == "-delete") {
        found.push((None, names.clone()));
    }
    while let Some(at) = rest.iter().position(|w| RUNS.contains(&w.text.as_str())) {
        let after = rest.get(at + 1..).unwrap_or(&[]);
        let end = after.iter().position(|w| matches!(&*w.text, ";" | "+")).unwrap_or(after.len());
        let mut words = Vec::new();
        for word in after.iter().take(end) {
            if word.text == "{}" {
                words.extend(names.iter().filter_map(|n| n.to_str()).map(Word::plain));
            } else {
                words.push(word.clone());
            }
        }
        found.push((Some(words), Vec::new()));
        rest = after.get(end..).unwrap_or(&[]);
    }
    found
}

/// Whether a search deletes in a folder rv cannot name, or finds with a
/// program whose patterns rv does not read.
pub(super) fn deletes_unnamed(run: &Run, here: &Here<'_>) -> bool {
    let is_rm = |w: &Word| matches!(w.text.rsplit('/').next(), Some("rm" | "unlink" | "srm"));
    let words = run.args();
    let runs_rm = words
        .windows(2)
        .any(|two| matches!(two, [runs, rm] if RUNS.contains(&runs.text.as_str()) && is_rm(rm)));
    if !runs_rm && !words.iter().any(|w| w.text == "-delete") {
        return false;
    }
    !matches!(run.program(), "find" | "gfind")
        || folders(words).0.iter().any(|folder| here.is_unnamed(folder))
        || (folders(words).0.is_empty() && here.dir.is_none())
}

/// The folders a `find` starts from, and its tests.
fn folders(words: &[Word]) -> (&[Word], &[Word]) {
    let skip = words.iter().take_while(|w| matches!(&*w.text, "-H" | "-L" | "-P" | "-E")).count();
    let words = words.get(skip..).unwrap_or(&[]);
    words.split_at(words.iter().take_while(|w| !w.text.starts_with(['-', '(', '!'])).count())
}

/// The files a command prints the names of, for `… | xargs rm`: what `find`
/// finds, or what `ls` was given. Empty when rv cannot tell.
pub(super) fn names(run: &Run, here: &Here<'_>) -> Vec<PathBuf> {
    match run.program() {
        "find" | "gfind" => find(run.args(), here),
        "ls" => here.all(run.args().iter().filter(|w| !w.text.starts_with('-'))),
        _ => Vec::new(),
    }
}

fn find(words: &[Word], here: &Here<'_>) -> Vec<PathBuf> {
    let (folders, tests) = folders(words);
    let folders =
        if folders.is_empty() { here.all([&Word::plain(".")]) } else { here.all(folders) };
    let depth = tests.iter().position(|w| w.text == "-maxdepth").and_then(|at| tests.get(at + 1));
    let depth = depth.map(|w| w.text.as_str());

    // Every alternative has to say a name. One that does not finds anything.
    let mut patterns = Vec::new();
    let mut anything = false;
    for part in tests.split(|w| matches!(&*w.text, "-o" | "-or" | ",")) {
        let has = |test: &str| part.iter().any(|w| w.text == test);
        // Nothing is lost with an empty file, and `-prune` leaves things out.
        if has("-empty") || has("-prune") {
            continue;
        }
        let named: Vec<String> = part
            .windows(3)
            .chain(part.get(..2))
            .filter_map(|near| match near {
                [_, test, value] | [test, value] if !near.first().is_some_and(is_not) => {
                    pattern(&test.text, &value.text)
                }
                _ => None,
            })
            .collect();
        anything |= named.is_empty();
        patterns.extend(named);
    }
    if anything || depth == Some("0") {
        return folders;
    }
    let below = |folder: &PathBuf| {
        let folder = if depth == Some("1") { folder.clone() } else { folder.join("**") };
        patterns.iter().map(move |p| folder.join(p)).collect::<Vec<_>>()
    };
    folders.iter().flat_map(below).collect()
}

fn is_not(word: &Word) -> bool {
    matches!(&*word.text, "!" | "-not")
}

fn pattern(test: &str, value: &str) -> Option<String> {
    match test {
        "-name" => Some(value.to_owned()),
        "-iname" => Some(
            value
                .chars()
                .map(|c| match (c.to_ascii_lowercase(), c.to_ascii_uppercase()) {
                    (low, high) if low != high => format!("[{low}{high}]"),
                    _ => c.to_string(),
                })
                .collect(),
        ),
        _ => None,
    }
}
