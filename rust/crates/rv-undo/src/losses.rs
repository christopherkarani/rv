//! What a command would take away.

mod args;
mod code;
mod found;
mod git;

use std::path::{Path, PathBuf};

use rv_shell::{Joint, Reading, RedirectKind, Run, Word};

use crate::{List, Loss};
use args::{Args, parse};

/// The losses in a command, found from its words alone. Nothing here looks at
/// the disk; the keeper finds out what exists. A loss named for nothing costs
/// a look at the disk, so where a word may be a file, it is listed.
///
/// `start` is the folder the command runs in and `home` the home folder.
/// A target rv cannot name (`rm -rf "$DIR"`) is not listed: there is nothing
/// to copy, and the command runs.
#[must_use]
pub fn losses(reading: &Reading, start: &Path, home: &Path) -> Vec<Loss> {
    let mut found = Vec::new();
    let own = not_read_twice(&reading.runs);
    for (at, run) in reading.runs.iter().enumerate() {
        if own.get(at) == Some(&false) {
            continue;
        }
        let before = at.checked_sub(1).and_then(|i| reading.runs.get(i));
        let piped = before.filter(|_| run.joint == Joint::Pipe);
        let here = Here { dir: folder(run.dir.as_deref(), start, home), home };
        let earlier = reading.runs.get(..at).unwrap_or(&[]);
        let mut finder = Finder { here, run, piped, earlier, found: &mut found };
        finder.redirects();
        finder.program(run.program(), run.args());
    }
    found
}

/// Marks the commands that another entry also stands for. The reader lists
/// what `find -exec` runs in front of `find` itself, without the names it
/// runs on; and what `ssh` runs is on another computer.
fn not_read_twice(runs: &[Run]) -> Vec<bool> {
    let mut own = vec![true; runs.len()];
    let mut inside: Option<u8> = None;
    for (at, run) in runs.iter().enumerate().rev() {
        if inside.is_some_and(|depth| run.depth > depth) {
            if let Some(mark) = own.get_mut(at) {
                *mark = false;
            }
            continue;
        }
        let stands_for_others = run.program() == "ssh" || found::runs_commands(run);
        inside = stands_for_others.then_some(run.depth);
    }
    own
}

/// The full path of the folder a command runs in, or `None` when a `cd` before
/// it went somewhere unknown.
fn folder(dir: Option<&Path>, start: &Path, home: &Path) -> Option<PathBuf> {
    let dir = dir?;
    match dir.strip_prefix("~") {
        Ok(rest) => Some(home.join(rest)),
        Err(_) if dir.to_string_lossy().contains(['$', '~']) => None,
        Err(_) if dir.as_os_str().is_empty() => Some(start.to_owned()),
        Err(_) => Some(start.join(dir)),
    }
}

/// Where relative names start.
struct Here<'a> {
    dir: Option<PathBuf>,
    home: &'a Path,
}

impl Here<'_> {
    /// The full path a word names. `None` when it holds something unknown.
    fn place(&self, word: &Word) -> Option<PathBuf> {
        let text = word.text.as_str();
        if text.is_empty() || text.starts_with("/dev/") || text.starts_with("/proc/") {
            return None;
        }
        if !word.exact {
            if let Some(rest) = text.strip_prefix("$HOME") {
                return self.below(self.home, rest);
            }
            if let Some(rest) = text.strip_prefix("$PWD") {
                return self.below(self.dir.as_deref()?, rest);
            }
            if text.contains(['$', '`']) || text.starts_with("<(") {
                return None;
            }
        }
        if text.starts_with('~') && !word.source.starts_with(['"', '\'']) {
            return self.below(self.home, text.strip_prefix('~')?);
        }
        if text.starts_with('/') { Some(text.into()) } else { Some(self.dir.as_ref()?.join(text)) }
    }

    /// `/src` below a folder. `~bob` and `$HOMEBREW` are something else.
    fn below(&self, folder: &Path, rest: &str) -> Option<PathBuf> {
        let _ = self;
        let clean = rest.is_empty() || (rest.starts_with('/') && !rest.contains('$'));
        clean.then(|| folder.join(rest.trim_start_matches('/')))
    }

    /// A source of a copy: with a `/` at its end when its contents may be what
    /// is copied.
    fn source(&self, word: &Word) -> Option<PathBuf> {
        let path = self.place(word)?;
        let contents = word.text.ends_with('/')
            || word.text.ends_with("/.")
            || matches!(&*word.text, "." | "..");
        Some(if contents { path.join("") } else { path })
    }

    fn all<'w>(&self, words: impl IntoIterator<Item = &'w Word>) -> Vec<PathBuf> {
        words.into_iter().filter_map(|w| self.place(w)).collect()
    }
}

struct Finder<'a, 'f> {
    here: Here<'a>,
    run: &'a Run,
    /// The command whose output this one reads.
    piped: Option<&'a Run>,
    /// The commands in front of this one.
    earlier: &'a [Run],
    found: &'f mut Vec<Loss>,
}

impl Finder<'_, '_> {
    fn deleted(&mut self, paths: Vec<PathBuf>) {
        if !paths.is_empty() {
            self.found.push(Loss::Paths(paths));
        }
    }

    /// Files a command writes over, whatever it writes.
    fn written(&mut self, paths: impl IntoIterator<Item = PathBuf>) {
        for at in paths {
            self.found.push(Loss::Onto { at, from: Vec::new(), moves: false });
        }
    }

    fn redirects(&mut self) {
        let targets: Vec<&Word> = self
            .run
            .redirects
            .iter()
            .filter(|r| r.kind == RedirectKind::Overwrite)
            .map(|r| &r.target)
            .collect();
        let paths = self.here.all(targets);
        self.written(paths);
    }

    fn program(&mut self, name: &str, words: &[Word]) {
        let name = name.strip_prefix('g').filter(|n| COREUTILS.contains(n)).unwrap_or(name);
        match name {
            "rm" | "srm" | "unlink" | "rimraf" | "del-cli" => {
                let mut args = parse(words, "", &[]);
                // `rm` refuses these.
                args.plain.retain(|w| name != "rm" || !is_dots(w.text.trim_end_matches('/')));
                let mut paths = self.here.all(args.plain);
                if self.run.under.iter().any(|w| w == "xargs") {
                    paths.extend(
                        self.piped.map(|p| found::names(p, &self.here)).unwrap_or_default(),
                    );
                }
                self.deleted(paths);
            }
            "npx" | "bunx" | "pnpx" | "npm" | "pnpm" | "yarn" | "bun" => {
                let program = words.iter().take(4).position(|w| {
                    let name = w.text.rsplit('/').next().unwrap_or("");
                    matches!(name.split('@').next(), Some("rimraf" | "del" | "del-cli"))
                });
                if let Some(at) = program {
                    self.program("rimraf", words.get(at + 1..).unwrap_or(&[]));
                }
            }
            "mv" | "cp" | "ln" | "install" | "ditto" | "rsync" | "scp" => self.moved(name, words),
            "shred" | "truncate" => {
                let args = parse(words, "nrs", &["--iterations", "--reference", "--size"]);
                let paths = self.here.all(args.plain);
                self.written(paths);
            }
            "tee" | "sponge" => {
                let args = parse(words, "", &[]);
                if !args.has('a', "--append") {
                    let paths = self.here.all(args.plain);
                    self.written(paths);
                }
            }
            "dd" => {
                let output = words.iter().filter_map(|w| w.text.strip_prefix("of="));
                let paths: Vec<Word> = output.map(Word::plain).collect();
                let paths = self.here.all(&paths);
                self.written(paths);
            }
            "sed" => {
                self.in_place(&parse(words, "efl", &["--expression", "--file", "--line-length"]))
            }
            "perl" => self.in_place(&parse(words, "eEIMmF", &[])),
            "ruby" => self.in_place(&parse(words, "eIrCEK", &[])),
            "awk" | "gawk" | "mawk" | "nawk" => self.awk(words),
            "sort" | "shuf" => {
                let short = if name == "sort" { "koSTt" } else { "inor" };
                let args = parse(words, short, &["--output", "--key", "--field-separator"]);
                let paths = self.here.all(args.values('o', "--output"));
                self.written(paths);
            }
            "curl" | "wget" => self.download(name, words),
            "tar" | "bsdtar" => self.tar(words),
            "unzip" => {
                let args = parse(words, "dPxI", &[]);
                // Without `-o` it asks first, and nobody is there to answer.
                if args.has('o', "")
                    && !["l", "t", "p", "v", "Z", "z", "n"].iter().any(|o| args.is(o))
                {
                    let into = args.values('d', "").first().copied();
                    self.listed(args.plain.first().copied(), List::Zip, into);
                }
            }
            "patch" => self.patch(words),
            "apply_patch" | "applypatch" => self.apply_patch(words),
            "sqlite3" => self.sqlite(words),
            "find" | "fd" | "fdfind" => {
                for (words, names) in found::commands(self.run, &self.here) {
                    let Some(words) = words else {
                        self.deleted(names);
                        continue;
                    };
                    let program = words.first().map_or("", |w| w.text.as_str());
                    let program = program.rsplit('/').next().unwrap_or("").to_owned();
                    self.program(&program, words.get(1..).unwrap_or(&[]));
                }
            }
            "git" => git::losses(words, &self.here, self.run, self.earlier, self.found),
            _ => self.other(name, words),
        }
    }

    /// A program in another language, given on the command line or typed into
    /// the interpreter: `python3 - <<EOF`.
    fn other(&mut self, name: &str, words: &[Word]) {
        let plain = name.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
        if !matches!(plain, "python" | "node" | "bun" | "deno" | "php") {
            return;
        }
        let given = self.run.code.and_then(|at| self.run.words.get(at)).map(|w| w.text.as_str());
        let reads_input = words.iter().all(|w| w.text == "-" || w.text.starts_with("--"));
        let fed = self.run.fed.as_deref().filter(|_| reads_input);
        if let Some(text) = given.or(fed) {
            let here = &self.here;
            self.found.extend(code::losses(text, &|name| here.place(&Word::plain(name))));
        }
    }

    /// `mv`, `cp` and their kind: sources first, the destination last.
    fn moved(&mut self, name: &str, words: &[Word]) {
        let (short, long): (&str, &[&str]) = match name {
            "rsync" => ("eTfMB", args::RSYNC_VALUES),
            "scp" => ("cFiJloPSXD", &[]),
            "install" => {
                ("gmotSB", &["--target-directory", "--mode", "--owner", "--group", "--suffix"])
            }
            _ => ("tS", &["--target-directory", "--suffix"]),
        };
        let args = parse(words, short, long);
        let keeps_old = match name {
            "rsync" => {
                args.has('n', "--dry-run") || args.is("--list-only") || args.is("--ignore-existing")
            }
            "ln" => !args.has('f', "--force"),
            "install" => args.has('d', "--directory"),
            "mv" | "cp" => args.has('n', "--no-clobber"),
            _ => false,
        };
        if keeps_old {
            return;
        }
        let named = if matches!(name, "rsync" | "scp") {
            None
        } else {
            args.values('t', "--target-directory").first().copied()
        };
        let mut from = args.plain.clone();
        let Some(to) = named.or_else(|| from.pop()).filter(|to| !is_remote(name, to)) else {
            return;
        };
        let Some(at) = self.here.place(to) else { return };
        let mut sources: Vec<PathBuf> = Vec::new();
        for word in &from {
            // `host:logs/a.txt` lands as `a.txt`.
            let local = is_remote(name, word).then(|| word.text.split_once(':')).flatten();
            let source = match local {
                Some((_, path)) => Some(PathBuf::from(path)),
                None => self.here.source(word),
            };
            let Some(source) = source else {
                sources.clear();
                break;
            };
            sources.push(if name == "ditto" { source.join("") } else { source });
        }
        if name == "rsync" && args.starts("--del") {
            self.deleted(vec![at.clone()]);
        }
        if args.is("--parents") || (name == "rsync" && args.has('R', "--relative")) {
            let below = from.iter().map(|w| at.join(w.text.trim_start_matches(['/', '.'])));
            let below: Vec<PathBuf> = below.collect();
            self.written(below);
            return;
        }
        let moves = name == "mv" || (name == "rsync" && args.is("--remove-source-files"));
        self.found.push(Loss::Onto { at, from: sources, moves });
    }

    /// `sed -i`, `perl -pi -e`: every word that may be a file.
    fn in_place(&mut self, args: &Args<'_>) {
        if args.has('i', "--in-place") {
            let mut paths = self.here.all(args.plain.iter().copied());
            if self.run.under.iter().any(|w| w == "xargs") {
                paths.extend(self.piped.map(|p| found::names(p, &self.here)).unwrap_or_default());
            }
            self.written(paths);
        }
    }

    /// `print > "file"` in an awk program, and `gawk -i inplace`.
    fn awk(&mut self, words: &[Word]) {
        let args = parse(words, "fvFi", &[]);
        if args.values('i', "--include").iter().any(|w| w.text.starts_with("inplace")) {
            let paths = self.here.all(args.plain.iter().skip(1).copied());
            self.written(paths);
        }
        let Some(program) = args.plain.first() else { return };
        for (at, _) in program.text.match_indices('>') {
            let (before, after) = program.text.split_at(at);
            let after = after.trim_start_matches('>');
            // `>>` adds to a file, `($1 > "b")` compares.
            let adds = program.text.get(at..).is_some_and(|t| t.starts_with(">>"));
            let in_brackets = before.matches('(').count() > before.matches(')').count();
            let quoted = after.trim_start().strip_prefix('"').and_then(|t| t.split_once('"'));
            let Some((name, rest)) = quoted.filter(|_| !adds && !before.ends_with('>')) else {
                continue;
            };
            let ends =
                rest.trim_start().is_empty() || rest.trim_start().starts_with([';', '}', '\n']);
            if ends && !in_brackets && before.matches('"').count() % 2 == 0 {
                let path = self.here.place(&Word::plain(name));
                self.written(path);
            }
        }
    }

    fn download(&mut self, name: &str, words: &[Word]) {
        if name == "wget" {
            let args = parse(words, "aeioABDIOPQRTUtwlX", &["--output-document", "--output-file"]);
            let paths = self.here.all(args.values('O', "--output-document"));
            self.written(paths);
            return;
        }
        let args = parse(words, "AbcCdDeEFhHKmoPQrtTuUwxXyYz", args::CURL_VALUES);
        let mut paths = self.here.all(args.values('o', "--output"));
        if args.has('O', "--remote-name") || args.is("--remote-name-all") {
            let folder = args.values(' ', "--output-dir").first().map(|w| self.here.place(w));
            let folder = folder.unwrap_or_else(|| self.here.dir.clone());
            for word in &args.plain {
                let address = word.text.split(['?', '#']).next().unwrap_or("");
                let name = address.split_once("://").map_or(address, |(_, rest)| rest);
                if let (Some(folder), Some((_, name))) = (&folder, name.rsplit_once('/')) {
                    paths.push(folder.join(name));
                }
            }
        }
        self.written(paths);
    }

    fn tar(&mut self, words: &[Word]) {
        // `tar xzf a.tgz`: the first word is options, with or without a dash.
        let mut words = words.to_vec();
        if let Some(first) = words.first_mut().filter(|w| !w.text.starts_with('-')) {
            first.text.insert(0, '-');
        }
        let long = [
            "--file",
            "--directory",
            "--exclude",
            "--strip-components",
            "--transform",
            "--one-top-level",
        ];
        let args = parse(&words, "fCTXbIgHKLMNVF", &long);
        let archive = args.values('f', "--file").first().copied();
        let into = args.values('C', "--directory").first().copied();
        let keeps_old = args.has('k', "--keep-old-files") || args.is("--skip-old-files");
        if args.has('x', "--extract") || args.is("--get") {
            if !keeps_old && !args.has('O', "--to-stdout") {
                self.listed(archive, List::Tar, into);
            }
        } else if args.has('c', "--create") {
            let archive = archive.and_then(|w| self.here.place(w));
            self.written(archive);
            if args.is("--remove-files") {
                let paths = self.here.all(args.plain.iter().copied());
                self.deleted(paths);
            }
        }
    }

    fn listed(&mut self, list: Option<&Word>, kind: List, into: Option<&Word>) {
        let into = into.map_or_else(|| self.here.dir.clone(), |w| self.here.place(w));
        if let (Some(list), Some(into)) = (list.and_then(|w| self.here.place(w)), into) {
            self.found.push(Loss::Listed { list, kind, into });
        }
    }

    fn patch(&mut self, words: &[Word]) {
        let args = parse(words, "dioprBDFVYz", &["--input", "--directory", "--output", "--strip"]);
        if args.is("--dry-run") || args.has('C', "--check") {
            return;
        }
        let into = args.values('d', "--directory").first().copied();
        let into = into.map_or_else(|| self.here.dir.clone(), |w| self.here.place(w));
        let output = args.values('o', "--output");
        if !output.is_empty() || !args.plain.is_empty() {
            // `patch file < diff`, `patch -o out file diff`.
            let named = if output.is_empty() {
                args.plain.iter().copied().take(1).collect()
            } else {
                output
            };
            let below = Here { dir: into, home: self.here.home };
            let paths = below.all(named);
            self.written(paths);
            return;
        }
        let read = self.run.redirects.iter().find(|r| r.kind == RedirectKind::Read);
        let list = args.values('i', "--input").first().copied().or(read.map(|r| &r.target));
        match (list.and_then(|w| self.here.place(w)), into, &self.run.fed) {
            (Some(list), Some(into), _) => {
                self.found.push(Loss::Listed { list, kind: List::Patch, into });
            }
            (None, Some(into), Some(text)) => {
                let paths = find_in_patch(text.as_bytes(), &into);
                self.written(paths);
            }
            _ => {}
        }
    }

    /// `apply_patch <<EOF`, the edit command of some agents. It names every
    /// file it touches.
    fn apply_patch(&mut self, words: &[Word]) {
        let text = self.run.fed.as_deref().or_else(|| words.first().map(|w| w.text.as_str()));
        for line in text.unwrap_or("").lines() {
            let Some(rest) = line.strip_prefix("*** ") else { continue };
            let Some((what, name)) = rest.split_once(": ") else { continue };
            let path = self.here.place(&Word::plain(name.trim()));
            match what {
                "Delete File" => self.deleted(path.into_iter().collect()),
                "Update File" | "Add File" | "Move to" => self.written(path),
                _ => {}
            }
        }
    }

    /// `sqlite3 app.db "DELETE FROM users"`: the file, and what it has not
    /// written into the file yet.
    fn sqlite(&mut self, words: &[Word]) {
        const WRITES: [&str; 16] = [
            "insert", "update", "delete", "replace", "drop", "alter", "create", "vacuum",
            "reindex", "pragma", "attach", ".import", ".read", ".restore", ".open", ".clone",
        ];
        let args = parse(words, "", &["-cmd", "-init", "-separator", "-newline", "-nullvalue"]);
        let sql = args.plain.iter().skip(1).map(|w| w.text.as_str()).collect::<Vec<_>>().join(" ");
        let sql = format!("{sql} {}", self.run.fed.as_deref().unwrap_or("")).to_lowercase();
        if WRITES.iter().any(|word| sql.contains(word))
            && let Some(file) = args.plain.first().and_then(|w| self.here.place(w))
        {
            let mut log = file.clone().into_os_string();
            log.push("-wal");
            self.written([file, log.into()]);
        }
    }
}

/// `.`, `..`, or a path that ends in one.
fn is_dots(name: &str) -> bool {
    matches!(name.rsplit('/').next(), Some("." | ".."))
}

/// `host:path`, for the programs that take one.
fn is_remote(program: &str, word: &Word) -> bool {
    matches!(program, "rsync" | "scp")
        && word.text.split('/').next().is_some_and(|first| first.contains(':'))
}

/// The files a diff names, below `into`. How many folders `-p` takes off the
/// names is not looked at: every way to read a name is listed, and the keeper
/// keeps what is there.
pub(crate) fn find_in_patch(text: &[u8], into: &Path) -> Vec<PathBuf> {
    use std::os::unix::ffi::OsStrExt as _;
    let mut found: Vec<PathBuf> = Vec::new();
    for line in text.split(|b| *b == b'\n') {
        let marks: [&[u8]; 6] = [
            b"--- ",
            b"+++ ",
            b"rename from ",
            b"rename to ",
            b"*** Update File: ",
            b"*** Delete File: ",
        ];
        let Some(name) = marks.iter().find_map(|mark| line.strip_prefix(*mark)) else { continue };
        let name = name.split(|b| matches!(b, b'\t' | b'\r')).next().unwrap_or(b"");
        let quoted = name.strip_prefix(b"\"").and_then(|n| n.strip_suffix(b"\""));
        let name = quoted.map_or_else(|| name.to_owned(), unescaped);
        let mut rest = Path::new(std::ffi::OsStr::from_bytes(&name));
        if name == b"/dev/null" || rest.components().any(|c| c.as_os_str() == "..") {
            continue;
        }
        for _ in 0..4 {
            let path = into.join(rest);
            if !rest.as_os_str().is_empty() && !rest.is_absolute() && !found.contains(&path) {
                found.push(path);
            }
            let mut parts = rest.components();
            parts.next();
            rest = parts.as_path();
        }
    }
    found
}

/// A name in quotes, as Git writes one with odd bytes in it: `\303\244`.
fn unescaped(name: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut rest = name.iter().copied();
    while let Some(byte) = rest.next() {
        if byte != b'\\' {
            out.push(byte);
            continue;
        }
        match rest.next() {
            Some(first @ b'0'..=b'3') => {
                let more = rest.by_ref().take(2).map(|digit| digit.wrapping_sub(b'0') & 7);
                out.push(more.fold(first - b'0', |byte, digit| byte << 3 | digit));
            }
            Some(b'n') => out.push(b'\n'),
            Some(b't') => out.push(b'\t'),
            Some(other) => out.push(other),
            None => {}
        }
    }
    out
}

/// The programs Homebrew installs with a `g` in front.
const COREUTILS: [&str; 16] = [
    "rm", "unlink", "mv", "cp", "ln", "install", "shred", "truncate", "tee", "dd", "sed", "sort",
    "shuf", "tar", "find", "xargs",
];
