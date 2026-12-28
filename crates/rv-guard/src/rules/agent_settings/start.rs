//! The folder an agent starts in. Its settings can keep the agent from asking
//! rv, and a new session takes them as they are, without a word.

use std::path::{Path, PathBuf};

use rv_core::{Stop, ToolCall};
use rv_shell::{RedirectKind, Run};

use super::agents::{self, Tool};
use super::{files, folders, settings_in};
use crate::rules::rv_itself::touch::{self, How, Look};
use crate::rules::rv_itself::words::glob_matches;
use crate::{Around, places, rules::stop};

/// The settings that a project has for an agent.
fn settings_of(tool: Tool) -> &'static [&'static str] {
    match tool {
        Tool::Claude => &[".claude/settings.json", ".claude/settings.local.json"],
        Tool::Codex => &[".codex/config.toml"],
        Tool::Opencode => &[
            "opencode.json",
            "opencode.jsonc",
            ".opencode/opencode.json",
            ".opencode/opencode.jsonc",
        ],
        _ => &[],
    }
}

/// `cd ../shop && claude -p …`, where the shop's settings turn hooks off, or
/// where rv cannot tell. `at` is where the start stands among all commands.
pub(super) fn on_agent(
    run: &Run,
    (at, runs): (usize, &[Run]),
    call: &ToolCall,
    around: &Around,
    part: &str,
) -> Option<Stop> {
    let started = agents::started(run)?;
    let settings = settings_of(started.tool);
    if settings.is_empty() || started.only_asks() {
        return None;
    }
    let cannot = |why: &str, instead: &str| {
        let way = format!("starts an agent that rv cannot watch ({why})");
        Some(Stop { instead: Some(instead.to_owned()), ..stop("rv/without-rv", &way, part) })
    };
    let before = runs.get(..at).unwrap_or(&[]);
    let folders = match places::of_word(".", run, call, around) {
        Some(folder) => match folders::of_pattern(&folder) {
            Some(all) if !folder.is_dir() => all,
            _ => vec![folder],
        },
        None => folders::of_unknown(before, call, around).unwrap_or_default(),
    };
    if folders.is_empty() {
        return cannot("rv cannot tell in which folder", "start it in a folder that you name");
    }
    // `codex -C ../shop`, `opencode ../shop`
    let named = started.args.iter().filter(|_| started.tool != Tool::Claude).filter_map(|word| {
        let word = word.split_once('=').filter(|_| word.starts_with('-')).map_or(&**word, |w| w.1);
        places::of_word(word, run, call, around).filter(|place| place.is_dir())
    });
    // `mkdir x`, and what `mktemp` makes: nothing is in it.
    let is_new = |folder: &Path| {
        let makes = |run: &Run| {
            let mut words = run.args().iter().filter(|_| run.program() == "mkdir");
            words.any(|word| {
                places::of_word(&word.text, run, call, around).as_deref() == Some(folder)
            })
        };
        folder.to_string_lossy().contains("XXX") || runs.iter().any(makes)
    };
    for mut folder in folders.into_iter().chain(named) {
        if call.cwd.as_ref() != Some(&folder) && !folder.is_dir() && !is_new(&folder) {
            // What Git puts there is what is here.
            let Some(from) = folders::is_a_worktree(&folder, before, call, around) else {
                let instead = "start it in a command of its own, once the folder is there";
                return cannot("its folder is not there yet", instead);
            };
            folder = from;
        }
        if let Some(file) = turned_off(started.tool, &folder, around) {
            let file = file.strip_prefix(&folder).unwrap_or(&file).display().to_string();
            let instead = format!("let {file} leave the hooks on");
            return cannot(&format!("{file} switches its hooks off"), &instead);
        }
    }
    let others = runs.iter().enumerate().filter(|(own, _)| *own != at).map(|(_, run)| run);
    let changes = |look: &Look| {
        if says_all(started.tool, &look.run) {
            return false;
        }
        let mut changed = look.touches.iter().filter(|touch| touch.how.changes());
        changed.any(|touch| {
            // `ln -s /tmp/x .claude`, `unzip x.zip -d .claude`
            let brings = touch.how == How::Writes && look.run.program() != "mkdir";
            files::is_or_holds(&touch.name, settings, touch.deep || brings)
        })
    };
    let is_changed = others
        .flat_map(|run| touch::look(run, crate::rules::Goes::default(), call, around))
        .any(|it| changes(&it));
    is_changed
        .then(|| cannot("its settings change just before", "start it in a command of its own"))
        .flatten()
}

/// `echo '{}' > .claude/settings.json`: the command itself says what it
/// writes over the settings, and that leaves the hooks on.
fn says_all(tool: Tool, run: &Run) -> bool {
    let words: Vec<&str> = run.args().iter().map(|word| word.text.as_str()).collect();
    let text = match (run.program(), run.fed.as_deref()) {
        ("echo", _) => words.join(" "),
        ("printf", _) if words.len() == 1 => words.concat(),
        ("cat", Some(fed)) if words.is_empty() => fed.to_owned(),
        _ => return false,
    };
    let is_known =
        run.args().iter().all(|word| word.exact) && !text.contains(['\\', '%', '$', '`']);
    let is_whole = run.redirects.iter().all(|to| {
        matches!(to.kind, RedirectKind::Overwrite | RedirectKind::Read) && to.target.exact
    });
    is_known && is_whole && !turns_off(tool, &text)
}

/// The settings file for a folder, there or above it, that keeps an agent from
/// asking rv. One that rv cannot read may say anything.
fn turned_off(tool: Tool, folder: &Path, around: &Around) -> Option<PathBuf> {
    let above = folder.ancestors().take_while(|folder| *folder != around.home);
    let mut all = above.flat_map(|folder| settings_of(tool).iter().map(|file| folder.join(file)));
    all.find(|file| {
        let is_off = |text: String| turns_off(tool, &text);
        std::fs::symlink_metadata(file).is_ok() && settings_in(file).is_none_or(is_off)
    })
}

fn turns_off(tool: Tool, text: &str) -> bool {
    match tool {
        Tool::Claude => files::switches_hooks_off(text),
        // `"h\u006foks"` is the same name.
        _ if text.contains("\\u00") => true,
        Tool::Codex => {
            let bare = text.replace([' ', '\t', '"', '\''], "");
            bare.contains("features") && bare.contains("hooks=false")
        }
        // `"plugins": ["-rv"]`, `"-*"`
        _ => text
            .split(['"', '\''])
            .any(|word| word.strip_prefix('-').is_some_and(|name| glob_matches(name, "rv"))),
    }
}
