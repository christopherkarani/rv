//! Which files a command writes, deletes or moves, by the words it is given.
//!
//! One table for every rule that asks "where does this land".
//! [`crate::places`] then says where a word points.

use std::path::{Path, PathBuf};

use rv_core::ToolCall;
use rv_shell::{RedirectKind, Run, Word};

use crate::{Around, args, places};

/// What happens to a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Act {
    /// Made, filled, replaced or added to.
    Write,
    /// Gone afterwards.
    Delete,
    /// Gone with everything in it, and nothing asks first: `rm -rf`.
    Wipe,
    /// Somewhere else afterwards.
    Move,
    /// It and all it holds get another owner or other rights.
    Own,
}

/// One file or folder that a command changes.
#[derive(Debug, Clone)]
pub(crate) struct Touch {
    pub(crate) act: Act,
    pub(crate) word: Word,
    /// What a copy or a move puts into `word` when that is a folder.
    pub(crate) names: Vec<String>,
}

/// Every file a command names to change it, redirects first.
pub(crate) fn touches(run: &Run) -> Vec<Touch> {
    let writes = run.redirects.iter().filter(|r| r.kind != RedirectKind::Read);
    let mut found: Vec<Touch> = writes.map(|r| touch(Act::Write, &r.target)).collect();
    let args = run.args();
    let all = |act, valued: &[&str]| -> Vec<Touch> {
        args::split(args, valued).plain.into_iter().map(|word| touch(act, word)).collect()
    };
    match run.program() {
        "rm" | "grm" | "srm" => {
            let options = args::split(args, &[]);
            let wipes = (options.has(&["r", "R"]) || options.has_long("recursive", 1))
                && (options.has(&["f"]) || options.has_long("force", 1));
            found.extend(all(if wipes { Act::Wipe } else { Act::Delete }, &[]));
        }
        "rimraf" => found.extend(all(Act::Wipe, &[])),
        "rmdir" | "unlink" | "trash" | "trash-put" => found.extend(all(Act::Delete, &[])),
        "shred" => found.extend(all(Act::Delete, &["n", "s", "iterations", "size"])),
        // What `-exec rm` deletes is a command of its own.
        "find" | "gfind" if args.iter().any(|word| word.text == "-delete") => {
            found.extend(rv_shell::found(&run.words).iter().map(|word| touch(Act::Wipe, word)));
        }
        "truncate" | "gtruncate" => {
            found.extend(all(Act::Write, &["s", "r", "size", "reference"]));
        }
        "touch" | "gtouch" => {
            found.extend(all(Act::Write, &["d", "r", "t", "A", "date", "reference", "time"]));
        }
        "tee" | "gtee" | "sponge" => found.extend(all(Act::Write, &[])),
        "mv" | "gmv" | "cp" | "gcp" | "install" | "ginstall" | "ln" | "gln" | "ditto" | "rsync" => {
            found.extend(copies(run));
        }
        "chmod" | "chown" | "chgrp" if args::split(args, &[]).has(&["R", "recursive"]) => {
            found.extend(all(Act::Own, &["reference"]).into_iter().skip(1));
        }
        "sed" | "gsed" | "perl" | "ruby" | "awk" | "gawk" => found.extend(edits(run)),
        "dd" => {
            let of = args.iter().filter_map(|w| w.text.strip_prefix("of=").map(|to| part(w, to)));
            found.extend(of.map(|word| touch(Act::Write, &word)));
        }
        "tar" | "gtar" | "bsdtar" => found.extend(tar(run)),
        "git" => found.extend(git_rm(args)),
        "curl" => found.extend(valued(args, &["o", "output"])),
        "wget" => found.extend(valued(args, &["O", "output-document"])),
        "sort" => found.extend(valued(args, &["o", "output"])),
        _ => {}
    }
    // No file is called nothing: `d=""; rm -rf "$d"` deletes none.
    found.retain(|touch| !touch.word.exact || !touch.word.text.is_empty());
    found
}

/// `git -C app rm -r src`: Git's own delete. With `--cached` it only forgets,
/// and with `-n` it only says what it would do.
fn git_rm(args: &[Word]) -> Vec<Touch> {
    let git = args::split(args, &["C", "c", "git-dir", "work-tree"]);
    let Some((_, files)) = git.plain.split_first().filter(|(command, _)| command.text == "rm")
    else {
        return Vec::new();
    };
    if git.has_long("cached", 2) || git.has(&["n", "dry-run"]) && !git.has(&["no-dry-run"]) {
        return Vec::new();
    }
    let place = |word: &Word| match git.value(&["C"]) {
        Some(folder) if !word.text.starts_with(['/', '~']) => {
            part(word, &format!("{folder}/{}", word.text))
        }
        _ => word.clone(),
    };
    files.iter().map(|word| touch(Act::Delete, &place(word))).collect()
}

fn touch(act: Act, word: &Word) -> Touch {
    Touch { act, word: word.clone(), names: Vec::new() }
}

/// A part of a word, as well known as the whole.
fn part(word: &Word, text: &str) -> Word {
    Word { exact: word.exact, ..Word::plain(text) }
}

/// The files that options such as `-o FILE` name.
fn valued(args: &[Word], names: &[&str]) -> Vec<Touch> {
    let found = args::split(args, names);
    found.value(names).map(|file| touch(Act::Write, &unchecked(file))).into_iter().collect()
}

/// An option's value has lost whether rv knew all of it; a `$` says no.
fn unchecked(text: &str) -> Word {
    Word { exact: !text.contains('$') || text.starts_with("$HOME"), ..Word::plain(text) }
}

/// `cp a b dir`, `cp -t dir a b` and their like.
fn copies(run: &Run) -> Vec<Touch> {
    let program = run.program().trim_start_matches('g');
    let valued: &[&str] = match program {
        "install" => &["m", "o", "g", "S", "t", "mode", "owner", "group", "target-directory"],
        "rsync" => &[
            "e",
            "f",
            "B",
            "M",
            "T",
            "rsh",
            "exclude",
            "include",
            "filter",
            "files-from",
            "exclude-from",
            "include-from",
            "partial-dir",
            "log-file",
            "bwlimit",
            "port",
        ],
        _ => &["t", "S", "target-directory", "suffix"],
    };
    let args = args::split(run.args(), valued);
    // `install -d` only makes folders.
    if program == "install" && args.has(&["d", "directory"]) {
        return Vec::new();
    }
    let into = args.value(&["t", "target-directory"]).map(unchecked);
    let (sources, to) = match (&into, args.plain.split_last()) {
        (Some(into), _) => (args.plain.as_slice(), into),
        // `ln -s x` makes its link right here.
        (None, Some((to, sources))) if !sources.is_empty() => (sources, *to),
        _ => return Vec::new(),
    };
    let name = |word: &&Word| match word.text.rsplit_once('/') {
        // `cp -r dir/. ~` and rsync's `dir/` hand over what is inside.
        Some((_, "" | ".")) if program == "rsync" || word.text.ends_with("/.") => None,
        _ => Path::new(&word.text).file_name().and_then(|n| n.to_str()).map(str::to_owned),
    };
    let mut found = Vec::new();
    let moves = match program {
        "mv" => true,
        "rsync" => args.has(&["remove-source-files"]),
        _ => false,
    };
    if moves {
        found.extend(sources.iter().map(|word| touch(Act::Move, word)));
    }
    // `rsync … host:path` writes on another computer.
    let away = program == "rsync" && to.text.split('/').next().is_some_and(|w| w.contains(':'));
    if !away {
        // `rsync --delete` leaves nothing in the folder but the copy.
        let clears = args.options.iter().any(|(name, _)| name.starts_with("delete"));
        let act = if program == "rsync" && clears { Act::Delete } else { Act::Write };
        found.push(Touch {
            act,
            word: to.clone(),
            names: sources.iter().filter_map(name).collect(),
        });
    }
    found
}

/// How many of the arguments can be options of `perl` or `ruby` itself. In
/// `perl -e 'exec @ARGV' find x -iname y` the words from `find` on are for the
/// program; the options of an editor there still count.
pub(crate) fn own_options(run: &Run) -> usize {
    let args = run.args();
    let code = run.code.and_then(|at| at.checked_sub(1));
    let Some(code) = code.filter(|_| matches!(run.program(), "perl" | "ruby")) else {
        return args.len();
    };
    let rest = args.get(code + 1..).unwrap_or(&[]);
    let first = rest.iter().position(|word| !word.text.starts_with('-'));
    let edits = |word: &Word| {
        let name = word.text.rsplit('/').next().unwrap_or("");
        matches!(name, "perl" | "ruby" | "sed" | "gsed")
    };
    first.filter(|_| !rest.iter().any(edits)).map_or(args.len(), |first| code + 1 + first)
}

/// Programs that change a file in place: `sed -i`, `perl -pi -e`,
/// `gawk -i inplace`.
fn edits(run: &Run) -> Vec<Touch> {
    let args = run.args();
    let code = run.code.and_then(|at| at.checked_sub(1));
    let text = code.and_then(|at| args.get(at)).map_or("", |w| w.text.as_str());
    let program = run.program();
    let awk = program.ends_with("awk");
    let in_place = args.iter().take(own_options(run)).enumerate().any(|(at, word)| {
        let option = word.text.as_str();
        if option.starts_with("--") {
            return option.starts_with("--in-place");
        }
        let Some(letters) = option.strip_prefix('-') else { return false };
        match program {
            "sed" | "gsed" => letters.contains(['i', 'I']) && Some(at) != code,
            "awk" | "gawk" => {
                letters == "i" && args.get(at + 1).is_some_and(|w| w.text.starts_with("inplace"))
            }
            // Perl's `-Mstrict` has an `i` in it too.
            _ => letters.chars().take_while(|c| !"MmIeE".contains(*c)).any(|c| c == 'i'),
        }
    }) || program == "perl" && text.contains("$^I");
    if !in_place {
        return Vec::new();
    }
    let named_script =
        args.iter().any(|w| w.text.starts_with("-e") || w.text.starts_with("--expression"));
    let files = args.iter().enumerate().filter(|(at, word)| {
        let after = at.checked_sub(1).and_then(|at| args.get(at)).map_or("", |w| w.text.as_str());
        let of_option = matches!(after, "-e" | "--expression" | "-f" | "-F" | "-v")
            || awk && after == "-i"
            || matches!(after, "-I" | "-i")
                && (word.text.is_empty() || word.text.starts_with('.') && !word.text.contains('/'));
        !word.text.starts_with('-')
            && !of_option
            && (named_script && !awk || code.is_none_or(|code| *at > code))
    });
    files.map(|(_, word)| touch(Act::Write, word)).collect()
}

/// `tar -x -C DIR` and `tar --remove-files`.
fn tar(run: &Run) -> Vec<Touch> {
    let args = args::split(run.args(), &["f", "C", "file", "directory", "T", "X", "exclude"]);
    if args.has(&["remove-files"]) {
        return args.plain.into_iter().map(|word| touch(Act::Delete, word)).collect();
    }
    let extracts = args.has(&["x", "extract", "get"])
        || args.plain.first().is_some_and(|w| {
            w.text.contains('x') && w.text.chars().all(|c| c.is_ascii_lowercase())
        });
    let into = args.value(&["C", "directory"]).filter(|_| extracts).map(unchecked);
    into.map(|into| touch(Act::Write, &into)).into_iter().collect()
}

/// Where a touch lands.
#[derive(Debug, Clone)]
pub(crate) struct Landing {
    /// By its text.
    pub(crate) named: PathBuf,
    /// With links on the way followed.
    pub(crate) real: PathBuf,
    /// The word was a pattern for all there is in this folder: `build/*`.
    pub(crate) sweeps: bool,
    /// What a link at the end points to is changed, not the link.
    pub(crate) follows: bool,
}

/// Every place a touch lands on; `None` when rv cannot tell.
pub(crate) fn landings(
    touch: &Touch,
    run: &Run,
    call: &ToolCall,
    around: &Around,
) -> Option<Vec<Landing>> {
    let text = touch.word.text.as_str();
    let (folder, sweeps) = match text.rsplit_once('/') {
        Some((folder, last)) if takes_all(last) => {
            (if folder.is_empty() { "/" } else { folder }, true)
        }
        None if takes_all(text) => (".", true),
        _ => (text, false),
    };
    if !touch.word.exact {
        return None;
    }
    let named = places::of_word(folder, run, call, around)?;
    // What replaces or removes a link leaves the file it points to alone.
    let follows =
        sweeps || text.ends_with(['/', '.']) || matches!(touch.act, Act::Write | Act::Own);
    let real = if follows { places::real(&named) } else { places::real_folder(&named) };
    let into = !touch.names.is_empty()
        && (touch.names.len() > 1
            || text.ends_with(['/', '.'])
            || around.home.starts_with(&named)
            || real.is_dir());
    if into && touch.act == Act::Write {
        let inside = |name: &String| Landing {
            named: named.join(name),
            real: real.join(name),
            sweeps: false,
            follows: true,
        };
        return Some(touch.names.iter().map(inside).collect());
    }
    Some(vec![Landing { named, real, sweeps, follows }])
}

/// Whether a file name pattern matches every name, or nearly: `*`, `.*`,
/// `?*`, `[!.]*`.
fn takes_all(name: &str) -> bool {
    let mut in_class = false;
    let outside: String = name
        .chars()
        .filter(|c| {
            let was = in_class;
            in_class = *c == '[' || in_class && *c != ']';
            !was && !in_class
        })
        .collect();
    outside.contains('*') && !outside.contains(|c: char| !"*?.".contains(c))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seen(command: &str) -> Vec<String> {
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        let show = |t: Touch| {
            let names = if t.names.is_empty() { String::new() } else { format!(" {:?}", t.names) };
            format!("{:?} {}{names}", t.act, t.word.text)
        };
        reading.runs.iter().flat_map(touches).map(show).collect()
    }

    #[test]
    fn what_a_command_changes() {
        for (command, changes) in [
            ("rm -rf a -- -b", &["Wipe a", "Wipe -b"][..]),
            ("rm -r a", &["Delete a"]),
            ("git -C a rm -r b", &["Delete a/b"]),
            ("git rm -r --cached .", &[]),
            ("mv a b dir/", &["Move a", "Move b", "Write dir/ [\"a\", \"b\"]"]),
            ("cp -t dir x/a", &["Write dir [\"a\"]"]),
            ("ln -sf x ~/.zshrc", &["Write ~/.zshrc [\"x\"]"]),
            ("install -d a", &[]),
            ("rsync -a --delete a/ b", &["Delete b"]),
            ("rsync -a a host:b", &[]),
            ("sed -i.bak s/a/b/ f", &["Write f"]),
            ("sed -i '' -e s/a/b/ f", &["Write f"]),
            ("sed -n s/a/b/ f", &[]),
            ("perl -pi -e 1 f", &["Write f"]),
            ("perl -Mstrict -e 1 f", &[]),
            ("gawk -i inplace '{print}' f", &["Write f"]),
            ("dd if=a of=b bs=1", &["Write b"]),
            ("tar -xzf a.tgz -C b", &["Write b"]),
            ("tar -czf a.tgz b", &[]),
            ("chown -R me a", &["Own a"]),
            ("chmod 600 a", &[]),
            ("curl -sSo a url", &["Write a"]),
            ("find a -name '*.o' -delete", &["Wipe a/…"]),
            ("find a -exec rm -rf {} +", &["Wipe a"]),
            ("cat a > b 2>&1", &["Write b"]),
        ] {
            assert_eq!(seen(command), changes, "{command}");
        }
    }

    #[test]
    fn patterns_for_everything() {
        assert!(["*", ".*", "?*", "[!.]*", "*.*"].iter().all(|p| takes_all(p)));
        assert!(!["a*", "*.o", "a", "", "."].iter().any(|p| takes_all(p)));
    }
}
