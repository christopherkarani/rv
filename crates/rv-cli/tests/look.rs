//! One place decides how rv looks. A screen that prints by itself, or brings
//! a colour or a mark of its own, is found here.

#![allow(missing_docs, clippy::unwrap_used)]

use std::path::{Path, PathBuf};

/// What only `src/look` may do.
const OWN: [&str; 22] = [
    "println!",
    "print!",
    "eprintln!",
    "eprint!",
    "anstyle",
    "anstream",
    "\\x1b",
    "\\u{1b}",
    "Style::",
    "\"◆",
    "\"✓",
    "\"✕",
    "\"↶",
    "\"◐",
    "\"●",
    "\"○",
    "▌\"",
    "\"→",
    "\"> ",
    "(y/N)",
    "\"Usage",
    // The name to type changes at the switch: `look::typed`, `COMMAND_NAME`.
    "rv2 ",
];

/// These speak to a program and not to a person.
const FOR_PROGRAMS: [&str; 1] = ["hook.rs"];

fn files(folder: &Path, found: &mut Vec<PathBuf>) {
    for entry in std::fs::read_dir(folder).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            files(&path, found);
        } else {
            found.push(path);
        }
    }
}

#[test]
fn the_screens_print_only_through_the_look() {
    let src = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut all = Vec::new();
    files(&src, &mut all);
    let mut wrong = Vec::new();
    for path in all {
        let name = path.strip_prefix(&src).unwrap();
        let is_other = name.starts_with("look")
            || name.ends_with("tests.rs")
            || FOR_PROGRAMS.iter().any(|other| name == Path::new(other));
        if is_other {
            continue;
        }
        let text = std::fs::read_to_string(&path).unwrap();
        let code = text.split("#[cfg(test)]\nmod tests {").next().unwrap();
        for (at, line) in code.lines().enumerate() {
            let line = line.trim_start();
            let own = OWN.iter().find(|own| !line.starts_with("//") && line.contains(**own));
            if let Some(own) = own {
                wrong.push(format!("{}:{}: {own}", name.display(), at + 1));
            }
        }
    }
    assert!(wrong.is_empty(), "print through crate::look instead:\n{}", wrong.join("\n"));
}
