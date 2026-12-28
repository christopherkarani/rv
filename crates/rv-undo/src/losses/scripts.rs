//! What the scripts of a command delete. The guard does not look into them,
//! because a script holds much that never runs, and a stop for that would be
//! wrong. A copy that nobody needs costs little.
//!
//! What they write over is read only in a script that was itself written a
//! moment ago, as agents do for one task. An older one is a build or a tool,
//! and writes the same files each time.

use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use rv_shell::{Reading, RedirectKind, Run};

use super::args::parse;
use super::{
    Doubt, Folders, Here, Losses, SHELLS, code, in_words, is_cleaning, is_language, recipes,
};
use crate::{Loss, files};

/// A longer script is a program.
const MOST_BYTES: u64 = 64 * 1024;
/// How many scripts are read for one command, and how deep they start others.
const MOST: usize = 16;
const DEEPEST: u8 = 3;
/// A script that changed longer ago than this belongs to the project.
const JUST_NOW: Duration = Duration::from_secs(60 * 60);

struct Script {
    /// The file it stands in.
    at: PathBuf,
    text: String,
    /// What reads it, when that is no shell: `python3`.
    language: Option<&'static str>,
    /// Its name says that it cleans up.
    cleans: bool,
    /// Somebody wrote it a moment ago.
    is_new: bool,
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
        let Some(script) = script((at, reading), run, &dir, known) else { continue };
        *left -= 1;
        let inside = Folders { start: &dir, ..*known };
        let mut found = if script.language.is_none() {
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
            let taken = code::losses(&script.text, &here);
            let within = vec![dir.clone()];
            let own = Losses { named: taken.named, doubt: taken.doubt, within, near: taken.near };
            // `os.system("rm -rf src")`, `subprocess.run(["sh", "clean.sh"])`
            let inner = read(&in_a_command(&script));
            let started: Vec<Run> = inner.runs.into_iter().filter(|run| run.depth > 0).collect();
            let mut within = Reading::default();
            within.runs = started;
            let started = within;
            if deeper > 1 {
                look(&started, &inside, read, deeper - 1, left, all);
            }
            own.and(in_words(&started, &inside))
        };
        found.named.retain(|loss| match loss {
            Loss::Onto { .. } => script.is_new,
            Loss::Listed { .. } | Loss::New(_) => false,
            _ => true,
        });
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

/// The command that runs a script's text: `python3 -c '…'`.
fn in_a_command(script: &Script) -> String {
    let language = script.language.unwrap_or("python3");
    let option = match language {
        "python3" => "-c",
        "php" => "-r",
        _ => "-e",
    };
    format!("{language} {option} {}", quoted(&script.text))
}

/// The language a script is in, by its first line, the program that reads it or
/// its name. `None` for a shell's.
fn language(program: &str, first: &str, name: &str) -> Option<&'static str> {
    let of = |name: &str| {
        let plain = name.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
        match plain {
            "python" | "py" | "pypy" => Some("python3"),
            "node" | "bun" | "deno" | "tsx" | "ts-node" => Some("node"),
            "js" | "mjs" | "cjs" | "ts" | "mts" | "cts" => Some("node"),
            "ruby" | "rb" => Some("ruby"),
            "perl" | "pl" => Some("perl"),
            "php" => Some("php"),
            _ => None,
        }
    };
    let named = first.strip_prefix("#!").map(|line| line.split(['/', ' ']).filter_map(of).next());
    let by_name = || name.rsplit_once('.').and_then(|(_, end)| of(end));
    of(program).or(named.unwrap_or_else(by_name))
}

/// The script a command starts, when it is one that rv can read.
fn script(
    (nth, reading): (usize, &Reading),
    run: &Run,
    dir: &Path,
    known: &Folders<'_>,
) -> Option<Script> {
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
    let is_python = program.starts_with("python");
    let named = if SHELLS.contains(&program) {
        let long = ["--rcfile", "--init-file"];
        parse(run.args(), "oO", &long).plain.first().copied()?.clone()
    } else if is_language(program) || matches!(program, "tsx" | "ts-node") {
        // `deno run x.ts`, `bun x.ts`
        let valued = if is_python { "WXm" } else { "rI" };
        let args = parse(run.args(), valued, &["--require", "--import", "--loader"]);
        if let Some(module) = args.values('m', "").first() {
            // Set for this command, or by one before it.
            let own = run.assigns.iter().find(|(name, _)| name == "PYTHONPATH");
            let folders = own.map(|(_, value)| value).or(reading.given(nth, "PYTHONPATH"));
            let folders = folders.map_or("", |word| &word.text);
            rv_shell::Word::plain(&module_at(&module.text, folders, &here)?)
        } else if args.has('e', "--eval") {
            return None;
        } else {
            let mut plain = args.plain.into_iter().skip_while(|word| word.text == "run");
            plain.next()?.clone()
        }
    } else if word.text.contains('/') {
        word.clone()
    } else {
        return None;
    };
    let at = here.place(&named)?;
    let earlier = reading.runs.get(..nth).unwrap_or(&[]);
    let typed = written_before(&at, earlier, known);
    let is_new = typed.is_some() || is_new(&at);
    let mut text = typed.or_else(|| read_script(&at))?;
    let name = at.file_name()?.to_str()?;
    let first = text.lines().next().unwrap_or("");
    let language = if SHELLS.contains(&program) { None } else { language(program, first, name) };
    // `./x` without either is the shell's.
    let cleans = is_cleaning(name);
    if language.is_none() {
        // `$1` and `"$@"` in it
        let after = run.words.iter().position(|word| *word == named).map_or(0, |own| own + 1);
        let given = run.words.get(after..).unwrap_or(&[]);
        if !given.is_empty() && given.iter().all(|word| word.exact) {
            let given: Vec<String> = given.iter().map(|word| quoted(&word.text)).collect();
            text.insert_str(0, &format!("set -- {}\n", given.join(" ")));
        }
    }
    Some(Script { language, cleans, is_new, at, text })
}

/// One word of a shell's text that means just this.
fn quoted(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// `python3 -m tools.clean`: the file of that module here, or where
/// `PYTHONPATH` says. None for one that Python has itself.
fn module_at(module: &str, folders: &str, here: &Here<'_>) -> Option<String> {
    let path = module.replace('.', "/");
    let more = folders.split(':');
    let mut names = std::iter::once(".")
        .chain(more.filter(|folder| !folder.is_empty()))
        .flat_map(|folder| [format!("{folder}/{path}.py"), format!("{folder}/{path}/__main__.py")]);
    names.find(|name| here.place(&rv_shell::Word::plain(name)).is_some_and(|at| at.is_file()))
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
    Some(Script { at, text, language: None, cleans: is_cleaning(name), is_new: false })
}

/// `make clean`: the recipes of the targets it names, and of those they need.
fn of_makefile(run: &Run, dir: &Path) -> Option<Script> {
    let args =
        parse(run.args(), "CfIjoWl", &["--directory", "--file", "--makefile", "--include-dir"]);
    let folder = args.values('C', "--directory").into_iter().next();
    let folder = folder.map_or_else(|| dir.to_owned(), |word| dir.join(&word.text));
    let named = args.values('f', "--file").into_iter().next().map(|word| word.text.as_str());
    let usual = ["GNUmakefile", "makefile", "Makefile"];
    // `make -f - <<EOF`
    let given = run.fed.clone().filter(|_| named == Some("-"));
    let mut files = named.into_iter().chain(usual).map(|name| folder.join(name));
    let at = files.find(|at| given.is_some() || at.is_file())?;
    let words: Vec<&str> = args.plain.iter().map(|word| word.text.as_str()).collect();
    let (text, targets) = recipes::of(&given.or_else(|| read_script(&at))?, &words);
    let cleans = targets.iter().any(|target| is_cleaning(target));
    let text = format!("cd {}\n{text}", quoted(&folder.display().to_string()));
    Some(Script { at, text, language: None, cleans, is_new: false })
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

/// Whether a file changed a moment ago. One from the future counts too: its
/// clock was wrong, and a copy too many costs less than a file.
fn is_new(at: &Path) -> bool {
    let changed = at.metadata().and_then(|meta| meta.modified());
    changed.is_ok_and(|at| SystemTime::now().duration_since(at).map_or(true, |age| age < JUST_NOW))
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
