//! `rv mcp`: servers that every agent shares.
//!
//! Everything about servers is in `rv-mcp`, and what apps have in their own
//! lists is in `rv-hooks`. Here is what a person sees and is asked.

mod add;
mod apps;
pub(super) mod bring;
mod change;
mod connect;
mod find;
mod fix;
mod list;
mod own;
mod page;
mod pick;
mod remove;
#[cfg(test)]
mod tests;
mod tools;
mod who;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use rv_core::{App, Error, Paths, Result, redact};
use rv_keys::proxy::{OnUse, Use};
use rv_keys::{Value, hidden_or_none, index};
use rv_mcp::{Around, How, InBoxes, Reach, Server, Servers, Vault, copied, in_boxes, known, offer};

use super::boxed::THIS_COMPUTER;
use super::clipboard::{self, Copies};
use super::keys::uses::Recorder;
use super::keys::{here, paste};
use crate::args::Mcp;
use crate::look::{self, Key, List, Question, Row, Stage, grey};
use crate::person;
pub(super) use apps::{check, give_back, open_page, put_back, with_rv};

pub(super) fn show(action: Option<Mcp>, json: bool, paths: &Paths) -> Result<ExitCode> {
    if let Some(Mcp::Serve { app }) = &action {
        return serve(app, paths);
    }
    let desk = &Desk::new(paths, &AtTheTerminal, here()?);
    match action {
        Some(Mcp::List { json: true }) => list::as_json(desk),
        None | Some(Mcp::List { .. }) if json => list::as_json(desk),
        None | Some(Mcp::List { .. }) => list::show(desk, None),
        Some(Mcp::Add { name, what }) => add::add(desk, &what, name.as_deref()),
        Some(Mcp::Remove { name }) => remove::remove(desk, name.as_deref()),
        Some(Mcp::Fix { name }) => fix::fix(desk, name.as_deref()),
        Some(Mcp::Serve { app }) => serve(&app, paths),
        Some(Mcp::One(words)) => {
            let words: Vec<&str> = words.iter().map(String::as_str).collect();
            one(desk, &words, json)
        }
    }
}

fn one(desk: &Desk<'_>, words: &[&str], json: bool) -> Result<ExitCode> {
    match words {
        [name] if json => page::as_json(desk, name),
        [name, "--json"] => page::as_json(desk, name),
        [name] => page::one(desk, name),
        [name, "tools"] => tools::one(desk, name),
        [name, "agents" | "who"] => who::one(desk, name),
        [name, "changes"] => change::changes(desk, name),
        [name, turn @ ("on" | "off")] => change::turn(desk, name, *turn == "on", None),
        [name, turn @ ("on" | "off"), "box" | "boxes"] => {
            let (project, _) = super::boxed::project(&desk.here, desk.paths)?;
            change::turn_in_boxes(desk, name, *turn == "on", &project)
        }
        [name, turn @ ("on" | "off"), app] => change::turn(desk, name, *turn == "on", Some(app)),
        _ => Err(Error::Usage {
            what: "rv does not know this about a server.".to_owned(),
            try_this: Some("rv mcp --help"),
        }),
    }
}

/// Whoever answers rv's questions, and what is around their terminal.
trait Person {
    /// An error when no person can be asked.
    fn is_here(&self) -> Result<()>;
    /// The place of their answer. The last one changes nothing.
    fn answers(&self, question: &Question<'_>) -> usize;
    /// Whether it is the first answer.
    fn agrees(&self, question: &Question<'_>) -> bool {
        self.answers(question) == 0
    }
    /// One of these, or `None`.
    fn picks(&self, names: &[String]) -> Option<usize>;
    /// What is switched on in a list when they are done, and the row they
    /// were on. `None` when they gave up.
    fn switches(&self, list: &Switches<'_>) -> Option<(Vec<bool>, usize)>;
    /// Something that must not show. `None` when they gave up.
    fn types(&self, question: &str) -> Result<Option<Value>>;
    /// The address or setup of a server: pasted here, or just copied. `None`
    /// when they gave up.
    fn gives(&self, ask: &str, hint: &str) -> Option<String>;
    /// Empties the clipboard when it holds this. Whether it did.
    fn wipes(&self, copied: &str) -> bool;
    /// Shows a page in their browser. Whether that worked.
    fn opens(&self, page: &str) -> bool;
    /// Where their keys and sign-ins are.
    fn vault(&self, paths: &Paths) -> Vault;
    /// Whether an app with windows is open.
    fn has_open(&self, app: App) -> bool;
    /// Closes the app and opens it again. Whether that worked.
    fn restarts(&self, app: App) -> bool;
}

/// A list whose rows the space bar turns on and off.
struct Switches<'a> {
    rows: &'a dyn Fn(&[bool]) -> Vec<Row>,
    /// More about the row that the person is on.
    below: &'a dyn Fn(usize) -> Vec<String>,
    foot: &'a str,
    start: Vec<bool>,
}

/// What only a person can do.
const DEED: &str = "change the servers of your agents";

struct AtTheTerminal;

impl Person for AtTheTerminal {
    fn is_here(&self) -> Result<()> {
        person::check(DEED)
    }

    fn answers(&self, question: &Question<'_>) -> usize {
        question.put()
    }

    fn picks(&self, names: &[String]) -> Option<usize> {
        let rows = names.iter().map(|name| Row::new(format!("  {name}"))).collect();
        let mut list = List::new(rows, "↑↓ move   ⏎ this one   esc");
        let (at, key) = list.wait(&[Key::Enter], &|_| Vec::new());
        list.clear();
        (key == Key::Enter).then_some(at)
    }

    fn switches(&self, list: &Switches<'_>) -> Option<(Vec<bool>, usize)> {
        let mut now = list.start.clone();
        let mut open = List::new((list.rows)(&now), list.foot);
        loop {
            let (at, key) = open.wait(&[Key::Enter, Key::Letter(' ')], list.below);
            match key {
                Key::Letter(_) => {
                    if let Some(one) = now.get_mut(at) {
                        *one = !*one;
                    }
                    open.change((list.rows)(&now));
                }
                Key::Enter => {
                    open.clear();
                    return Some((now, at));
                }
                _ => {
                    open.leave();
                    return None;
                }
            }
        }
    }

    fn types(&self, question: &str) -> Result<Option<Value>> {
        let hidden = paste::with_hint(question, "it stays hidden · esc cancels");
        let value = hidden_or_none(&look::asking(&hidden))?;
        if let Some(value) = &value {
            let shown = paste::with_hint(question, &paste::ending(value));
            look::instead(&look::asking(&shown));
        }
        Ok(value)
    }

    fn gives(&self, ask: &str, hint: &str) -> Option<String> {
        let mut copies = Copies::watch();
        let setup = || copies.look().filter(|text| !copied::read(text).is_empty());
        look::paste(ask, hint, setup, shown)
    }

    fn wipes(&self, copied: &str) -> bool {
        clipboard::wipe_if(copied)
    }

    fn opens(&self, page: &str) -> bool {
        apps::open_page(page)
    }

    fn vault(&self, paths: &Paths) -> Vault {
        Vault::new(paths)
    }

    fn has_open(&self, app: App) -> bool {
        apps::is_open(app)
    }

    fn restarts(&self, app: App) -> bool {
        apps::restart(app)
    }
}

/// The start of what was pasted, in one line and without the keys in it.
fn shown(text: &str) -> String {
    const LONGEST: usize = 40;
    let mut line = text.split_whitespace().collect::<Vec<_>>().join(" ");
    for (_, value) in copied::read(text).into_iter().flat_map(|draft| draft.secrets) {
        line = line.replace(value.expose(), "••••••••");
    }
    look::cut(&look::plain(&redact::command(&line)), LONGEST)
}

/// Where a person works on their servers.
struct Desk<'a> {
    paths: &'a Paths,
    person: &'a dyn Person,
    /// The folder they are in.
    here: PathBuf,
    /// The project it belongs to.
    project: PathBuf,
    /// The list comes back after each step, so no step says what to type
    /// next.
    stays: bool,
}

impl<'a> Desk<'a> {
    fn new(paths: &'a Paths, person: &'a dyn Person, here: PathBuf) -> Self {
        let project = index::project(&here);
        Self { paths, person, here, project, stays: false }
    }

    fn servers(&self) -> Servers {
        Servers::at(self.paths.servers())
    }

    fn vault(&self) -> Vault {
        self.person.vault(self.paths).in_project(Some(&self.here))
    }

    /// `~/shop`
    fn place(&self) -> String {
        self.called(&self.project)
    }

    fn called(&self, folder: &Path) -> String {
        let home = self.paths.home().canonicalize();
        look::place(folder, home.as_deref().unwrap_or(self.paths.home()))
    }

    fn next(&self, say: &str, command: &str) {
        if !self.stays {
            look::next(say, command);
        }
    }

    fn boxes(&self) -> Boxes {
        Boxes::here(&self.here, self.paths)
    }
}

/// `  Has it now   claude in ~/shop`. These labels are longer than rv's others.
fn fact(label: &str, text: &str) {
    look::fact(&format!("{label:<13}"), text);
}

/// The rows of a list for a program, which has no keys to move in it.
fn print(rows: &[Row]) {
    for (at, row) in rows.iter().enumerate() {
        if !row.top.is_empty() {
            if row.is_apart && at > 0 {
                look::blank();
            }
            look::detail(&row.top);
        }
        look::say(&row.text);
    }
}

/// Shows what rv does while it does it.
fn during<T>(doing: &str, work: impl FnOnce() -> T) -> T {
    let stage = Stage::new();
    let step = stage.act("", doing);
    let done = work();
    step.shown();
    done
}

/// `✓ Signed in to Linear                                      2.6s`
fn did(text: &str, note: &str, took: Duration) {
    let note = if note.is_empty() { String::new() } else { format!("  {}", grey(note)) };
    let line = format!("{} {text}{note}", look::Mark::Done);
    look::say(&look::beside(&line, &grey(&look::short(took))));
}

/// `rv mcp serve <app>`: what apps start.
fn serve(app: &str, paths: &Paths) -> Result<ExitCode> {
    let app = App::from_word(app).ok_or_else(|| Error::Usage {
        what: "rv knows no app by that name.".to_owned(),
        try_this: Some("rv mcp"),
    })?;
    if let Some(served) = super::boxed::servers_outside(paths) {
        return served;
    }
    let around = around(app, None, paths);
    rv_mcp::serve(app, paths, around)?;
    Ok(ExitCode::SUCCESS)
}

/// What the servers of an app get from rv. `project` is the one whose box the
/// app is in.
pub(super) fn around(app: App, project: Option<&Path>, paths: &Paths) -> Around {
    let cwd = project.map(Path::to_owned).or_else(|| std::env::current_dir().ok());
    let vault = Vault::quiet(paths).in_project(cwd.as_deref());
    Around::new(paths, vault, log_keys(app, cwd, paths))
}

/// Writes down where a server's program used one of rv's keys.
fn log_keys(app: App, cwd: Option<PathBuf>, paths: &Paths) -> OnUse {
    let recorder = Recorder::new(paths, app.host(), cwd);
    Arc::new(move |one: Use| recorder.saw(&one))
}

/// `Linear`, or the name it was given.
fn title(server: &Server) -> String {
    title_of(&server.name, &server.how)
}

fn title_of(name: &str, how: &How) -> String {
    let known = known::same_as(how).filter(|known| known.name == name);
    known.map_or_else(|| look::plain(name), |known| known.title.to_owned())
}

/// `mcp.linear.app`, or the program with its words.
fn place(how: &How) -> String {
    match how {
        How::Address { url, .. } => {
            how.site().map_or_else(|| crate::look::plain(url), |site| site.to_string())
        }
        How::Program { program, arguments, .. } => {
            let words: Vec<&str> =
                std::iter::once(program).chain(arguments).map(String::as_str).collect();
            crate::look::plain(&words.join(" "))
        }
    }
}

/// `Claude, Codex and Cursor`
fn names(apps: &[App]) -> String {
    crate::look::and(&apps.iter().map(|app| app.name().to_owned()).collect::<Vec<_>>())
}

/// `claude, codex and cursor`, as they are typed.
fn words(apps: &[App]) -> String {
    const SHOWN: usize = 4;
    let mut words: Vec<String> = apps.iter().map(|app| app.word().to_owned()).collect();
    if let Some(more) = words.len().checked_sub(SHOWN).filter(|more| *more > 1) {
        words.truncate(SHOWN);
        words.push(format!("{more} more"));
    }
    look::and(&words)
}

/// Where the boxes of the project that the person is in find a server.
struct Boxes {
    /// `None` in a folder that no box can start in.
    project: Option<PathBuf>,
    folder: PathBuf,
}

impl Boxes {
    fn here(here: &Path, paths: &Paths) -> Self {
        let project = super::boxed::project(here, paths).ok();
        Self::of(project.map(|(project, _)| project), paths)
    }

    fn of(project: Option<PathBuf>, paths: &Paths) -> Self {
        Self { project, folder: paths.servers() }
    }

    fn have(&self, server: &Server) -> InBoxes {
        let known = offer::load(&self.folder, &server.name).ok().flatten();
        let tools = known.map(|known| known.tools()).unwrap_or_default();
        let project = self.project.as_deref().unwrap_or(Path::new(""));
        in_boxes(server, &tools, project)
    }

    /// `the box in ~/shop`
    fn called(&self, paths: &Paths) -> String {
        match &self.project {
            Some(project) => format!("the box in {}", crate::look::place(project, paths.home())),
            None => "every box".to_owned(),
        }
    }
}

/// What a server that is kept out of boxes could do there.
fn could(reach: Reach) -> String {
    let here = THIS_COMPUTER;
    match reach {
        Reach::Itself => String::new(),
        Reach::Browser => format!("it steers a browser on {here}"),
        Reach::Computer => format!("it can use {here}"),
    }
}

/// How many slips still are the same word.
fn is_near(typed: &str, name: &str) -> bool {
    // Two letters of `exa` are nearly all of it.
    let most = if typed.chars().count() > 4 { 2 } else { 1 };
    crate::typo::slips(&typed.to_lowercase(), name) <= most
}

/// The one of these names that was nearly typed.
fn nearest<'a>(typed: &str, names: impl IntoIterator<Item = &'a str>) -> Option<&'a str> {
    let near = names.into_iter().filter(|name| is_near(typed, name));
    near.min_by_key(|name| crate::typo::slips(&typed.to_lowercase(), name))
}

/// The server that a person means. A near miss is asked about.
fn find(desk: &Desk<'_>, name: &str) -> Result<Option<Server>> {
    let all = desk.servers().all()?;
    let is = |server: &&Server| server.name.eq_ignore_ascii_case(name.trim());
    if let Some(server) = all.iter().find(is) {
        return Ok(Some(server.clone()));
    }
    let Some(near) = nearest(name, all.iter().map(|server| server.name.as_str())) else {
        return Err(rv_mcp::servers::unknown(name));
    };
    let question = format!("rv has no server called {}. Did you mean {near}?", look::plain(name));
    let is_meant = desk.person.agrees(&Question::yes(&question));
    Ok(all.iter().find(|server| is_meant && server.name == near).cloned())
}
