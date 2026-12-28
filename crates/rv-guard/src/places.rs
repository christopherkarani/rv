//! Where a word or a path really points.
//!
//! Every rule that protects a place asks here, so that `~`, `$HOME`, `..`, a
//! `cd` before the command, a link and another spelling of the same name are
//! handled once.

use std::path::{Component, Path, PathBuf};

use rv_core::ToolCall;
use rv_shell::{Run, START, TEMP, TOP, Word};

use crate::Around;
use crate::rules::rv_itself::words::{glob_matches, has_glob};

/// Where a command's word points, by its text alone. `None` when the word
/// starts with something rv does not know, or the command runs in a folder
/// rv does not know.
#[must_use]
pub fn of_word(word: &str, run: &Run, call: &ToolCall, around: &Around) -> Option<PathBuf> {
    let full = from_known(word, call, around).or_else(|| {
        if word.starts_with(['$', '~', '`']) {
            return None;
        }
        let dir = run.dir.as_deref()?;
        let from = match from_known(dir.to_str()?, call, around) {
            Some(dir) => dir,
            None => call.cwd.as_deref()?.join(dir),
        };
        Some(from.join(word))
    })?;
    Some(tidy(&full))
}

/// A path that starts at a folder rv knows by name.
fn from_known(text: &str, call: &ToolCall, around: &Around) -> Option<PathBuf> {
    let below = |start: &str, folder: Option<&Path>| {
        let rest = text.strip_prefix(start).filter(|r| r.is_empty() || r.starts_with('/'))?;
        Some(folder?.join(rest.trim_start_matches('/')))
    };
    from_home_or_root(text, around)
        .or_else(|| below(START, call.cwd.as_deref()))
        .or_else(|| below(TOP, around.project.as_deref()))
        .or_else(|| below(TEMP, Some(Path::new("/tmp"))))
}

/// The word with `…` for every part that rv does not know, which is some
/// name: `packages/$p/dist`. `None` when it starts with such a part.
pub(crate) fn with_some_name(word: &Word) -> Option<Word> {
    let known = ["$HOME", START, TOP, TEMP].into_iter().find(|known| {
        word.text.strip_prefix(known).is_some_and(|rest| rest.starts_with(['/', '$']))
    });
    let (start, rest) = word.text.split_at(known.map_or(0, str::len));
    if known.is_none() && rest.starts_with(['$', '`', '~']) && !rest.starts_with("~/") {
        return None;
    }
    Some(Word::plain(&format!("{start}{}", named(rest))))
}

/// The text with `…` for every `$NAME`, `${…}`, `$(…)` and `$…`.
fn named(text: &str) -> String {
    let mut out = String::new();
    let mut rest = text;
    while let Some((before, after)) = rest.split_once('$') {
        out.push_str(before);
        out.push('…');
        let end = match after.chars().next() {
            Some('{') => after.find('}').map_or(after.len(), |at| at + 1),
            Some('(') => after.rfind(')').map_or(after.len(), |at| at + 1),
            Some(c) if c.is_alphanumeric() || c == '_' => {
                after.find(|c: char| !c.is_alphanumeric() && c != '_').unwrap_or(after.len())
            }
            Some(c) => c.len_utf8(),
            None => 0,
        };
        rest = after.get(end..).unwrap_or("");
    }
    out + rest
}

/// Where the agent's own file tool points.
#[must_use]
pub fn of_file(path: &Path, call: &ToolCall, around: &Around) -> PathBuf {
    let known = path.to_str().and_then(|text| from_home_or_root(text, around));
    let from = call.cwd.as_deref().unwrap_or(Path::new("/"));
    tidy(&known.unwrap_or_else(|| from.join(path)))
}

/// Folders right in the home folder with what a person collects there. No
/// program makes that again.
const COLLECTED: [&str; 14] = [
    "applications",
    "desktop",
    "documents",
    "downloads",
    "dropbox",
    "google drive",
    "library",
    "movies",
    "music",
    "onedrive",
    "pictures",
    "public",
    "templates",
    "videos",
];

/// The project, or without Git the folder that the agent runs in.
pub(crate) fn workplace<'a>(call: &'a ToolCall, around: &'a Around) -> Option<&'a Path> {
    let here = call.cwd.as_deref().filter(|here| is_workplace(here, &around.home));
    around.project.as_deref().or(here)
}

/// Whether an agent that runs in this folder works on what is in it, although
/// there is no Git project: `~/shop`, but not the home folder, `~/Documents`
/// or `~/.config/app`.
fn is_workplace(folder: &Path, home: &Path) -> bool {
    let is_one = |folder: &Path, home: &Path| {
        let rest = folder.strip_prefix(home).ok().and_then(Path::to_str);
        let Some(rest) = rest.filter(|_| is_in(folder, home)) else { return false };
        let rest = rest.to_lowercase();
        let mut names = rest.split('/');
        !rest.is_empty()
            && !COLLECTED.contains(&&*rest)
            && !rest.starts_with("library/")
            && !names.any(|name| name.starts_with('.'))
    };
    is_one(folder, home) && is_one(&real(folder), &real(home))
}

/// Whether a Git project lies anywhere in what `rm` would take away here:
/// `clients` with `clients/shop/.git`, a worktree, whose `.git` is a file, or
/// what `shop*` matches. Also when there is too much in it to look at all.
/// Packages that were downloaded are not looked at.
pub(crate) fn holds_a_repository(place: &Path) -> bool {
    // A folder that a build fills can hold tens of thousands of files.
    const MOST: usize = 60_000;
    const DOWNLOADED: [&str; 3] = ["node_modules", ".venv", "bower_components"];
    let mut left = MOST;
    // The names in a folder, and whether each is a folder too.
    let mut inside = |folder: &Path| -> Option<Vec<(String, bool)>> {
        let Ok(entries) = std::fs::read_dir(folder) else { return Some(Vec::new()) };
        let mut names = Vec::new();
        for entry in entries.flatten() {
            left = left.checked_sub(1)?;
            let is_folder = entry.file_type().is_ok_and(|kind| kind.is_dir());
            names.push((entry.file_name().to_string_lossy().into_owned(), is_folder));
        }
        Some(names)
    };
    // What the patterns in the place's name stand for.
    let mut folders = vec![PathBuf::new()];
    for part in place {
        let part = part.to_string_lossy();
        if !has_glob(&part) {
            folders.iter_mut().for_each(|folder| folder.push(&*part));
            continue;
        }
        if part.contains("**") {
            // It may be any folder below, and none.
            break;
        }
        // `shop*(N)`: what stands in the brackets is about the matches.
        let pattern = part.split('(').next().unwrap_or("");
        let mut matched = Vec::new();
        for folder in &folders {
            let Some(names) = inside(folder) else { return true };
            let names = names.iter().filter(|(name, _)| glob_matches(pattern, name));
            matched.extend(names.map(|(name, _)| folder.join(name)));
        }
        folders = matched;
    }
    // A link goes by itself, without what it leads to.
    folders.retain(|folder| folder.symlink_metadata().is_ok_and(|it| it.is_dir()));
    while let Some(folder) = folders.pop() {
        if folder.file_name().is_some_and(|name| DOWNLOADED.iter().any(|it| name == *it)) {
            continue;
        }
        let Some(names) = inside(&folder) else { return true };
        if names.iter().any(|(name, _)| name == ".git") {
            return true;
        }
        let names = names.iter().filter(|(_, is_folder)| *is_folder);
        folders.extend(names.map(|(name, _)| folder.join(name)));
    }
    false
}

/// The same place with links followed, as far as it exists on the disk.
/// Rules that protect rv and key files check both names.
#[must_use]
pub fn real(place: &Path) -> PathBuf {
    for there in place.ancestors() {
        if let Ok(real) = std::fs::canonicalize(there) {
            let rest = place.strip_prefix(there).unwrap_or(Path::new(""));
            // Joining an empty rest would add a slash at the end.
            return if rest.as_os_str().is_empty() { real } else { real.join(rest) };
        }
    }
    place.to_owned()
}

/// The same, but a link at the very end stays the link it is: that is what
/// `rm` and `mv` take away.
#[must_use]
pub fn real_folder(place: &Path) -> PathBuf {
    match (place.parent(), place.file_name()) {
        (Some(folder), Some(name)) => real(folder).join(name),
        _ => place.to_owned(),
    }
}

/// How many folders below a temporary folder a place is: 0 for `/tmp` itself
/// and `None` for anything else.
#[must_use]
pub fn depth_in_temp(place: &Path) -> Option<usize> {
    let place = place.strip_prefix("/private").map_or(place.to_owned(), |p| Path::new("/").join(p));
    let of_user = |rest: &Path| rest.components().nth(2).is_some_and(|c| c.as_os_str() == "T");
    if let Some(rest) = place.strip_prefix("/var/folders").ok().filter(|rest| of_user(rest)) {
        return Some(rest.components().count() - 3);
    }
    let rest = ["/tmp", "/var/tmp"].iter().find_map(|root| place.strip_prefix(root).ok())?;
    Some(rest.components().count())
}

/// Whether `place` is `folder` or something in it. Upper and lower case are
/// the same here, because they are on a Mac's disk.
#[must_use]
pub fn is_in(place: &Path, folder: &Path) -> bool {
    let mut parts = place.components();
    folder.components().all(|wanted| {
        parts.next().is_some_and(|part| part.as_os_str().eq_ignore_ascii_case(wanted.as_os_str()))
    })
}

fn from_home_or_root(text: &str, around: &Around) -> Option<PathBuf> {
    if let Some(rest) = ["~", "$HOME", "${HOME}"].iter().find_map(|h| text.strip_prefix(h)) {
        let ends = rest.is_empty() || rest.starts_with('/');
        return ends.then(|| around.home.join(rest.trim_start_matches('/')));
    }
    text.starts_with('/').then(|| PathBuf::from(text))
}

/// Removes `.` and `..` by name.
pub(crate) fn tidy(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            part => out.push(part),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn case_does_not_matter_and_names_must_match_whole() {
        let folder = Path::new("/Users/ann/.rv");
        assert!(is_in(Path::new("/Users/ann/.RV/config.json"), folder));
        assert!(is_in(folder, folder));
        assert!(!is_in(Path::new("/Users/ann/.rv-old/config.json"), folder));
        assert!(!is_in(Path::new("/Users/ann"), folder));
    }

    #[test]
    fn a_word_that_is_known_in_part() {
        let read = |text: &str| {
            let word = Word { exact: false, ..Word::plain(text) };
            with_some_name(&word).map(|word| word.text)
        };
        assert_eq!(read("a/$p/b").as_deref(), Some("a/…/b"));
        assert_eq!(read("a-${x:-y}.log").as_deref(), Some("a-….log"));
        assert_eq!(read("$HOME/$x").as_deref(), Some("$HOME/…"));
        assert_eq!(read("~/$x").as_deref(), Some("~/…"));
        assert_eq!(read("$p/a"), None);
        assert_eq!(read("$(…)"), None);
    }

    #[test]
    fn temporary_folders() {
        let depth = |place: &str| depth_in_temp(Path::new(place));
        assert_eq!(depth("/tmp"), Some(0));
        assert_eq!(depth("/private/tmp/a/b"), Some(2));
        assert_eq!(depth("/private/var/folders/x/yy/T/a"), Some(1));
        assert_eq!(depth("/var/folders/x/yy/C/a"), None);
        assert_eq!(depth("/tmpfoo/a"), None);
        assert_eq!(depth("/var/log"), None);
    }

    #[cfg(unix)]
    #[test]
    fn a_link_is_followed_also_for_a_file_that_is_not_there_yet() {
        let folder = std::env::temp_dir().join(format!("rv-places-{}", std::process::id()));
        let folder = {
            std::fs::create_dir_all(folder.join("target")).unwrap();
            std::fs::canonicalize(folder).unwrap()
        };
        std::os::unix::fs::symlink(folder.join("target"), folder.join("link")).unwrap();
        assert_eq!(real(&folder.join("link/new.json")), folder.join("target/new.json"));
        assert_eq!(real(&folder.join("target")), folder.join("target"));
        assert_eq!(real_folder(&folder.join("link")), folder.join("link"));
        assert_eq!(real_folder(&folder.join("link/x")), folder.join("target/x"));
        std::fs::remove_dir_all(folder).unwrap();
    }
}
