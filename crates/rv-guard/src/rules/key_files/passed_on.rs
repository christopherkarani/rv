//! `cat $(ls .env)`: one command prints the name, and another one opens it.
//!
//! The name is put where the shell puts it, and then the command is judged as
//! if it had been typed. Only names of `.env` files are followed, and only
//! from programs that print the names they are given.

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::{Joint, Run, Word};

use super::names::variant;
use crate::rules::rv_itself::words::base;
use crate::{Around, args, places};

/// How the reader writes a `$(…)` whose text it doesn't know.
const INSIDE: &str = "$(…)";

/// A name that a command prints.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Name {
    text: String,
    /// How it was written there. A `$(…)` that holds this gives this name.
    source: String,
}

/// What the shell hands from one command to the next.
#[derive(Default)]
struct Shell<'a> {
    text: &'a str,
    /// What the commands inside a `$(…)` have printed, with how deep it is.
    printed: Vec<(u8, Name)>,
    /// What the command before printed, when it goes into a pipe.
    piped: Vec<Name>,
    /// What went out of a `$(…)` that is not part of a command.
    kept: Vec<Name>,
    /// `… | while read -r f`.
    read: Vec<(String, Vec<Name>)>,
}

/// The command at `at` with these names in it, and the names. None when it
/// gets none.
pub(in crate::rules) fn to(at: usize, runs: &[Run], text: &str) -> Option<(Run, Vec<String>)> {
    if !text.contains("env") {
        return None;
    }
    let mut shell = Shell { text, ..Shell::default() };
    let mut last = None;
    for (index, run) in runs.iter().enumerate().take(at + 1) {
        let goes_on = runs.get(index + 1).is_some_and(is_after_pipe);
        last = Some(shell.step(run, goes_on));
    }
    // `wc -l < "$f"` shows a number.
    last.filter(|(run, names)| !names.is_empty() && run.program() != "wc")
}

/// `ls .env*` gives the files that are there, and each is opened by its name.
/// The command once for each of them, or once as it is.
pub(in crate::rules) fn one_by_one(
    run: Run,
    names: Vec<String>,
    call: &ToolCall,
    around: &Around,
) -> Vec<(Run, Vec<String>)> {
    const MOST: usize = 50;
    let [name] = names.as_slice() else { return vec![(run, names)] };
    let Some(start) = name.strip_suffix('*').filter(|start| base(start).starts_with(".env")) else {
        return vec![(run, names)];
    };
    let place = places::of_word(start, &run, call, around);
    let files = place.as_deref().and_then(Path::parent).and_then(|folder| folder.read_dir().ok());
    let wanted = base(start);
    let files = files.into_iter().flatten().map_while(Result::ok);
    let files = files.filter_map(|file| file.file_name().into_string().ok());
    let mut found: Vec<String> =
        files.filter_map(|file| file.strip_prefix(wanted).map(str::to_owned)).take(MOST).collect();
    if found.len() == MOST {
        return vec![(run, names)];
    }
    // `find` looks in other folders too, and one may be made on the way.
    found.push(if wanted.ends_with('.') { "local" } else { "" }.to_owned());
    let with = |end: String| {
        let mut run = run.clone();
        let full = format!("{start}{end}");
        for word in run.words.iter_mut().chain(run.redirects.iter_mut().map(|it| &mut it.target)) {
            word.text = word.text.replace(name.as_str(), &full);
            word.source.clone_from(&word.text);
        }
        (run, vec![full])
    };
    found.into_iter().map(with).collect()
}

impl Shell<'_> {
    fn step(&mut self, run: &Run, goes_on: bool) -> (Run, Vec<String>) {
        let piped = std::mem::take(&mut self.piped);
        let piped = if is_after_pipe(run) { piped } else { Vec::new() };
        let inside: Vec<Name> = self
            .printed
            .iter()
            .filter(|(depth, _)| *depth > run.depth)
            .map(|it| it.1.clone())
            .collect();
        self.printed.retain(|(depth, _)| *depth <= run.depth);

        let mut filled = run.clone();
        let mut names = Vec::new();
        let mut used = Vec::new();
        let words = filled.words.iter_mut().skip(1);
        for word in words.chain(filled.redirects.iter_mut().map(|it| &mut it.target)) {
            let Some((mark, name)) = self.fits(word, run, &inside, &piped) else { continue };
            word.text = word.text.replacen(&mark, &name.text, 1);
            word.exact = !word.text.contains(['$', '…', '`']);
            word.source.clone_from(&word.text);
            names.push(word.text.clone());
            // `$f` can be used again, and `$(…)` is there once.
            if mark == INSIDE {
                used.push(name);
            }
        }
        if !names.is_empty() {
            // It is as if xargs had not been there.
            filled.under.retain(|by| by != "xargs");
        }
        self.kept.extend(inside.into_iter().filter(|name| !used.contains(name)));

        if run.program() == "read" {
            let variables = run.args().iter().filter(|word| !word.text.starts_with('-'));
            self.read.extend(variables.map(|word| (word.text.clone(), piped.clone())));
        }
        let prints = if passes(run) { piped.clone() } else { printed(&filled) };
        if by_xargs(run) && run.depth > 0 {
            // The shell that xargs starts comes next, and gets the same.
            self.piped = piped;
        } else if goes_on {
            self.piped = prints;
        } else {
            self.printed.extend(prints.into_iter().map(|name| (run.depth, name)));
        }
        (filled, names)
    }

    /// Which part of this word the shell fills in, and with what.
    fn fits(
        &self,
        word: &Word,
        run: &Run,
        inside: &[Name],
        piped: &[Name],
    ) -> Option<(String, Name)> {
        let first = |names: &[Name]| pick(names.iter());
        if word.text.contains(INSIDE) {
            let names = inside.iter().filter(|name| word.source.contains(&name.source));
            return Some((INSIDE.to_owned(), pick(names)?));
        }
        // `$…` is any name, and `./…` one that find has found.
        if by_xargs(run) && word.text.contains('…') {
            let mark = if word.text.contains("$…") { "$…" } else { "…" };
            return Some((mark.to_owned(), first(piped)?));
        }
        if word.exact {
            return None;
        }
        let (_, after) = word.text.split_once('$')?;
        let end = after.find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'));
        let variable = after.get(..end.unwrap_or(after.len())).filter(|name| !name.is_empty())?;
        let by_read = self.read.iter().rev().find(|(name, _)| name == variable);
        let name = by_read.and_then(|(_, names)| first(names)).or_else(|| {
            let from = given(variable, self.text)?;
            pick(self.kept.iter().chain(inside).filter(|name| from.contains(&name.source)))
        })?;
        Some((format!("${variable}"), name))
    }
}

/// The name that counts when there are several: one of a file with keys, and
/// otherwise the first.
fn pick<'n>(names: impl Iterator<Item = &'n Name>) -> Option<Name> {
    let mut names = names.peekable();
    let first = names.peek().copied();
    let holds_keys = |name: &&Name| {
        let file = base(&name.text);
        file == ".env" || file.ends_with('*') || variant(file)
    };
    names.find(holds_keys).or(first).cloned()
}

fn by_xargs(run: &Run) -> bool {
    run.under.iter().any(|by| by == "xargs")
}

/// What xargs starts can be a text for a shell. The commands in it are seen
/// before the shell is.
fn is_after_pipe(run: &Run) -> bool {
    run.joint == Joint::Pipe || by_xargs(run)
}

/// The last `$(…)` that this variable gets: `f=$(…)`, `for f in $(…)`.
fn given<'t>(variable: &str, text: &'t str) -> Option<&'t str> {
    let is_apart = |at: usize| {
        !text
            .get(..at)
            .is_some_and(|before| before.ends_with(|c: char| c.is_alphanumeric() || c == '_'))
    };
    let after = |start: &str| {
        let (at, _) = text.rmatch_indices(start).find(|(at, _)| is_apart(*at))?;
        text.get(at + start.len()..)
    };
    let by_loop = || after(&format!("for {variable} in "));
    let rest = after(&format!("{variable}=")).or_else(by_loop)?;
    let rest = rest.trim_start_matches(['"', ' ']);
    if let Some(rest) = rest.strip_prefix('`') {
        return rest.split('`').next();
    }
    let rest = rest.strip_prefix("$(")?;
    let mut open = 1_usize;
    let end = rest.find(|c| {
        match c {
            '(' => open += 1,
            ')' => open -= 1,
            _ => {}
        }
        open == 0
    });
    rest.get(..end?)
}

/// The `.env` files whose names this command prints.
fn printed(run: &Run) -> Vec<Name> {
    let args = run.args();
    let is_option = |word: &Word| word.text.starts_with('-');
    let words: Vec<&Word> = match run.program() {
        "ls" => args::split(args, &["I", "ignore", "hide"]).plain,
        "realpath" | "grealpath" | "readlink" | "greadlink" | "echo" => {
            args.iter().filter(|word| !is_option(word)).collect()
        }
        "git" if args.iter().any(|word| word.text == "ls-files") => {
            args.iter().filter(|word| !is_option(word)).collect()
        }
        "find"
            if !args
                .iter()
                .any(|word| word.text.starts_with("-exec") || word.text == "-delete") =>
        {
            named_by_find(args)
        }
        _ => Vec::new(),
    };
    let names = words.into_iter().filter(|word| base(&word.text).starts_with(".env"));
    names.map(|word| Name { text: word.text.clone(), source: word.source.clone() }).collect()
}

/// `-name '.env*'`, and not `! -name .env` or `-name .env -prune`.
fn named_by_find(args: &[Word]) -> Vec<&Word> {
    let mut found = Vec::new();
    for (at, pair) in args.windows(2).enumerate() {
        let [test, value] = pair else { continue };
        let before = at.checked_sub(1).and_then(|at| args.get(at));
        let is_not = before.is_some_and(|word| matches!(word.text.as_str(), "!" | "-not"))
            || is_pruned(args.get(at + 2..).unwrap_or(&[]));
        if matches!(test.text.as_str(), "-name" | "-iname" | "-path" | "-wholename") && !is_not {
            found.push(value);
        }
    }
    found
}

/// Whether `-prune` belongs to the test in front of these words: not in
/// `-name .env -o -name node_modules -prune`.
fn is_pruned(after: &[Word]) -> bool {
    let mut level = 0_usize;
    // Behind an `-o`, up to the end of these brackets.
    let mut is_other = false;
    for word in after {
        match word.text.as_str() {
            "(" => level += 1,
            ")" if level == 0 => is_other = false,
            ")" => level -= 1,
            "-o" | "-or" | "," if level == 0 => is_other = true,
            "-prune" if level == 0 && !is_other => return true,
            _ => {}
        }
    }
    false
}

/// Programs that hand on the lines they get. A `grep -v .env` takes these out.
fn passes(run: &Run) -> bool {
    let has = |wanted: &str| run.args().iter().any(|word| word.text.contains(wanted));
    match run.program() {
        "head" | "tail" | "sort" | "uniq" | "tee" => true,
        "grep" => {
            let leaves_out = run.args().iter().any(|word| {
                word.text == "--invert-match"
                    || word.text.starts_with('-')
                        && !word.text.starts_with("--")
                        && word.text.contains('v')
            });
            let is_about_samples = ["example", "sample", "template"].iter().any(|it| has(it));
            if leaves_out { is_about_samples || !has("env") } else { !is_about_samples }
        }
        _ => false,
    }
}
