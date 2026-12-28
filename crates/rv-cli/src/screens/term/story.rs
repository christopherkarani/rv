//! A job's steps as a few lines that a person would tell it in: `Read 24
//! files`, `Ran the tests 6 times, the last run passed`.
//!
//! The rules are fixed and only for reading: the guard never sees them. A
//! command that no rule knows is told by its own short form.

use jiff::Timestamp;
use rv_shell::{Limits, Run};

use super::world::{Did, Kind, Moment, Step, named, seconds};
use super::{brief, jobs, world};
use crate::look::{plain, sentence};

/// What a step is for.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct Does {
    pub(super) deed: Deed,
    /// How the step ended is how this ended: nothing stands behind it.
    pub(super) tells: bool,
}

/// The ones further down count more when a command does several things.
#[derive(Debug, Clone, Default, PartialEq, Eq, PartialOrd, Ord)]
pub(super) enum Deed {
    /// Only shows something.
    #[default]
    Look,
    Read(Vec<String>),
    Search,
    LookAtBuilds,
    ReadBuild,
    /// Looks at builds until they are over, or sleeps.
    Wait,
    Known(Known),
    /// By its short form.
    Other(String),
    AskDatabase,
    Install,
    Check,
    Build,
    Test,
    /// The file, when a command says which.
    Write(Option<String>),
    Remove,
    /// Stops builds, and whether it starts them again.
    StopBuilds(bool),
    StartBuilds,
    Push {
        is_safer: bool,
        what: Option<String>,
    },
    Commit {
        message: Option<String>,
        is_pushed: bool,
    },
    Home,
}

/// What a well-known program is there for, going on and done.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(super) struct Known {
    doing: &'static str,
    done: &'static str,
}

impl Known {
    fn of(program: &str, first: &str) -> Option<Self> {
        let (doing, done) = match (program, first) {
            ("lighthouse" | "lhci", _) => ("measuring the page", "Measured the page"),
            ("hyperfine" | "wrk" | "ab" | "k6" | "autocannon", _) => {
                ("measuring how fast it is", "Measured how fast it is")
            }
            ("terraform" | "tofu", "plan" | "validate" | "show") | ("pulumi", "preview") => {
                ("checking the plan", "Checked the plan")
            }
            ("kubectl", "get" | "describe" | "logs" | "top" | "events") => {
                ("looking at the cluster", "Looked at the cluster")
            }
            ("docker" | "podman", "ps" | "logs" | "images" | "inspect" | "stats") => {
                ("looking at the containers", "Looked at the containers")
            }
            ("du" | "df" | "ncdu", _) => {
                ("looking at what takes space", "Looked at what takes space")
            }
            _ => return None,
        };
        Some(Self { doing, done })
    }

    /// What all of these are there for.
    fn common(steps: &[&Step]) -> Option<Self> {
        let of = |step: &&Step| match step.deed() {
            Deed::Known(known) => Some(*known),
            _ => None,
        };
        let first = steps.first().and_then(of)?;
        steps.iter().all(|step| of(step) == Some(first)).then_some(first)
    }

    fn is_look(self) -> bool {
        self.doing.starts_with("looking")
    }
}

impl Deed {
    /// It changes no file of the project.
    pub(super) const fn only_looks(&self) -> bool {
        matches!(
            self,
            Self::Look
                | Self::Read(_)
                | Self::Search
                | Self::LookAtBuilds
                | Self::ReadBuild
                | Self::Wait
                | Self::Known(_)
                | Self::StopBuilds(_)
                | Self::StartBuilds
        )
    }
}

/// How a line begins that is not the person's.
pub(super) const ANOTHER: &str = "Another Claude said";

/// Something said between the steps.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum Talk {
    /// It waits for an answer to this.
    Asks(String),
    /// Nobody answered this, and it is over.
    Unanswered(String),
    /// It got one.
    Answered(String),
    /// The person said something more.
    Said(String),
    /// Another agent did.
    Told(String),
}

impl Does {
    pub(super) fn of(did: Did, what: &str) -> Self {
        let deed = match did {
            Did::Ran => return Self::of_command(what),
            Did::Read => Deed::Read(vec![what.to_owned()]),
            Did::Wrote => Deed::Write(Some(what.to_owned())),
            Did::Removed => Deed::Remove,
            Did::Called => Deed::Other(what.to_owned()),
            Did::Home => Deed::Home,
        };
        Self { deed, tells: true }
    }

    fn of_command(command: &str) -> Self {
        /// Nobody reads through a longer one.
        const LONGEST: usize = 8_000;
        let other = || Deed::Other(brief::of(command, &[]));
        if command.len() > LONGEST {
            return Self { deed: other(), tells: false };
        }
        let reading = rv_shell::read(command, &Limits { runs: 200, ..Limits::default() });
        let runs = &reading.runs;
        let deeds = runs.iter().map(of_run);
        let all: Vec<(usize, Deed)> =
            deeds.enumerate().filter_map(|(at, deed)| Some((at, deed?))).collect();
        let sleeps = runs.iter().any(|run| run.program() == "sleep");
        let is = |wanted: fn(&Deed) -> bool| all.iter().any(|(_, deed)| wanted(deed));
        let (stops, starts) =
            (is(|deed| matches!(deed, Deed::StopBuilds(_))), is(|deed| *deed == Deed::StartBuilds));
        let pushes = is(|deed| matches!(deed, Deed::Push { .. }));
        let read: Vec<String> = all
            .iter()
            .filter_map(|(_, deed)| if let Deed::Read(files) = deed { Some(files) } else { None })
            .flatten()
            .cloned()
            .collect();
        let Some((at, deed)) = all.into_iter().max_by(|a, b| a.1.cmp(&b.1)) else {
            return Self { deed: if sleeps { Deed::Wait } else { Deed::Look }, tells: true };
        };
        let deed = match deed {
            Deed::StopBuilds(_) | Deed::StartBuilds if stops => Deed::StopBuilds(starts),
            Deed::Commit { message, .. } => {
                // `-m "$(cat <<'EOF' …)"`: the message is what `cat` is fed.
                let fed = || {
                    let inner = runs.iter().filter(|run| run.depth > 0 && run.program() == "cat");
                    let fed = inner.filter_map(|run| run.fed.as_deref()).next()?;
                    fed.lines().map(str::trim).find(|line| !line.is_empty()).map(plain)
                };
                Deed::Commit { message: message.or_else(fed), is_pushed: pushes }
            }
            Deed::Read(_) => Deed::Read(read),
            Deed::LookAtBuilds | Deed::Look if sleeps => Deed::Wait,
            Deed::Other(_) => other(),
            deed => deed,
        };
        Self { deed, tells: at + 1 == runs.len() }
    }
}

/// What one command does, or nothing for one that is only there for others.
fn of_run(run: &Run) -> Option<Deed> {
    let program = run.program();
    let words: Vec<&str> =
        run.args().iter().map(|word| word.text.as_str()).filter(|w| !w.starts_with('-')).collect();
    let has = |option: &str| run.args().iter().any(|word| word.text.starts_with(option));
    let first = words.first().copied().unwrap_or("");
    let second = words.get(1).copied().unwrap_or("");
    let files = || words.iter().map(|word| plain(word)).collect::<Vec<_>>();
    let known = match program {
        "npx" | "bunx" | "pnpx" => Known::of(first, second),
        _ => Known::of(program, first),
    };
    if let Some(known) = known {
        return Some(Deed::Known(known));
    }
    // Only a word of its own: `latest` is no test.
    let is_named = |wanted: &[&str]| {
        let of = |word: &&str| {
            let mut parts = word.split(['/', ':', '-', '_', '.']);
            parts.any(|part| wanted.contains(&part))
        };
        words.iter().take(3).any(&of) || of(&program)
    };
    let task = || {
        if is_named(&["test", "tests", "spec", "e2e", "check-tests"]) {
            Deed::Test
        } else if is_named(&["lint", "typecheck", "tsc", "fmt", "format", "check", "clippy"]) {
            Deed::Check
        } else if is_named(&["build", "compile", "bundle"]) {
            Deed::Build
        } else {
            Deed::Other(String::new())
        }
    };
    Some(match program {
        "cd" | "sleep" | "echo" | "printf" | "true" | "false" | "set" | "export" | "[" | "test"
        | "break" | "seq" | "exit" | "source" | "." | "wait" | "date" | "pwd" | "head" | "tail"
        | "sort" | "wc" | "jq" | "cut" | "tr" | "uniq" | "tee" | "column" | "awk" | "sed"
        | "cat" | "less" | "xxd" | "python3" | "python" | "perl"
            if run.joint == rv_shell::Joint::Pipe
                || !matches!(
                    program,
                    "head"
                        | "tail"
                        | "awk"
                        | "sed"
                        | "cat"
                        | "less"
                        | "wc"
                        | "jq"
                        | "xxd"
                        | "python3"
                        | "python"
                        | "perl"
                        | "sort"
                        | "tee"
                ) =>
        {
            return None;
        }
        "cat" | "head" | "tail" | "less" | "wc" | "xxd" | "bat" => {
            if words.is_empty() {
                return None;
            } else {
                Deed::Read(files())
            }
        }
        "sed" if !has("-i") => Deed::Read(files().split_off(words.len().min(1))),
        "sed" => Deed::Write(words.last().map(|file| plain(file))),
        "grep" | "rg" | "find" | "fd" | "ag" | "egrep" | "fgrep" => Deed::Search,
        "ls" | "ps" | "stat" | "file" | "which" | "tree" | "lsof" | "env" | "id" | "uname"
        | "whoami" | "command" | "type" | "diff" | "jq" | "awk" | "sort" => Deed::Look,
        "rm" | "rmdir" | "trash" => Deed::Remove,
        "git" => of_git(first, &words, run),
        "gh" => match (first, second) {
            ("run", "watch") | ("pr", "checks") if has("--watch") || second == "watch" => {
                Deed::Wait
            }
            ("run", "view") if has("--log") => Deed::ReadBuild,
            ("run", "view" | "list") | ("pr", "checks") => Deed::LookAtBuilds,
            ("run", "cancel") => Deed::StopBuilds(false),
            ("run", "rerun") | ("workflow", "run") => Deed::StartBuilds,
            (_, "view" | "list" | "status" | "diff") => Deed::Look,
            _ => Deed::Other(String::new()),
        },
        "psql" | "mysql" | "sqlite3" | "redis-cli" | "mongosh" => Deed::AskDatabase,
        "docker" if words.contains(&"psql") || words.contains(&"mysql") => Deed::AskDatabase,
        "npm" | "pnpm" | "yarn" | "bun" => match first {
            "ci" | "install" | "i" | "add" | "" => Deed::Install,
            "t" => Deed::Test,
            "ls" | "view" | "outdated" | "why" => Deed::Look,
            _ => task(),
        },
        "pip" | "pip3" | "brew" | "apt" | "apt-get" | "poetry" | "gem" | "bundle" | "uv"
            if matches!(first, "install" | "add" | "sync") =>
        {
            Deed::Install
        }
        "cargo" => match first {
            "test" | "nextest" => Deed::Test,
            "clippy" | "fmt" | "check" => Deed::Check,
            "build" | "install" => Deed::Build,
            "add" => Deed::Install,
            _ => Deed::Other(String::new()),
        },
        "pytest" | "jest" | "vitest" | "mocha" | "rspec" | "phpunit" | "tox" | "ctest" => {
            Deed::Test
        }
        "tsc" | "eslint" | "prettier" | "biome" | "ruff" | "mypy" | "rustfmt" | "shellcheck"
        | "gofmt" | "swiftlint" => Deed::Check,
        "vite" | "webpack" | "rollup" | "esbuild" => Deed::Build,
        "python3" | "python" if words.contains(&"pytest") || words.contains(&"unittest") => {
            Deed::Test
        }
        _ if run.code.is_some() => Deed::Other(String::new()),
        _ => task(),
    })
}

fn of_git(first: &str, words: &[&str], run: &Run) -> Deed {
    let args = run.args();
    match first {
        "commit" => {
            // `-m "Add it"`, `-qm "Add it"` and `--message=Add it`.
            let is_message = |text: &str| {
                text == "--message"
                    || text.starts_with('-') && !text.starts_with("--") && text.ends_with('m')
            };
            let apart = args.windows(2).find_map(|pair| match pair {
                [option, message] if is_message(&option.text) => Some(message.text.clone()),
                _ => None,
            });
            let joined =
                || args.iter().find_map(|word| Some(word.text.strip_prefix("--message=")?.into()));
            let message = apart.or_else(joined).map(|message: String| {
                plain(message.trim().lines().next().unwrap_or("")).trim().to_owned()
            });
            let message = message.filter(|text| !text.is_empty() && !text.starts_with('$'));
            Deed::Commit { message, is_pushed: false }
        }
        "push" => {
            let what = words.get(2).filter(|name| **name != "HEAD");
            let is_safer = args.iter().any(|word| word.text.starts_with("--force-with-lease"));
            Deed::Push { what: what.map(|what| plain(what)), is_safer }
        }
        "add" | "status" | "log" | "diff" | "show" | "branch" | "remote" | "rev-parse"
        | "ls-files" | "blame" | "describe" | "fetch" | "config" | "tag" | "worktree"
        | "merge-base" | "reflog" | "ls-remote" | "check-ignore" => Deed::Look,
        "grep" => Deed::Search,
        "rm" => Deed::Remove,
        _ => Deed::Other(String::new()),
    }
}

/// Whether tests passed in this step, when it ran some.
pub(super) fn tested(step: &Step) -> Option<bool> {
    if *step.deed() != Deed::Test || step.is_stop() {
        return None;
    }
    step.tests.or_else(|| step.failed.filter(|_| step.known.does.tells).map(|failed| !failed))
}

/// Kinds of steps that one line can tell together.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Sort {
    Looks,
    Builds,
    /// Reads what a build said.
    Reads,
    Known(Known),
    Database,
    Installs,
    Checks,
    Makes,
    Tests,
    Writes,
    Others,
    /// These stand alone, and part what is around them.
    Stop,
    Kept,
    StopsBuilds,
    Commits,
    Pushes,
    Lands,
    Talks,
}

impl Sort {
    fn of(step: &Step) -> Self {
        if step.is_stop() {
            return Self::Stop;
        }
        if step.did == Did::Home {
            return Self::Lands;
        }
        if step.back.is_some() || step.no_copy.is_some() {
            return Self::Kept;
        }
        match step.deed() {
            Deed::Look | Deed::Read(_) | Deed::Search => Self::Looks,
            Deed::LookAtBuilds | Deed::Wait => Self::Builds,
            Deed::ReadBuild => Self::Reads,
            Deed::Known(known) => Self::Known(*known),
            Deed::Other(_) | Deed::Remove => Self::Others,
            Deed::AskDatabase => Self::Database,
            Deed::Install => Self::Installs,
            Deed::Check => Self::Checks,
            Deed::Build => Self::Makes,
            Deed::Test => Self::Tests,
            Deed::Write(_) => Self::Writes,
            Deed::StopBuilds(_) | Deed::StartBuilds => Self::StopsBuilds,
            Deed::Push { .. } => Self::Pushes,
            Deed::Commit { .. } => Self::Commits,
            Deed::Home => Self::Lands,
        }
    }

    /// It only looks at something, and that is not worth much alone.
    fn is_look(self) -> bool {
        self == Self::Looks || matches!(self, Self::Known(known) if known.is_look())
    }

    const fn is_alone(self) -> bool {
        matches!(
            self,
            Self::Stop
                | Self::Kept
                | Self::StopsBuilds
                | Self::Commits
                | Self::Pushes
                | Self::Lands
                | Self::Talks
        )
    }
}

struct Part {
    sort: Sort,
    steps: Vec<usize>,
    talk: Option<(Timestamp, Talk)>,
}

/// So long without a step, and what follows is another line.
const PAUSE: i64 = 30 * 60;
/// Fewer looks than these belong to what is done beside them.
const FEW: usize = 3;

/// The story of a job. `works` while the agent is at it.
pub(super) fn tell(steps: &[Step], talk: &[(Timestamp, Talk)], works: bool) -> Vec<Moment> {
    let mut parts = in_parts(steps, talk);
    // What it does just now stays a line of its own.
    let last = if works { parts.pop() } else { None };
    let mut parts = together(absorbed(parts), steps);
    if let Some(last) = last {
        match parts.last_mut() {
            Some(before) if before.sort == last.sort && !last.sort.is_alone() => {
                before.steps.extend(last.steps);
            }
            _ => parts.push(last),
        }
    }
    let many = parts.len();
    let failed = steps.iter().rposition(|step| tested(step).is_some());
    let failed = failed.filter(|at| steps.get(*at).and_then(tested) == Some(false));
    let tells = parts.into_iter().enumerate();
    tells.filter_map(|(at, part)| moment(&part, steps, works && at + 1 == many, failed)).collect()
}

fn in_parts(steps: &[Step], talk: &[(Timestamp, Talk)]) -> Vec<Part> {
    let mut parts: Vec<Part> = Vec::new();
    let mut talk = talk.iter().peekable();
    let mut say = |parts: &mut Vec<Part>, until: Option<Timestamp>| {
        while let Some(one) =
            talk.next_if(|(at, _)| until.is_none_or(|until| *at <= until)).cloned()
        {
            parts.push(Part { sort: Sort::Talks, steps: Vec::new(), talk: Some(one) });
        }
    };
    for (at, step) in steps.iter().enumerate() {
        say(&mut parts, Some(step.at));
        let sort = Sort::of(step);
        let is_near = |part: &Part| {
            let last = part.steps.last().and_then(|at| steps.get(*at));
            last.is_some_and(|last| seconds(last.at, step.at) < PAUSE)
        };
        let goes_on = |part: &Part| {
            let last = part.steps.last().and_then(|at| steps.get(*at));
            match sort {
                Sort::Talks | Sort::Lands => false,
                // The same thing tried again.
                Sort::Stop => {
                    let rule = |step: &Step| step.stop.as_ref().map(|stop| stop.rule.clone());
                    last.is_some_and(|last| rule(last) == rule(step) && last.part() == step.part())
                }
                Sort::Builds => true,
                // It pushes what it committed just before.
                Sort::Pushes if part.sort == Sort::Commits => is_near(part),
                _ => is_near(part),
            }
        };
        let fits =
            |part: &Part| part.sort == sort || sort == Sort::Pushes && part.sort == Sort::Commits;
        match parts.last_mut() {
            Some(part) if fits(part) && goes_on(part) => part.steps.push(at),
            _ => parts.push(Part { sort, steps: vec![at], talk: None }),
        }
    }
    say(&mut parts, None);
    parts
}

/// A few looks go to what is done after them, or before.
fn absorbed(parts: Vec<Part>) -> Vec<Part> {
    let mut out: Vec<Part> = Vec::new();
    let mut held: Vec<usize> = Vec::new();
    let give_back = |out: &mut Vec<Part>, held: &mut Vec<usize>| {
        if held.is_empty() {
            return;
        }
        let steps = std::mem::take(held);
        match out.last_mut() {
            Some(before) if !before.sort.is_alone() => before.steps.extend(steps),
            _ => out.push(Part { sort: Sort::Looks, steps, talk: None }),
        }
    };
    for mut part in parts {
        // One look at what a build says is a part of the wait for it.
        if part.sort == Sort::Reads
            && part.steps.len() < FEW
            && let Some(before) = out.last_mut().filter(|before| before.sort == Sort::Builds)
        {
            before.steps.append(&mut held);
            before.steps.append(&mut part.steps);
            continue;
        }
        if part.sort.is_look() && part.steps.len() < FEW {
            held.append(&mut part.steps);
            continue;
        }
        if part.sort.is_alone() || held.len() >= FEW {
            give_back(&mut out, &mut held);
        } else {
            held.append(&mut part.steps);
            part.steps = std::mem::take(&mut held);
        }
        out.push(part);
    }
    give_back(&mut out, &mut held);
    out
}

/// What comes back after one other thing is told once: writing, testing,
/// writing and testing are `Wrote …` and `Ran the tests twice`.
fn together(parts: Vec<Part>, steps: &[Step]) -> Vec<Part> {
    let mut out: Vec<Part> = Vec::new();
    for part in parts {
        let begins = part.steps.first().and_then(|at| steps.get(*at)).map(|step| step.at);
        let near = |before: &Part| {
            let ends = before.steps.last().and_then(|at| steps.get(*at)).map(|step| step.at);
            ends.zip(begins).is_some_and(|(end, begin)| seconds(end, begin) < PAUSE)
        };
        let back = out.iter().rev().take(2).position(|before| before.sort == part.sort);
        let is_free = |back: usize| {
            !part.sort.is_alone() && !out.iter().rev().take(back).any(|one| one.sort.is_alone())
        };
        let place = back
            .filter(|back| is_free(*back))
            .and_then(|back| out.len().checked_sub(back + 1))
            .filter(|at| out.get(*at).is_some_and(near));
        match place.and_then(|at| out.get_mut(at)) {
            Some(before) => before.steps.extend(part.steps),
            None => out.push(part),
        }
    }
    out
}

pub(super) fn times(many: usize) -> String {
    match many {
        0 | 1 => String::new(),
        2 => " twice".to_owned(),
        many => format!(" {many} times"),
    }
}

/// The file that a step wrote. A command can have many lines, and this is one.
fn written(step: &Step) -> String {
    match step.deed() {
        Deed::Write(Some(file)) if !file.is_empty() => file.clone(),
        _ => step.brief().to_owned(),
    }
}

/// `src/a.ts and src/b.ts`: each once, the ones that changed most first.
fn names_of(steps: &[&Step]) -> Vec<String> {
    let mut all: Vec<(String, usize)> = Vec::new();
    for step in steps {
        let single = [world::Changed { path: written(step), added: 0, removed: 0 }];
        let files = if step.changes.is_empty() { &single[..] } else { &step.changes[..] };
        for file in files {
            let lines = file.added + file.removed;
            match all.iter_mut().find(|(path, _)| *path == file.path) {
                Some((_, many)) => *many += lines,
                None => all.push((file.path.clone(), lines)),
            }
        }
    }
    if all.len() > 2 {
        all.sort_by_key(|(_, many)| std::cmp::Reverse(*many));
        for (path, _) in &mut all {
            // The folder is beside it, and here only the name counts.
            *path = path.rsplit('/').find(|name| !name.is_empty()).unwrap_or(path).to_owned();
        }
    }
    all.into_iter().map(|(path, _)| brief::tail(&path, 30)).collect()
}

fn moment(part: &Part, steps: &[Step], is_now: bool, failed: Option<usize>) -> Option<Moment> {
    if let Some((at, talk)) = &part.talk {
        let (says, kind, words) = match talk {
            Talk::Asks(words) => ("Stopped to ask you something".to_owned(), Kind::Asks, words),
            Talk::Answered(words) => {
                ("Asked you something, and you answered".to_owned(), Kind::Good, words)
            }
            Talk::Unanswered(words) => {
                ("Asked you something, and got no answer".to_owned(), Kind::Asks, words)
            }
            Talk::Told(words) => {
                (format!("{ANOTHER} “{}”", jobs::first(words)), Kind::Quiet, words)
            }
            Talk::Said(words) => (format!("You said “{}”", jobs::first(words)), Kind::Quiet, words),
        };
        return Some(Moment {
            key: format!("talk {}", at.as_millisecond()),
            at: *at,
            to: *at,
            says,
            now: None,
            kind,
            steps: Vec::new(),
            words: words.clone(),
        });
    }
    let mut all: Vec<usize> = part.steps.clone();
    all.sort_unstable();
    let own: Vec<&Step> = all.iter().filter_map(|at| steps.get(*at)).collect();
    let (first, last) = (own.first()?, own.last()?);
    // What was looked at on the way is not what the line is about.
    let about: Vec<&Step> = own
        .iter()
        .copied()
        .filter(|step| {
            let sort = Sort::of(step);
            sort == part.sort
                || part.sort == Sort::Looks && sort.is_look()
                || matches!(
                    (part.sort, sort),
                    (Sort::Commits, Sort::Pushes) | (Sort::Builds, Sort::Reads)
                )
        })
        .collect();
    let (says, now) = in_words(part.sort, &about, is_now);
    let holds = |failed: usize| part.sort == Sort::Tests && all.contains(&failed);
    let kind = match part.sort {
        Sort::Lands => Kind::Home,
        Sort::Commits | Sort::Pushes => Kind::Good,
        _ if failed.is_some_and(holds) => Kind::Warn,
        _ => Kind::Quiet,
    };
    Some(Moment {
        key: format!("moment {}", first.id),
        at: first.at,
        to: last.until.unwrap_or(last.at),
        says,
        now: is_now.then_some(now),
        kind,
        steps: all,
        words: String::new(),
    })
}

/// The line, and the same as something that goes on: `running the tests`.
fn in_words(sort: Sort, steps: &[&Step], is_now: bool) -> (String, String) {
    let many = steps.len();
    let so_far = |doing: &str| match many {
        0 | 1 => sentence(doing),
        many => format!("{},{} so far", sentence(doing), times(many)),
    };
    let told =
        |doing: &str, done: String| (if is_now { so_far(doing) } else { done }, doing.to_owned());
    match sort {
        Sort::Looks => looks(steps, is_now),
        Sort::Builds => builds(steps, is_now),
        Sort::Reads => told("reading what the build said", "Read what the build said".to_owned()),
        Sort::Known(known) => told(known.doing, format!("{}{}", known.done, times(many))),
        Sort::Database => told("asking the database", format!("Asked the database{}", times(many))),
        Sort::Installs => told("installing packages", "Installed packages".to_owned()),
        Sort::Checks => told("checking the code", ended("Checked the code", steps)),
        Sort::Makes => told("building it", ended("Built it", steps)),
        Sort::Tests => told("running the tests", tests(steps)),
        Sort::Writes => {
            let names = named(&names_of(steps));
            let doing = steps.last().map(|step| written(step)).unwrap_or_default();
            let doing = format!("writing {}", brief::tail(&doing, 40));
            (if is_now { sentence(&doing) } else { format!("Wrote {names}") }, doing)
        }
        Sort::Others => others(steps, is_now),
        Sort::Stop => {
            let says = steps.first().map(|step| tried(step)).unwrap_or_default();
            (format!("{says}{}", times(many)), "looking for another way".to_owned())
        }
        Sort::Kept => kept(steps),
        Sort::StopsBuilds => {
            let is = |wanted: fn(&Deed) -> bool| steps.iter().any(|s| wanted(s.deed()));
            let stops = is(|deed| matches!(deed, Deed::StopBuilds(_)));
            let starts = is(|deed| matches!(deed, Deed::StopBuilds(true) | Deed::StartBuilds));
            let says = match (stops, starts) {
                (true, true) => "Stopped builds and started them again",
                (true, false) => "Stopped builds",
                _ => "Started builds",
            };
            (says.to_owned(), "starting builds".to_owned())
        }
        Sort::Commits => commits(steps),
        Sort::Pushes => pushes(steps),
        Sort::Lands => {
            let files = steps.last().map_or("", |step| &step.what);
            (format!("The box ended, {files}"), String::new())
        }
        Sort::Talks => (String::new(), String::new()),
    }
}

fn looks(steps: &[&Step], is_now: bool) -> (String, String) {
    let (mut read, mut searched, mut looked) = (Vec::new(), 0, Vec::new());
    for step in steps {
        match step.deed() {
            Deed::Read(files) => {
                for file in files {
                    if !read.contains(file) {
                        read.push(file.clone());
                    }
                }
            }
            Deed::Search => searched += 1,
            _ => looked.push(step.brief()),
        }
    }
    let doing = match steps.last().map(|step| step.deed()) {
        Some(Deed::Read(_)) => "reading",
        Some(Deed::Search) => "searching",
        _ => "looking around",
    };
    let mut parts = Vec::new();
    match &*read {
        [] => {}
        [one] => parts.push(format!("read {}", brief::tail(one, 40))),
        many if is_now => parts.push(format!("{} so far", world::files(many.len()))),
        many => parts.push(format!("read {}", world::files(many.len()))),
    }
    if is_now {
        let says = match &*parts {
            [files] if read.len() > 1 => format!("{}, {files}", sentence(doing)),
            _ => sentence(doing),
        };
        return (says, doing.to_owned());
    }
    if searched > 0 {
        parts.push(match (searched, parts.is_empty()) {
            (1, true) => "searched the code".to_owned(),
            (1, false) => "searched once".to_owned(),
            (many, true) => format!("searched the code{}", times(many)),
            (many, false) => format!("searched{}", times(many)),
        });
    }
    let says = match (&*parts, &*looked) {
        ([], [one]) => format!("ran {one}"),
        ([], many) => match Known::common(steps) {
            Some(known) => format!("{}{}", crate::look::lower(known.done), times(many.len())),
            None => format!("looked around, {} commands", many.len()),
        },
        ([one], [_, ..]) => format!("{one} and looked around"),
        _ => crate::look::and(&parts),
    };
    (sentence(&says), doing.to_owned())
}

fn builds(steps: &[&Step], is_now: bool) -> (String, String) {
    let many = steps.len();
    let waits = steps.iter().any(|step| *step.deed() == Deed::Wait) || many > 2;
    let is_of_builds = steps.iter().any(|step| *step.deed() != Deed::Wait)
        || steps.iter().any(|step| step.what.contains("gh "));
    if !is_of_builds {
        let says = if is_now { "Waiting for a command" } else { "Waited for a command" };
        return (says.to_owned(), "waiting for a command".to_owned());
    }
    let doing = "waiting for the builds".to_owned();
    let looked = if many > 1 { format!(", looked{}", times(many)) } else { String::new() };
    let says = match (is_now, waits) {
        (true, _) if many > 1 => format!("Waiting for the builds{looked} so far"),
        (true, _) => "Waiting for the builds".to_owned(),
        (false, true) => format!("Waited for the builds{looked}"),
        (false, false) => format!("Looked at the builds{}", times(many)),
    };
    (says, doing)
}

/// `Ran the tests 6 times, the last run passed`
pub(super) fn tests(steps: &[&Step]) -> String {
    let results: Vec<bool> = steps.iter().filter_map(|step| tested(step)).collect();
    let last = steps.last().and_then(|step| tested(step));
    let end = match (steps.len(), last) {
        (_, None) => "",
        (1, Some(true)) => ", they passed",
        (1, Some(false)) => ", some failed",
        (2, Some(true)) if results == [true, true] => ", both passed",
        (_, Some(true)) => ", the last run passed",
        (_, Some(false)) => ", the last run failed",
    };
    format!("Ran the tests{}{end}", times(steps.len()))
}

/// `Built it 3 times, the last time it failed`
fn ended(done: &str, steps: &[&Step]) -> String {
    let last = steps.last().filter(|step| step.known.does.tells).and_then(|step| step.failed);
    let end = match (steps.len(), last) {
        (1, Some(true)) => ", and it failed",
        (_, Some(true)) => ", the last time it failed",
        _ => "",
    };
    format!("{done}{}{end}", times(steps.len()))
}

fn others(steps: &[&Step], is_now: bool) -> (String, String) {
    let mut all: Vec<(&str, usize)> = Vec::new();
    for step in steps {
        match all.iter_mut().find(|(one, _)| *one == step.brief()) {
            Some((_, many)) => *many += 1,
            None => all.push((step.brief(), 1)),
        }
    }
    let used = |step: &Step| if step.did == Did::Called { "used" } else { "ran" };
    let doing = steps.last().map_or_else(String::new, |step| {
        let using = if step.did == Did::Called { "using" } else { "running" };
        format!("{using} {}", step.brief())
    });
    if is_now {
        let many = all.iter().find(|(one, _)| steps.last().is_some_and(|s| s.brief() == *one));
        let many = many.map_or(1, |(_, many)| *many);
        let end = if many > 1 { format!(",{} so far", times(many)) } else { String::new() };
        return (format!("{}{end}", sentence(&doing)), doing);
    }
    let first = steps.first().map_or("ran", |step| used(step));
    let says = match &*all {
        [] => String::new(),
        [(one, many)] => {
            let failed = steps.len() == 1 && steps.iter().any(|step| step.failed == Some(true));
            let end = if failed { ", and it failed" } else { "" };
            format!("{first} {one}{}{end}", times(*many))
        }
        [(one, _), (two, _)] if one.len() + two.len() < 50 => format!("{first} {one} and {two}"),
        [(one, _), rest @ ..] => {
            format!("{first} {one} and {}", crate::look::count(rest.len(), "more", "more"))
        }
    };
    (sentence(&says), doing)
}

/// `Removed .build-23 and coverage`
fn kept(steps: &[&Step]) -> (String, String) {
    let mut names: Vec<String> = Vec::new();
    for name in steps.iter().filter_map(|step| step.back.as_ref()).flat_map(|back| &back.names) {
        if !names.contains(name) {
            names.push(name.clone());
        }
    }
    let removes = steps.iter().all(|step| *step.deed() == Deed::Remove);
    let names = named(&names);
    match steps {
        _ if names.is_empty() => others(steps, false),
        _ if removes => (format!("Removed {names}"), format!("removing {names}")),
        [one] => (sentence(&format!("ran {}", one.brief())), format!("running {}", one.brief())),
        _ => (format!("Changed {names}"), format!("changing {names}")),
    }
}

/// `Committed “Add the page”`
pub(super) fn committed(steps: &[&Step]) -> String {
    commits(steps).0
}

/// `Tried to delete your home folder`, for the first of what rv stopped.
pub(super) fn stopped(steps: &[&Step]) -> Option<String> {
    steps.first().map(|step| tried(step))
}

/// What most of these steps did that is more than a look, and which ones.
pub(super) fn gist<'a>(steps: &[&'a Step]) -> Option<(String, Vec<&'a Step>)> {
    let mut all: Vec<(Sort, Vec<&Step>)> = Vec::new();
    for step in steps {
        let sort = Sort::of(step);
        if sort == Sort::Looks || matches!(sort, Sort::Builds | Sort::Reads) {
            continue;
        }
        match all.iter_mut().find(|(one, _)| *one == sort) {
            Some((_, its)) => its.push(step),
            None => all.push((sort, vec![step])),
        }
    }
    // The first of the longest.
    let (sort, its) = all.into_iter().rev().max_by_key(|(_, its)| its.len())?;
    Some((in_words(sort, &its, false).0, its))
}

fn commits(steps: &[&Step]) -> (String, String) {
    let deeds = || steps.iter().map(|step| step.deed());
    let pushed = deeds()
        .any(|deed| matches!(deed, Deed::Push { .. } | Deed::Commit { is_pushed: true, .. }));
    let commits: Vec<&Option<String>> = deeds()
        .filter_map(
            |deed| if let Deed::Commit { message, .. } = deed { Some(message) } else { None },
        )
        .collect();
    let done = if pushed { "Committed and pushed" } else { "Committed" };
    let last = commits.iter().rev().find_map(|message| message.as_deref());
    let says = match (last, commits.len()) {
        (Some(message), 1) => format!("{done} “{message}”"),
        (Some(message), many) => format!("{done}{}, last “{message}”", times(many)),
        (None, many) => format!("{done}{}", times(many)),
    };
    (says, "committing".to_owned())
}

fn pushes(steps: &[&Step]) -> (String, String) {
    let last = steps.last().map(|step| step.deed());
    let Some(Deed::Push { what, is_safer }) = last else {
        return ("Pushed".to_owned(), "pushing".to_owned());
    };
    let what = what.as_ref().map(|what| format!(" {what}")).unwrap_or_default();
    let end = if *is_safer { " the safer way" } else { "" };
    let failed =
        steps.last().is_some_and(|step| step.known.does.tells && step.failed == Some(true));
    let end = if failed { ", and it failed" } else { end };
    (format!("Pushed{what}{end}"), format!("pushing{what}"))
}

/// `Tried to throw away your open changes`, for what rv stopped.
fn tried(step: &Step) -> String {
    let Some(stop) = &step.stop else { return String::new() };
    let what = match &*stop.rule {
        "git/discard-changes" => "throw away your open changes".to_owned(),
        "git/overwrite-remote" => {
            let runs = rv_shell::read(step.part(), &Limits::default()).runs;
            let branch = runs.iter().find_map(|run| match of_run(run) {
                Some(Deed::Push { what, .. }) => what,
                _ => None,
            });
            let branch = branch.map(|name| name.trim_start_matches('+').to_owned());
            format!("overwrite {} on the remote", branch.unwrap_or_else(|| "commits".to_owned()))
        }
        "folders/home" => "delete your home folder".to_owned(),
        _ => match infinitive(&stop.harm) {
            Some(what) => what,
            None => return format!("Stopped at {}", step.brief()),
        },
    };
    format!("Tried to {what}")
}

/// `Deletes the branch.` as `delete the branch`.
fn infinitive(harm: &str) -> Option<String> {
    let (verb, rest) = harm.trim().trim_end_matches('.').split_once(' ')?;
    let verb = verb.to_lowercase();
    if !verb.chars().all(char::is_alphabetic) {
        return None;
    }
    let short = verb.strip_suffix('s')?;
    let verb = if let Some(start) = verb.strip_suffix("ies") {
        format!("{start}y")
    } else if ["sses", "shes", "ches", "xes", "oes"].iter().any(|end| verb.ends_with(end)) {
        short.trim_end_matches('e').to_owned()
    } else if short.ends_with(['s', 'i', 'u']) || short.len() < 3 {
        return None;
    } else {
        short.to_owned()
    };
    // One sentence is enough for a line.
    let rest = rest.split(". ").next().unwrap_or(rest);
    Some(format!("{verb} {rest}"))
}

#[cfg(test)]
mod tests;
