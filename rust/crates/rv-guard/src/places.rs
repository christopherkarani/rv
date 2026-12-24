//! Where a word or a path really points.
//!
//! Every rule that protects a place asks here, so that `~`, `$HOME`, `..`, a
//! `cd` before the command, a link and another spelling of the same name are
//! handled once.

use std::path::{Component, Path, PathBuf};

use rv_core::ToolCall;
use rv_shell::Run;

use crate::Around;

/// Where a command's word points, by its text alone. `None` when the word
/// starts with something rv does not know, or the command runs in a folder
/// rv does not know.
#[must_use]
pub fn of_word(word: &str, run: &Run, call: &ToolCall, around: &Around) -> Option<PathBuf> {
    let full = from_home_or_root(word, around).or_else(|| {
        if word.starts_with(['$', '~', '`']) {
            return None;
        }
        let dir = run.dir.as_deref()?;
        let from = match from_home_or_root(dir.to_str()?, around) {
            Some(dir) => dir,
            None => call.cwd.as_deref()?.join(dir),
        };
        Some(from.join(word))
    })?;
    Some(tidy(&full))
}

/// Where the agent's own file tool points.
#[must_use]
pub fn of_file(path: &Path, call: &ToolCall, around: &Around) -> PathBuf {
    let known = path.to_str().and_then(|text| from_home_or_root(text, around));
    let from = call.cwd.as_deref().unwrap_or(Path::new("/"));
    tidy(&known.unwrap_or_else(|| from.join(path)))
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
fn tidy(path: &Path) -> PathBuf {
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
        let folder = Path::new("/Users/ann/.rv2");
        assert!(is_in(Path::new("/Users/ann/.RV2/config.json"), folder));
        assert!(is_in(folder, folder));
        assert!(!is_in(Path::new("/Users/ann/.rv2-old/config.json"), folder));
        assert!(!is_in(Path::new("/Users/ann"), folder));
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
        std::fs::remove_dir_all(folder).unwrap();
    }
}
