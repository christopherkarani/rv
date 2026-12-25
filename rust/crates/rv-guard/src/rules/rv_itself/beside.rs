//! The files of the Swift rv, which is on the same computer until the switch.
//!
//! Agents may change them: the owner's choice of 25 December, for the weeks in
//! which both are tried out and new builds of the Swift rv go in every day. So
//! no rule about rv's own files names them, and the rules about folders let
//! writes in them run, which they stop in any other place that starts with a
//! dot. Two things stay as they are everywhere: files with keys in them are
//! closed (`key_files/own`), and `rm -rf` of a whole folder outside the
//! project stops.

use std::path::Path;

use crate::places::is_in;

/// Its folders and files, in the home folder.
const PLACES: [&str; 6] = [
    ".config/rv",
    ".rv",
    ".local/state/rv",
    ".config/systemd/user/rvd.service",
    "Library/LaunchAgents/dev.rv.rvd.plist",
    ".local/bin/libswiftCompatibilitySpan.dylib",
];

/// Its programs, besides `rv` itself.
pub(super) const PROGRAMS: [&str; 8] = [
    "rvd",
    "rv-cli",
    "rv-judge",
    "rv-hook-local",
    "rv-microvm",
    "rv-guest-relay",
    "rv-pty-claim",
    "rv-workspace-host",
];

/// Whether `rest`, a path in the home folder, is the Swift rv's.
pub(in crate::rules) fn is_there(rest: &Path) -> bool {
    PLACES.iter().any(|place| is_in(rest, Path::new(place))) || is_program(rest)
}

/// A program of it, or a copy such as `rvd.old`. Not `rv2`.
fn is_program(rest: &Path) -> bool {
    let in_bin = rest.parent().is_some_and(|folder| folder == Path::new(".local/bin"));
    let name = rest.file_name().and_then(|name| name.to_str()).unwrap_or("");
    let name = name.split('.').next().unwrap_or("");
    in_bin && (name == "rv" || PROGRAMS.contains(&name))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_swift_rv_is_there() {
        for path in [
            ".config/rv",
            ".config/rv/config.json",
            ".local/state/rv/log",
            ".local/bin/rv",
            ".local/bin/rvd",
            ".local/bin/rvd.old",
            ".local/bin/rv-judge",
            "Library/LaunchAgents/dev.rv.rvd.plist",
        ] {
            assert!(is_there(Path::new(path)), "{path}");
        }
        for path in [
            "",
            ".rv2",
            ".rv2/bin/rv",
            ".local/bin",
            ".local/bin/rv2",
            ".local/bin/rv2.old",
            ".local/bin/rvm",
            ".local/bin/rv/x",
            ".config",
            ".config/rvx",
            "Library/LaunchAgents",
            "Library/LaunchAgents/other.plist",
        ] {
            assert!(!is_there(Path::new(path)), "{path}");
        }
    }
}
