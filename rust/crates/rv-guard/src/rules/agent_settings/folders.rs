//! The folders that an agent may start in, when the command names more than
//! one, or one that is not there yet.

use std::path::{Component, Path, PathBuf};

use rv_core::ToolCall;
use rv_shell::{Joint, Run};

use crate::rules::rv_itself::words::{glob_matches, has_glob};
use crate::{Around, places};

/// How many folders rv looks into before it says that it cannot tell.
const MOST_FOLDERS: usize = 4_000;

/// `for d in ../*/; do (cd "$d" && claude …)`: the folder is a pattern, and
/// each that it can stand for counts.
pub(super) fn of_pattern(pattern: &Path) -> Option<Vec<PathBuf>> {
    let mut found = vec![PathBuf::new()];
    for part in pattern.components() {
        let name = part.as_os_str().to_str()?;
        if !matches!(part, Component::Normal(_)) || !has_glob(name) {
            found.iter_mut().for_each(|folder| folder.push(name));
            continue;
        }
        let mut next = Vec::new();
        for folder in found {
            next.extend(in_folder(&folder)?.into_iter().filter(|(own, _)| glob_matches(name, own)));
            if next.len() > MOST_FOLDERS {
                return None;
            }
        }
        found = next.into_iter().map(|(_, folder)| folder).collect();
    }
    found.retain(|folder| folder.is_dir());
    (!found.is_empty()).then_some(found)
}

/// The folders in one, with their names. None where there is no folder.
fn in_folder(folder: &Path) -> Option<Vec<(String, PathBuf)>> {
    let Ok(entries) = std::fs::read_dir(folder) else { return Some(Vec::new()) };
    let mut found = Vec::new();
    for entry in entries {
        let entry = entry.ok()?;
        // A link may lead to a folder.
        if entry.file_type().is_ok_and(|kind| kind.is_dir() || kind.is_symlink()) {
            found.push((entry.file_name().to_str()?.to_owned(), entry.path()));
        }
        if found.len() > MOST_FOLDERS {
            return None;
        }
    }
    Some(found)
}

/// Where a `cd` to something that only the shell knows can lead: `runs` are
/// the commands up to the start.
pub(super) fn of_unknown(runs: &[Run], call: &ToolCall, around: &Around) -> Option<Vec<PathBuf>> {
    let (at, run) = runs.iter().enumerate().rfind(|(_, run)| {
        matches!(run.program(), "cd" | "pushd") && run.args().iter().any(|word| !word.exact)
    })?;
    let to = &run.args().iter().find(|word| !word.exact)?.text;
    let place = |word: &str, run: &Run| places::of_word(word, run, call, around);
    // `cd ${REPO:-.}`, `cd "${1:-$PWD}"`: rv takes what the command itself says.
    let to = if matches!(&**to, "$PWD" | "${PWD}" | "$(pwd)") { "." } else { to };
    if !to.contains(['$', '`', '…']) {
        let folder = place(to, run)?;
        return folder.is_dir().then(|| vec![folder]);
    }
    // `ls -d */ | while read -r d; do (cd "$d" && claude …); done`
    let to = to.trim_end_matches('/');
    let name = to.strip_prefix('$')?.trim_start_matches('{').trim_end_matches('}');
    let before = runs.get(..at)?;
    let read = before.iter().rposition(|run| run.program() == "read")?;
    let reads = before.get(read)?;
    if reads.joint != Joint::Pipe || !reads.args().iter().any(|word| word.text == name) {
        return None;
    }
    let mut listing = before.get(..read)?.iter().rev();
    let lists = listing.find(|run| {
        !matches!(run.program(), "grep" | "sort" | "uniq" | "head" | "tail" | "shuf")
    })?;
    let is_deep = match lists.program() {
        "ls" => {
            lists.args().iter().any(|word| word.text.starts_with('-') && word.text.contains('R'))
        }
        "find" => true,
        _ => return None,
    };
    let is_own = |word: &&rv_shell::Word| !word.text.starts_with('-');
    let mut named: Vec<PathBuf> = Vec::new();
    for word in lists.args().iter().take_while(|word| !is_deep || is_own(word)).filter(is_own) {
        let folder = word.exact.then(|| place(&word.text, lists)).flatten()?;
        named.extend(if has_glob(&word.text) { of_pattern(&folder)? } else { vec![folder] });
    }
    // The names are read from the folder that `cd` starts in.
    named.push(place(".", lists)?);
    // `find -type d` names no links.
    let mut words = lists.args().windows(2);
    let has_links = !words.any(|pair| pair.iter().map(|word| &*word.text).eq(["-type", "d"]));
    below(named, is_deep, has_links)
}

/// These folders and those in them, `deep` or only one step. Links to folders
/// count too, and nothing below them.
fn below(named: Vec<PathBuf>, deep: bool, has_links: bool) -> Option<Vec<PathBuf>> {
    let first = named.len();
    let mut all = named;
    let mut links = Vec::new();
    let mut at = 0;
    while let Some(folder) = all.get(at).filter(|_| deep || at < first).cloned() {
        for (_, folder) in in_folder(&folder)? {
            if folder.is_symlink() {
                links.push(folder);
            } else {
                all.push(folder);
            }
        }
        if all.len() + links.len() > MOST_FOLDERS {
            return None;
        }
        at += 1;
    }
    all.extend(links.into_iter().filter(|link| (has_links || !deep) && link.is_dir()));
    Some(all)
}

/// `git worktree add ../x`, before this start: a new folder with what this
/// project holds, unless the command names another commit. That one may hold
/// other settings.
pub(super) fn is_a_worktree(
    folder: &Path,
    runs: &[Run],
    call: &ToolCall,
    around: &Around,
) -> Option<PathBuf> {
    const VALUED: [&str; 3] = ["-b", "-B", "--reason"];
    const OWN: [&str; 7] =
        ["HEAD", "@", "main", "master", "origin/main", "origin/master", "origin/HEAD"];
    runs.iter().find_map(|run| {
        let words: Vec<&str> = run.args().iter().map(|word| &*word.text).collect();
        let options =
            words.strip_prefix(&["worktree", "add"]).filter(|_| run.program() == "git")?;
        let mut named = options.iter().enumerate().filter(|(at, word)| {
            let is_value = at.checked_sub(1).and_then(|at| options.get(at));
            !word.starts_with('-') && !is_value.is_some_and(|before| VALUED.contains(before))
        });
        let (_, path) = named.next()?;
        let is_own = named.all(|(_, commit)| OWN.contains(commit));
        let place = places::of_word(path, run, call, around)?;
        (is_own && folder.starts_with(place)).then(|| places::of_word(".", run, call, around))?
    })
}
