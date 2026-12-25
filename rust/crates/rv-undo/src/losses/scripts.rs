//! What the scripts of a command delete. The guard does not look into them,
//! because a script holds much that never runs, and a stop for that would be
//! wrong. A copy that nobody needs costs little.
//!
//! Only what they delete is read, not what they write over: a build writes the
//! same files each time.

use std::io::Read as _;
use std::path::{Path, PathBuf};

use rv_shell::{Reading, RedirectKind, Run};

use super::args::parse;
use super::{Doubt, Folders, Here, Losses, code, in_words, is_cleaning, is_language, recipes};
use crate::{Loss, files};

/// A longer script is a program.
const MOST_BYTES: u64 = 64 * 1024;
/// How many scripts are read for one command, and how deep they start others.
const MOST: usize = 16;
const DEEPEST: u8 = 3;

const SHELLS: [&str; 7] = ["sh", "bash", "zsh", "dash", "ksh", "source", "."];

struct Script {
    /// The file it stands in.
    at: PathBuf,
    text: String,
    is_shell: bool,
    /// Its name says that it cleans up.
    cleans: bool,
}

/// What the scripts that a command starts delete: `./clean.sh`,
/// `python3 tools/clean.py`, `npm run clean`. This looks at the disk. `read`
/// reads shell text.
#[must_use]
pub fn losses_in_scripts(
    reading: &Reading,
    known: &Folders<'_>,
    read: &dyn Fn(&str) -> Reading,
) -> Losses {
    let mut all = Losses::default();
    let mut left = MOST;
    look(reading, known, read, DEEPEST, &mut left, &mut all);
    all
}

fn look(
    reading: &Reading,
    known: &Folders<'_>,
    read: &dyn Fn(&str) -> Reading,
    deeper: u8,
    left: &mut usize,
    all: &mut Losses,
) {
    for (at, run) in reading.runs.iter().enumerate() {
        if run.is_elsewhere() || *left == 0 {
            continue;
        }
        let Some(dir) = known.folder(run.dir.as_deref()) else { continue };
        let earlier = reading.runs.get(..at).unwrap_or(&[]);
        let Some(script) = script(run, &dir, known, earlier) else { continue };
        *left -= 1;
        let inside = Folders { start: &dir, ..*known };
        let mut found = if script.is_shell {
            // `cd "$(dirname "$0")"`
            let folder = script.at.parent().unwrap_or(&dir).display().to_string();
            let mut text = script.text.clone();
            for own in [
                r#"$(dirname "$0")"#,
                r#"$(dirname "${BASH_SOURCE[0]}")"#,
                r#"$(dirname "$BASH_SOURCE")"#,
                r#"$(dirname -- "$0")"#,
                r#"$(dirname -- "${BASH_SOURCE[0]}")"#,
                "$(dirname $0)",
                "${0%/*}",
                "${BASH_SOURCE%/*}",
            ] {
                text = text.replace(own, &folder);
            }
            let inner = read(&text);
            // What rv cannot read in it is no reason for a copy of the project.
            let found = in_words(&inner, &inside);
            if deeper > 1 {
                look(&inner, &inside, read, deeper - 1, left, all);
            }
            found
        } else {
            let here = Here { dir: Some(dir.clone()), known: &inside };
            let taken =
                code::losses(&script.text, &|name| here.place(&rv_shell::Word::plain(name)));
            let within = vec![dir.clone()];
            Losses { named: taken.named, doubt: taken.doubt, within, near: taken.near }
        };
        found
            .named
            .retain(|loss| !matches!(loss, Loss::Onto { .. } | Loss::Listed { .. } | Loss::New(_)));
        // Nobody knows whether that line runs. A single file without a name is
        // mostly a script's own.
        found.doubt = match found.doubt {
            Doubt::Folders | Doubt::Perhaps => Doubt::Perhaps,
            _ if script.cleans && found.named.is_empty() => Doubt::Perhaps,
            _ => Doubt::None,
        };
        if found.doubt == Doubt::None {
            (found.within, found.near) = (Vec::new(), Vec::new());
        } else if found.within.is_empty() {
            found.within.push(dir);
        }
        *all = std::mem::take(all).and(found);
    }
}

/// The script a command starts, when it is one that rv can read.
fn script(run: &Run, dir: &Path, known: &Folders<'_>, earlier: &[Run]) -> Option<Script> {
    let program = run.program();
    let word = run.words.first()?;
    let here = Here { dir: Some(dir.to_owned()), known };
    if run.code.is_some() {
        return None;
    }
    if matches!(program, "npm" | "pnpm" | "yarn" | "bun") {
        return of_package(run, dir);
    }
    if matches!(program, "make" | "gmake") {
        return of_makefile(run, dir);
    }
    let named = if SHELLS.contains(&program) {
        let long = ["--rcfile", "--init-file"];
        parse(run.args(), "oO", &long).plain.first().copied()?
    } else if is_language(program) || matches!(program, "tsx" | "ts-node") {
        // `deno run x.ts`, `bun x.ts`
        let args = parse(run.args(), "WXrI", &["--require", "--import", "--loader"]);
        if args.has('m', "") || args.has('e', "--eval") {
            return None;
        }
        let mut plain = args.plain.into_iter().skip_while(|word| word.text == "run");
        plain.next()?
    } else if word.text.contains('/') {
        word
    } else {
        return None;
    };
    let at = here.place(named)?;
    let text = written_before(&at, earlier, known).or_else(|| read_script(&at))?;
    let name = at.file_name()?.to_str()?;
    let first = text.lines().next().unwrap_or("");
    let is_shell = SHELLS.contains(&program)
        || (!is_language(program)
            && if first.starts_with("#!") {
                first.split(['/', ' ']).any(|part| SHELLS.contains(&part))
            } else {
                [".sh", ".bash", ".zsh", ".command"].iter().any(|end| name.ends_with(end))
            });
    let cleans = is_cleaning(name);
    Some(Script { is_shell, cleans, at, text })
}

/// `npm run clean`: the line in `package.json`, with those before and after.
fn of_package(run: &Run, dir: &Path) -> Option<Script> {
    let args = parse(run.args(), "wC", &["--prefix", "--filter", "--cwd", "--dir", "--workspace"]);
    let mut plain = args.plain.iter().map(|word| word.text.as_str());
    let name = match plain.next()? {
        "run" | "run-script" => plain.next()?,
        name => name,
    };
    let folder = args.values('C', "--prefix").into_iter().chain(args.values(' ', "--cwd")).next();
    let folder = folder.map_or_else(|| dir.to_owned(), |word| dir.join(&word.text));
    let at =
        folder.ancestors().map(|folder| folder.join("package.json")).find(|at| at.is_file())?;
    let package: serde_json::Value = serde_json::from_str(&read_script(&at)?).ok()?;
    let scripts = package.get("scripts")?;
    let line = |name: String| scripts.get(name)?.as_str().map(ToOwned::to_owned);
    let own = line(name.to_owned())?;
    let lines = [line(format!("pre{name}")), Some(own), line(format!("post{name}"))];
    let text = lines.into_iter().flatten().collect::<Vec<_>>().join("\n");
    Some(Script { at, text, is_shell: true, cleans: is_cleaning(name) })
}

/// `make clean`: the recipes of the targets it names, and of those they need.
fn of_makefile(run: &Run, dir: &Path) -> Option<Script> {
    let args =
        parse(run.args(), "CfIjoWl", &["--directory", "--file", "--makefile", "--include-dir"]);
    let folder = args.values('C', "--directory").into_iter().next();
    let folder = folder.map_or_else(|| dir.to_owned(), |word| dir.join(&word.text));
    let named = args.values('f', "--file").into_iter().next().map(|word| word.text.as_str());
    let usual = ["GNUmakefile", "makefile", "Makefile"];
    let mut files = named.into_iter().chain(usual).map(|name| folder.join(name));
    let at = files.find(|at| at.is_file())?;
    let words: Vec<&str> = args.plain.iter().map(|word| word.text.as_str()).collect();
    let (text, targets) = recipes::of(&read_script(&at)?, &words);
    let cleans = targets.iter().any(|target| is_cleaning(target));
    let text = format!("cd '{}'\n{text}", folder.display().to_string().replace('\'', r"'\''"));
    Some(Script { at, text, is_shell: true, cleans })
}

/// The text that this very command writes into the script:
/// `cat > x.sh <<EOF … EOF` and then `bash x.sh`.
fn written_before(at: &Path, earlier: &[Run], known: &Folders<'_>) -> Option<String> {
    let run = earlier.iter().rev().find(|run| {
        let here = Here { dir: known.folder(run.dir.as_deref()), known };
        run.redirects.iter().any(|to| {
            to.kind == RedirectKind::Overwrite && here.place(&to.target).as_deref() == Some(at)
        })
    })?;
    match run.program() {
        "cat" => run.fed.clone(),
        "echo" | "printf" => {
            let words = run.args().iter().filter(|word| !word.text.starts_with('-'));
            let text = words.map(|word| word.text.as_str()).collect::<Vec<_>>().join(" ");
            Some(text.replace("\\n", "\n"))
        }
        _ => None,
    }
}

fn read_script(at: &Path) -> Option<String> {
    let file = files::open(&at.canonicalize().ok()?).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() > MOST_BYTES {
        return None;
    }
    let mut text = String::new();
    file.take(MOST_BYTES).read_to_string(&mut text).ok()?;
    Some(text)
}
