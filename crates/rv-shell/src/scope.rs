//! What the commands so far mean for the ones after them: variables, aliases
//! and the folder they run in.

use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::path::{Component, Path, PathBuf};

use crate::peel::{alias, alias_name, git_command};
use crate::words::{START, TOP, UNKNOWN, spell};
use crate::{Run, Word};

#[derive(Clone)]
pub(crate) struct Scope {
    /// `None` is a variable that was set to something rv cannot tell.
    vars: HashMap<String, Option<String>>,
    aliases: HashMap<String, String>,
    /// Git's own: `git config alias.x 'reset --hard'`.
    git_aliases: HashMap<String, String>,
    /// What the files hold that a command before this one wrote, by where
    /// they are.
    pub(crate) files: HashMap<PathBuf, String>,
    /// `$1`, `$2` and on, while they are known: in a function that is called
    /// and in `sh -c TEXT name a b`.
    pub(crate) args: Option<Vec<Word>>,
    pub(crate) dir: Option<PathBuf>,
    last_dir: Option<PathBuf>,
    /// What was set since the walker last took it.
    pub(crate) news: Vec<(String, Word)>,
}

impl Scope {
    pub(crate) fn new() -> Self {
        Self {
            vars: HashMap::new(),
            aliases: HashMap::new(),
            git_aliases: HashMap::new(),
            files: HashMap::new(),
            args: None,
            dir: Some(PathBuf::new()),
            last_dir: None,
            news: Vec::new(),
        }
    }

    pub(crate) fn get(&self, name: &str) -> Option<String> {
        if let Some(value) = self.vars.get(name) {
            return value.clone();
        }
        if let Some(at) = name.parse::<usize>().ok().and_then(|n| n.checked_sub(1)) {
            // One that was not given is empty.
            let given = self.args.as_ref()?.get(at);
            return given.map_or(Some(String::new()), |w| w.exact.then(|| w.text.clone()));
        }
        match name {
            "@" => {
                let args = self.args.as_ref()?;
                let known = |w: &Word| w.exact.then(|| w.text.clone());
                Some(args.iter().map(known).collect::<Option<Vec<_>>>()?.join(" "))
            }
            "IFS" => Some(" ".to_owned()),
            "PWD" | "OLDPWD" => {
                let dir = if name == "PWD" { &self.dir } else { &self.last_dir };
                Some(match dir.as_deref()?.to_str()? {
                    "" => START.to_owned(),
                    known if known.starts_with(['/', '~', '$']) => known.to_owned(),
                    below => format!("{START}/{below}"),
                })
            }
            // Asked for by `$(git rev-parse --show-toplevel)`.
            "TOP…" => self
                .dir
                .as_deref()
                .filter(|dir| !dir.starts_with("/") && !dir.starts_with("~"))
                .map(|_| TOP.to_owned()),
            _ => None,
        }
    }

    pub(crate) fn set(&mut self, name: &str, value: Option<String>) {
        let unknown = || Word { source: format!("${name}"), exact: false, ..Word::plain(UNKNOWN) };
        let word = value.as_deref().map_or_else(unknown, Word::plain);
        self.news.push((name.to_owned(), word));
        self.vars.insert(name.to_owned(), value);
    }

    /// `NAME=value` and `NAME+=value`.
    pub(crate) fn assign(&mut self, name: &str, value: &Word, append: bool) {
        let mut text = value.exact.then(|| value.text.clone());
        if append && let Some(before) = self.vars.get(name) {
            text = before.clone().zip(text).map(|(before, more)| before + &more);
        }
        self.set(name, text);
    }

    pub(crate) fn alias(&self, name: &Word) -> Option<&String> {
        self.aliases.get(&name.source)
    }

    /// What `git x` runs. Git lets no alias hide a command it has, and one
    /// that names itself is meant that way: `alias.log 'log --graph'`.
    pub(crate) fn git_alias(&self, words: &[Word]) -> Option<String> {
        let (name, args) = git_command(words)?;
        let value = self.git_aliases.get(&name.to_ascii_lowercase())?;
        let itself = value.split_whitespace().next() == Some(name);
        (!itself).then(|| alias(value, args))
    }

    /// Goes back to `scope` after a part that cannot change it, and gives back
    /// the scope of that part. What it wrote to files is still there.
    pub(crate) fn leave_for(&mut self, scope: Self) -> Self {
        let mut left = std::mem::replace(self, scope);
        self.files = std::mem::take(&mut left.files);
        left
    }

    /// Writes down what a command puts into a file.
    pub(crate) fn write(&mut self, name: &str, text: String, adds: bool) {
        match self.files.entry(spot(self.dir.as_deref(), name)) {
            Entry::Occupied(mut file) if adds => {
                let file = file.get_mut();
                if !file.ends_with('\n') {
                    file.push('\n');
                }
                file.push_str(&text);
            }
            file => {
                file.insert_entry(text);
            }
        }
    }

    /// What is in a file that a command before this one wrote.
    pub(crate) fn held(&self, name: &str) -> Option<String> {
        self.files.get(&spot(self.dir.as_deref(), name)).cloned()
    }

    /// The same, as `cat x` prints it.
    pub(crate) fn shown(&self, run: &Run) -> Option<String> {
        let ([file], "cat", true) = (run.args(), run.program(), run.redirects.is_empty()) else {
            return None;
        };
        self.files.get(&spot(run.dir.as_deref(), &file.text)).cloned()
    }

    /// What a program does that is such a file: `./x.sh`. Its first line can
    /// name what reads it.
    pub(crate) fn started(&self, program: &Word) -> Option<String> {
        let text = self.held(&program.text)?;
        let first = text.lines().next().and_then(|line| line.strip_prefix("#!"));
        Some(match first {
            Some(reader) => format!("{} {}", reader.trim(), spell(program)),
            None => text,
        })
    }

    /// Ends a part that may not have run, such as the body of an `if`: a
    /// variable that had another value before it is unknown from here on.
    pub(crate) fn maybe(&mut self, before: &Self) {
        for (name, value) in &before.vars {
            if let Some(now) = self.vars.get_mut(name)
                && now != value
            {
                *now = None;
            }
        }
        self.same_home(before);
    }

    /// Ends a part that may not have run, or ran in a shell of its own: when it
    /// set HOME, `~` is the real one again. That is the one worth keeping.
    pub(crate) fn same_home(&mut self, before: &Self) {
        if self.vars.get("HOME") != before.vars.get("HOME") {
            self.real_home();
        }
    }

    /// `~` in another shell: `ssh host 'rm x'`, `sudo -i sh -c 'rm x'`.
    pub(crate) fn real_home(&mut self) {
        self.vars.remove("HOME");
    }

    /// `cd`, `export`, `read` and friends.
    pub(crate) fn follow(&mut self, run: &Run) {
        match run.program() {
            "git" => {
                let set = git_command(&run.words).filter(|(command, _)| *command == "config");
                let mut args = set.map_or(&[][..], |(_, args)| args).iter();
                if let Some(name) = args.find_map(|word| alias_name(&word.text))
                    && let Some(value) = args.next()
                {
                    self.git_aliases.insert(name.to_ascii_lowercase(), value.text.clone());
                }
            }
            "cd" | "pushd" => {
                let to = run.args().iter().find(|w| w.text == "-" || !w.text.starts_with('-'));
                let dir = match to {
                    None => Some(PathBuf::from(self.get("HOME").unwrap_or_else(|| "~".to_owned()))),
                    Some(to) if to.text == "-" => self.last_dir.take(),
                    Some(to) if to.exact => self.moved(&to.text),
                    Some(_) => None,
                };
                self.last_dir = std::mem::replace(&mut self.dir, dir);
            }
            "shift" => {
                if let Some(args) = self.args.as_mut().filter(|args| !args.is_empty()) {
                    args.remove(0);
                }
            }
            // `set -- a b` gives them anew.
            "set" => match run.args().iter().position(|w| w.text == "--") {
                Some(at) => self.args = run.args().get(at + 1..).map(<[Word]>::to_vec),
                None if run.args().iter().all(|w| w.text.starts_with(['-', '+'])) => {}
                None => self.args = None,
            },
            "popd" => self.dir = self.last_dir.take(),
            "export" | "declare" | "local" | "typeset" | "readonly" => {
                for word in run.args() {
                    if let Some((name, value)) = word.text.split_once('=') {
                        self.set(name, word.exact.then(|| value.to_owned()));
                        if name == "HOME" && !matches!(run.program(), "export" | "readonly") {
                            // It ends with the function around it.
                            self.real_home();
                        }
                    }
                }
            }
            "alias" => {
                for (name, value) in run.args().iter().filter_map(|w| w.text.split_once('=')) {
                    self.aliases.insert(name.to_owned(), value.to_owned());
                }
            }
            // Each writes to the variables it names: `read X`, `printf -vX`.
            "read" | "mapfile" | "readarray" | "unset" | "getopts" | "compgen" | "wait" => {
                for word in run.args() {
                    self.forget(&word.text);
                    if run.program() == "unset" {
                        self.news.push((word.text.clone(), Word::plain("")));
                    }
                }
            }
            "printf" | "print" => {
                let named = run.args().iter().position(|w| w.text.starts_with("-v"));
                for word in named.and_then(|at| run.args().get(at..at + 2)).into_iter().flatten() {
                    self.forget(&word.text);
                }
            }
            _ => {}
        }
    }

    fn forget(&mut self, word: &str) {
        self.set(word, None);
        if let Some(glued) = word.get(2..).filter(|_| word.starts_with('-')) {
            self.set(glued, None);
        }
    }

    /// Where `cd to` leads. Paths stay relative to the folder the text starts
    /// in; `~` and absolute paths replace it.
    pub(crate) fn moved(&self, to: &str) -> Option<PathBuf> {
        moved(self.dir.as_deref(), to)
    }
}

fn moved(dir: Option<&Path>, to: &str) -> Option<PathBuf> {
    if let Some(rest) = to.strip_prefix("$HOME") {
        return Some(PathBuf::from(format!("~{rest}")));
    }
    if let Some(rest) = to.strip_prefix(START) {
        return Some(PathBuf::from(rest.trim_start_matches('/')));
    }
    if to.starts_with(['/', '~']) || to.starts_with(TOP) {
        return Some(PathBuf::from(to));
    }
    Some(dir?.join(to))
}

/// Where a file is, the same for every way to write it: `x.sh`, `./x.sh`. In
/// a folder that is not known its name has to do.
fn spot(dir: Option<&Path>, name: &str) -> PathBuf {
    let is_loose = name.starts_with('$') && !name.starts_with("$HOME") && !name.starts_with(START);
    let there = if is_loose { None } else { moved(dir, name) };
    let mut spot = PathBuf::new();
    for part in there.as_deref().unwrap_or(Path::new(name)).components() {
        let inside = matches!(spot.components().next_back(), Some(Component::Normal(_)));
        match part {
            Component::CurDir => {}
            Component::ParentDir if inside => {
                spot.pop();
            }
            part => spot.push(part),
        }
    }
    spot
}
