//! What agents may read in rv's own folders.
//!
//! The settings and kept copies are open. Files with keys and logins in them
//! are not, and neither is the log: it holds what the person asked their other
//! agents. `rv log` and `rv why` say why something stopped, without that. The
//! same goes for the keys in `~/.config/rv`, the Swift rv's folder.

use rv_core::paths::ROOT_NAME;

use crate::rules::rv_itself::spots::Name;
use crate::rules::rv_itself::words::{glob_matches, has_glob};

/// What reading a file of rv's would show.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Shows {
    /// A key or a login that rv keeps.
    Keys,
    /// What the person asked their agents, and what those answered.
    Words,
}

/// What an agent would see here that it may not. `deep` says that everything
/// below is read too.
pub(super) fn shows(name: &Name, deep: bool) -> Option<Shows> {
    let ours = name.below_home(ROOT_NAME);
    if ours.iter().any(|rest| ours_closed(rest, deep))
        || name.below_home(".config/rv").iter().any(|rest| swift_closed(rest, deep))
    {
        return Some(Shows::Keys);
    }
    let in_log = |rest: &&[String]| rest.first().is_some_and(|first| glob_matches(first, "log"));
    ours.iter().any(in_log).then_some(Shows::Words)
}

/// `~/.rv2`: `keys` and `box` hold keys and the homes of boxed agents.
fn ours_closed(rest: &[String], deep: bool) -> bool {
    let reaches = |part: &str| glob_matches(part, "keys") || glob_matches(part, "box");
    match rest.split_first() {
        None => deep,
        // Some of the files that `find ~/.rv2 -name …` finds.
        Some((first, _)) if first == "…" => true,
        Some((first, _)) if has_glob(first) => reaches(first),
        Some((first, below)) if first == "box" => box_closed(below, deep),
        Some((first, _)) => first == "keys",
    }
}

/// Images are open; anything called `home` or a volume of one is not.
fn box_closed(rest: &[String], deep: bool) -> bool {
    let is_home = |part: &String| part.contains("home") || part.contains("volume");
    match rest.split_first() {
        None => deep,
        Some((first, _)) if has_glob(first) => true,
        Some((_, _)) => rest.iter().any(is_home),
    }
}

/// `~/.config/rv`, where the Swift rv keeps its settings and boxes.
fn swift_closed(rest: &[String], deep: bool) -> bool {
    let Some((first, below)) = rest.split_first() else { return deep };
    let below: Vec<&str> = below.iter().map(String::as_str).collect();
    match first.as_str() {
        "microvm" => microvm_closed(&below, deep),
        "workspaces" => match below.as_slice() {
            [] | [_] => deep,
            [_, folder, ..] => !matches!(*folder, "cache" | "tmp" | "bin"),
        },
        name => holds_keys(name) || rest.iter().any(|part| holds_keys(part)),
    }
}

fn microvm_closed(below: &[&str], deep: bool) -> bool {
    const OPEN: [&str; 9] =
        ["kernel", "init", "rootfs", "images", "store", "downloads", "guest", "tools", "steps"];
    match below {
        [] => deep,
        ["projects"] | ["projects", _] => deep,
        ["projects", _, "homecoming", seats, ..] => {
            *seats == "seats" || has_glob(seats) || holds_keys(seats)
        }
        ["projects", _, "homecoming"] => deep,
        ["projects", _, file, ..] => {
            let open =
                ["vm.json", "boot", "project.ext4", "build.ext4", "project.img", "build.img"];
            !open.contains(file)
        }
        [name, ..] => !OPEN.iter().any(|open| name.starts_with(open)),
    }
}

fn holds_keys(name: &str) -> bool {
    const FILES: [&str; 5] =
        ["seats.json", "workspace-sessions.jsonl", "mcp.json", "secrets.json", "keys"];
    const PARTS: [&str; 7] = ["token", "auth", "secret", "credential", "private", ".key", ".pem"];
    FILES.iter().any(|file| glob_matches(name, file))
        || PARTS.iter().any(|part| name.contains(part))
}
