//! What a command would take away.

mod args;
mod code;
mod found;
mod git;
mod recipes;
mod scripts;

use std::path::{Path, PathBuf};

use rv_core::Unread;
use rv_shell::{Joint, Reading, RedirectKind, Run, START, TEMP, TOP, Word};

use crate::{List, Loss};
use args::{Args, parse};
pub use scripts::losses_in_scripts;

/// The folders a command can name without saying where they are.
#[derive(Debug, Clone, Copy)]
pub struct Folders<'a> {
    /// Where the command starts.
    pub start: &'a Path,
    /// The home folder.
    pub home: &'a Path,
    /// The root of the repository around `start`, if there is one.
    pub project: Option<&'a Path>,
}

/// What a command would take away, as far as its words tell.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Losses {
    /// What it names.
    pub named: Vec<Loss>,
    /// Whether it takes away something without a name too.
    pub doubt: Doubt,
    /// The folders it does that in, as far as rv can tell.
    pub within: Vec<PathBuf>,
    /// What else it names, which may be where that is:
    /// `rm $(find ~/Documents -name '*.old')`.
    pub near: Vec<PathBuf>,
}

/// What a command may delete that has no name before it runs.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord)]
pub enum Doubt {
    /// Everything it deletes has a name.
    #[default]
    None,
    /// Perhaps something: `make clean`.
    Perhaps,
    /// Files: `… | xargs rm`.
    Files,
    /// Folders with all they hold: `rm -rf "$DIR"`.
    Folders,
}

impl Losses {
    /// Whether it surely deletes something that has no name.
    #[must_use]
    pub fn has_unnamed(&self) -> bool {
        self.doubt >= Doubt::Files
    }

    /// Adds what a script of the command takes away.
    #[must_use]
    pub fn and(mut self, more: Self) -> Self {
        fn add<T: PartialEq>(own: &mut Vec<T>, more: Vec<T>) {
            for one in more {
                if !own.contains(&one) {
                    own.push(one);
                }
            }
        }
        add(&mut self.named, more.named);
        add(&mut self.within, more.within);
        add(&mut self.near, more.near);
        self.doubt = self.doubt.max(more.doubt);
        self
    }
}

impl From<Vec<Loss>> for Losses {
    fn from(named: Vec<Loss>) -> Self {
        Self { named, ..Self::default() }
    }
}

/// The losses in a command, found from its words alone. Nothing here looks at
/// the disk; the keeper finds out what exists. A loss named for nothing costs
/// a look at the disk, so where a word may be a file, it is listed.
///
/// A target that rv cannot name is in doubt: the keeper then keeps what is
/// around it. So it does for a program that rv cannot read:
/// `cat clean.sh | bash`.
#[must_use]
pub fn losses(reading: &Reading, known: &Folders<'_>) -> Losses {
    let mut all = in_words(reading, known);
    // The pieces of a text that does not parse are read.
    if reading.unread.iter().any(|unread| *unread != Unread::BadSyntax) {
        all.doubt = all.doubt.max(Doubt::Perhaps);
        if all.within.is_empty() {
            all.within.push(known.start.to_owned());
        }
    }
    all
}

/// The losses in what rv can read of a command.
fn in_words(reading: &Reading, known: &Folders<'_>) -> Losses {
    let mut all = Losses::default();
    let own = not_read_twice(&reading.runs);
    for (at, run) in reading.runs.iter().enumerate() {
        if own.get(at) == Some(&false) || run.is_elsewhere() {
            continue;
        }
        let before = at.checked_sub(1).and_then(|i| reading.runs.get(i));
        let piped = before.filter(|_| run.joint == Joint::Pipe);
        let here = Here { dir: known.folder(run.dir.as_deref()), known };
        let earlier = reading.runs.get(..at).unwrap_or(&[]);
        let (found, near) = (&mut all.named, &mut all.near);
        let mut finder = Finder { here, run, piped, earlier, found, near, doubt: Doubt::None };
        finder.redirects();
        finder.program(run.program(), run.args());
        if finder.doubt > Doubt::None {
            let within = finder.here.dir.take().unwrap_or_else(|| known.start.to_owned());
            all.doubt = all.doubt.max(finder.doubt);
            if !all.within.contains(&within) {
                all.within.push(within);
            }
        }
    }
    // The reader and the finder can both know what a program writes.
    let mut once: Vec<Loss> = Vec::with_capacity(all.named.len());
    for loss in all.named {
        if !once.contains(&loss) {
            once.push(loss);
        }
    }
    all.named = once;
    if all.has_unnamed() {
        near(reading, known, &mut all.near);
    }
    all
}

/// Adds what the commands name outside the project.
fn near(reading: &Reading, known: &Folders<'_>, found: &mut Vec<PathBuf>) {
    const MOST: usize = 8;
    // A home folder is not kept as a project is.
    let project = known.project.unwrap_or(known.start);
    let project = Some(project).filter(|project| !known.home.starts_with(project));
    for run in reading.runs.iter().filter(|run| !run.is_elsewhere()) {
        let here = Here { dir: known.folder(run.dir.as_deref()), known };
        for path in here.all(run.args().iter().filter(|w| !w.text.contains("://"))) {
            let is_far = !project.is_some_and(|project| path.starts_with(project))
                && !known.home.starts_with(&path);
            if is_far && found.len() < MOST && !found.contains(&path) {
                found.push(path);
            }
        }
    }
}

/// Marks the commands that another entry also stands for. The reader lists
/// what `find -exec` runs in front of `find` itself, without the names it
/// runs on.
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
        inside = found::runs_commands(run).then_some(run.depth);
    }
    own
}

impl Folders<'_> {
    /// The full path of the folder a command runs in, or `None` when a `cd`
    /// before it went somewhere unknown.
    fn folder(&self, dir: Option<&Path>) -> Option<PathBuf> {
        let text = dir?.to_str()?;
        match self.named(text) {
            Some(folder) => folder,
            None if text.contains(['$', '~']) => None,
            None if text.is_empty() => Some(self.start.to_owned()),
            None => Some(self.start.join(text)),
        }
    }

    /// A path that starts at a folder known by name. The inner `None` is for
    /// one that cannot be told, or whose files are thrown away anyway, as
    /// those below `$TMPDIR`.
    #[allow(clippy::option_option)]
    fn named(&self, text: &str) -> Option<Option<PathBuf>> {
        let folders = [
            ("~", Some(self.home)),
            ("$HOME", Some(self.home)),
            (START, Some(self.start)),
            (TOP, self.project),
            (TEMP, None),
        ];
        folders.into_iter().find_map(|(name, folder)| {
            // `~bob` and `$HOMEBREW` are something else.
            let rest = text.strip_prefix(name)?;
            if !rest.is_empty() && !rest.starts_with('/') {
                return None;
            }
            let folder = folder.filter(|_| !rest.contains('$'));
            Some(folder.map(|folder| folder.join(rest.trim_start_matches('/'))))
        })
    }
}

/// Where a name that is not known in full is still no loss.
const ELSEWHERE: [&str; 8] = [
    TEMP,
    "/dev/",
    "/proc/",
    "/tmp/",
    "/private/tmp/",
    "/var/tmp/",
    "/var/folders/",
    "/private/var/folders/",
];

/// Where relative names start.
struct Here<'a> {
    dir: Option<PathBuf>,
    known: &'a Folders<'a>,
}

impl Here<'_> {
    /// The full path a word names. `None` when it holds something unknown.
    fn place(&self, word: &Word) -> Option<PathBuf> {
        let text = word.text.as_str();
        if text.is_empty() || text.starts_with("/dev/") || text.starts_with("/proc/") {
            return None;
        }
        let is_literal = text.starts_with('~') && word.source.starts_with(['"', '\'']);
        if let Some(path) = self.known.named(text).filter(|_| !is_literal) {
            return path;
        }
        if !word.exact && (text.contains(['$', '`']) || text.starts_with("<(")) {
            return None;
        }
        // Some of what `find` finds. `found` says which.
        if text.ends_with("/…") {
            return None;
        }
        // The home folder of somebody else.
        if text.starts_with('~') && !is_literal {
            return None;
        }
        if text.starts_with('/') { Some(text.into()) } else { Some(self.dir.as_ref()?.join(text)) }
    }

    /// Whether a word is a file whose name only the shell will know. Not one in
    /// a folder for temporary files, which no copy would hold, and not what
    /// a pipe or a search hands over: `found` knows more about that.
    fn is_unnamed(&self, word: &Word) -> bool {
        let text = word.text.as_str();
        let is_nothing = text.is_empty()
            || text.ends_with("/…")
            || text.starts_with("$…")
            || ELSEWHERE.iter().any(|start| text.starts_with(start));
        !is_nothing && self.place(word).is_none()
    }

    /// Whether what is moved there is as good as deleted: `/dev/null`, and the
    /// folders for temporary files. The project can be in one of those.
    fn is_thrown_away(&self, to: &Word) -> bool {
        let text = to.text.as_str();
        let is_temporary = ELSEWHERE.iter().skip(3).any(|start| {
            text.strip_prefix(start.trim_end_matches('/'))
                .is_some_and(|rest| rest.is_empty() || rest.starts_with('/'))
        }) || text.starts_with(TEMP);
        let project = self.known.project.unwrap_or(self.known.start);
        text == "/dev/null"
            || is_temporary && !self.place(to).is_some_and(|at| at.starts_with(project))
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
    near: &'f mut Vec<PathBuf>,
    doubt: Doubt,
}

impl Finder<'_, '_> {
    fn unnamed(&mut self, folders: bool) {
        self.doubt = self.doubt.max(if folders { Doubt::Folders } else { Doubt::Files });
    }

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
        // Something always writes to a `"$LOG"`. What only empties one is
        // meant for the file.
        let only_empties = matches!(self.run.program(), "" | ":" | "true");
        if only_empties && targets.iter().any(|word| self.here.is_unnamed(word)) {
            self.unnamed(false);
        }
        let paths = self.here.all(targets);
        self.written(paths);
    }

    fn program(&mut self, name: &str, words: &[Word]) {
        let name = name.strip_prefix('g').filter(|n| COREUTILS.contains(n)).unwrap_or(name);
        // `npx rimraf@5`
        let name = name.split_once('@').map_or(name, |(name, _)| name);
        match name {
            "rm" | "srm" | "unlink" | "rimraf" | "del" | "del-cli" => {
                let mut args = parse(words, "", &[]);
                // `rm` refuses these.
                args.plain.retain(|w| name != "rm" || !is_dots(w.text.trim_end_matches('/')));
                let folders = !matches!(name, "rm" | "unlink")
                    || args.has('r', "--recursive")
                    || args.has('R', "");
                if args.plain.iter().any(|word| self.here.is_unnamed(word)) {
                    self.unnamed(folders);
                }
                let mut paths = self.here.all(args.plain);
                if self.run.under.iter().any(|w| w == "xargs") {
                    paths.extend(
                        self.piped.map(|p| found::names(p, &self.here)).unwrap_or_default(),
                    );
                    if paths.is_empty() {
                        self.unnamed(folders);
                    }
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
            "perl" => {
                self.in_place(&parse(words, "eEIMmF", &[]));
                self.other(name, words);
            }
            "ruby" => {
                self.in_place(&parse(words, "eIrCEK", &[]));
                self.other(name, words);
            }
            "awk" | "gawk" | "mawk" | "nawk" => self.awk(words),
            "sort" | "shuf" => {
                let short = if name == "sort" { "koSTt" } else { "inor" };
                let args = parse(words, short, &["--output", "--key", "--field-separator"]);
                let paths = self.here.all(args.values('o', "--output"));
                self.written(paths);
            }
            "curl" | "wget" => self.download(name, words),
            "tar" | "bsdtar" => self.tar(words),
            // The keys that a person put into the old file are in no other
            // place, as after a delete.
            "vercel" | "vc" => {
                let args = parse(words, "tS", &["--token", "--scope", "--git-branch"]);
                if let [env, pull, rest @ ..] = args.plain.as_slice()
                    && env.text == "env"
                    && pull.text == "pull"
                {
                    let own = Word::plain(".env.local");
                    let paths = self.here.all([rest.first().copied().unwrap_or(&own)]);
                    self.deleted(paths);
                }
            }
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
            // `ex -sc '%d|x' a.txt`, `vim -es a.txt`, `ed -s a.txt <<< …`
            "ex" | "ed" | "vi" | "vim" | "nvim" => {
                let mut args = parse(words, "cSuUiTwWp", &["--cmd"]);
                args.plain.retain(|word| !word.text.starts_with('+'));
                let paths = self.here.all(args.plain);
                self.written(paths);
            }
            "find" | "fd" | "fdfind" => {
                if found::deletes_unnamed(self.run, &self.here) {
                    self.unnamed(true);
                }
                for (words, names) in found::commands(self.run, &self.here) {
                    let Some(words) = words else {
                        self.deleted(names);
                        continue;
                    };
                    let program = words.first().map_or("", |w| w.text.as_str());
                    let program = program.rsplit('/').next().unwrap_or("").to_owned();
                    self.program(&program, words.get(1..).unwrap_or(&[]));
                    // `-exec sh -c 'rm "$1"' _ {} \;`: the reader has what is
                    // in the text, in front of this.
                    if SHELLS.contains(&program.as_str()) {
                        self.in_a_shell(&found::names(self.run, &self.here));
                    }
                }
            }
            "git" => git::losses(words, &self.here, self.run, self.earlier, self.found),
            _ => self.other(name, words),
        }
    }

    /// The commands that a `find` starts through a shell, on what it finds.
    fn in_a_shell(&mut self, names: &[PathBuf]) {
        let inside = self.earlier.iter().rev().take_while(|run| run.depth > self.run.depth);
        let plain = |path: &PathBuf| path.to_str().map(Word::plain);
        for run in inside.filter(|run| !SHELLS.contains(&run.program())) {
            let words = run.args().iter().flat_map(|word| match word.text.ends_with("/…") {
                true => names.iter().filter_map(plain).collect(),
                false => vec![word.clone()],
            });
            self.program(run.program(), &words.collect::<Vec<_>>());
        }
    }

    /// A program in another language, given on the command line or typed into
    /// the interpreter: `python3 - <<EOF`.
    fn other(&mut self, name: &str, words: &[Word]) {
        if !is_language(name) {
            if cleans(name, words) {
                self.doubt = self.doubt.max(Doubt::Perhaps);
            }
            return;
        }
        let given = self.run.code.and_then(|at| self.run.words.get(at)).map(|w| w.text.as_str());
        let reads_input = words.iter().all(|w| w.text == "-" || w.text.starts_with("--"));
        let fed = self.run.fed.as_deref().filter(|_| reads_input);
        if let Some(text) = given.or(fed) {
            self.code(text);
        }
    }

    fn code(&mut self, text: &str) {
        let taken = code::losses(text, &self.here);
        self.found.extend(taken.named);
        self.near.extend(taken.near);
        self.doubt = self.doubt.max(taken.doubt);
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
        // Nothing comes out of there again, or not for long.
        let to = named.or_else(|| from.last().copied());
        if name == "mv" && to.is_some_and(|to| self.here.is_thrown_away(to)) {
            if named.is_none() {
                from.pop();
            }
            if from.iter().any(|word| self.here.is_unnamed(word)) {
                self.unnamed(true);
            }
            let paths = self.here.all(from);
            self.deleted(paths);
            return;
        }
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
            let below = Here { dir: into, known: self.here.known };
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

/// The shells that read a script, or a text after `-c`.
const SHELLS: [&str; 7] = ["sh", "bash", "zsh", "dash", "ksh", "source", "."];

/// Whether rv reads the language of this interpreter: `python3.12`.
fn is_language(name: &str) -> bool {
    let plain = name.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    matches!(plain, "python" | "node" | "bun" | "deno" | "php" | "perl" | "ruby")
}

/// Whether a program that runs tasks is asked for one that cleans up:
/// `make clean`, `just reset-db`.
fn cleans(name: &str, words: &[Word]) -> bool {
    matches!(name, "make" | "gmake" | "just" | "task" | "rake" | "mage")
        && words.iter().any(|word| !word.text.starts_with('-') && is_cleaning(&word.text))
}

/// Whether a task or a script by this name says that it takes things away.
fn is_cleaning(name: &str) -> bool {
    const CLEANS: [&str; 10] = [
        "clean", "cleanup", "clear", "reset", "wipe", "purge", "nuke", "remove", "delete", "prune",
    ];
    let mut parts = name.split(|c: char| !c.is_alphanumeric());
    parts.any(|part| {
        let part = part.to_ascii_lowercase();
        CLEANS.contains(&part.as_str()) || part.starts_with("clean") || part.ends_with("clean")
    })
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
