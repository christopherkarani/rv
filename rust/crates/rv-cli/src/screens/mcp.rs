//! `rv mcp`: servers that every agent shares.
//!
//! Everything about servers is in `rv-mcp`, and what apps have in their own
//! lists is in `rv-hooks`. Here is what a person sees and is asked.

mod add;
mod apps;
mod change;
mod clipboard;
mod fix;
mod show;
#[cfg(test)]
mod tests;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;

use jiff::Timestamp;
use rv_core::{App, Error, Paths, Result};
use rv_keys::Value;
use rv_keys::proxy::{OnUse, Use};
use rv_log::{Entry, Event, Log};
use rv_mcp::{Around, How, Server, Servers, Vault, known};

use crate::args::Mcp;
use crate::look::Question;
use crate::person;
pub(super) use apps::{check, give_back, open_page, put_back, with_rv};

pub(super) fn show(action: Option<Mcp>, paths: &Paths) -> Result<ExitCode> {
    let person = &AtTheTerminal;
    match action {
        None => show::all(paths),
        Some(Mcp::Add { name, what }) => add::add(&what, name.as_deref(), paths, person),
        Some(Mcp::Remove { name }) => change::remove(name.as_deref(), paths, person),
        Some(Mcp::Fix { name }) => fix::fix(name.as_deref(), paths, person),
        Some(Mcp::Serve { app }) => serve(&app, paths),
        Some(Mcp::One(words)) => {
            let words: Vec<&str> = words.iter().map(String::as_str).collect();
            match words.as_slice() {
                [name] => show::one(name, paths),
                [name, "changes"] => change::changes(name, paths, person),
                [name, turn @ ("on" | "off")] => {
                    change::turn(name, *turn == "on", None, paths, person)
                }
                [name, turn @ ("on" | "off"), app] => {
                    change::turn(name, *turn == "on", Some(app), paths, person)
                }
                _ => Err(Error::Usage {
                    what: "rv does not know this about a server.".to_owned(),
                    try_this: Some("rv mcp --help"),
                }),
            }
        }
    }
}

/// Whoever answers rv's questions, and what is around their terminal.
trait Person {
    /// An error when no person can be asked.
    fn is_here(&self) -> Result<()>;
    /// Yes or no.
    fn agrees(&self, question: &str) -> Result<bool>;
    /// Something that must not show.
    fn types(&self, question: &str) -> Result<Value>;
    /// Waits for the next text they copy. `None` where rv cannot see that.
    fn copies(&self) -> Option<String>;
    /// Empties the clipboard.
    fn wipes_the_copy(&self);
    /// Shows a page in their browser. Whether that worked.
    fn opens(&self, page: &str) -> bool;
    /// Where their keys and sign-ins are.
    fn vault(&self, paths: &Paths) -> Vault;
    /// Whether an app with windows is open.
    fn has_open(&self, app: App) -> bool;
    /// Closes the app and opens it again. Whether that worked.
    fn restarts(&self, app: App) -> bool;
}

/// What only a person can do.
const DEED: &str = "change the servers of your agents";

struct AtTheTerminal;

impl Person for AtTheTerminal {
    fn is_here(&self) -> Result<()> {
        person::check(DEED)
    }

    fn agrees(&self, question: &str) -> Result<bool> {
        person::agrees(DEED, &Question::no(question))
    }

    fn types(&self, question: &str) -> Result<Value> {
        rv_keys::hidden(question)
    }

    fn copies(&self) -> Option<String> {
        clipboard::next()
    }

    fn wipes_the_copy(&self) {
        clipboard::wipe();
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
    Around::new(paths, Vault::quiet(paths), log_keys(app, cwd, paths))
}

/// Writes down where a server's program used one of rv's keys.
fn log_keys(app: App, cwd: Option<PathBuf>, paths: &Paths) -> OnUse {
    let log = Log::at(paths.log());
    Arc::new(move |one: Use| {
        for key in &one.keys {
            let at = Timestamp::now();
            let event = Event::KeyUsed {
                key: key.clone(),
                to: one.host.clone(),
                request: format!("{} {}", one.method, one.path),
                status: one.status,
            };
            let id = rv_log::new_id(at);
            let entry = Entry { id, at, host: app.host(), session: None, cwd: cwd.clone(), event };
            let _ = log.add(&entry);
        }
    })
}

fn servers(paths: &Paths) -> Servers {
    Servers::at(paths.servers())
}

/// `Linear`, or the name it was given.
fn title(server: &Server) -> String {
    known::same_as(&server.how).map_or_else(|| server.name.clone(), |known| known.title.to_owned())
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

/// The server that a person means. A near miss is asked about.
fn find(name: &str, paths: &Paths, person: &dyn Person) -> Result<Option<Server>> {
    let all = servers(paths).all()?;
    let is = |server: &&Server| server.name.eq_ignore_ascii_case(name.trim());
    if let Some(server) = all.iter().find(is) {
        return Ok(Some(server.clone()));
    }
    let near = all.iter().map(|server| (strsim::damerau_levenshtein(&server.name, name), server));
    let near = near.min_by_key(|(far, _)| *far).filter(|(far, _)| *far <= 2 && *far < name.len());
    let Some((_, near)) = near else { return Err(rv_mcp::servers::unknown(name)) };
    let question = format!(
        "rv has no server called {}. Did you mean {}?",
        crate::look::plain(name),
        near.name
    );
    Ok(person.agrees(&question)?.then(|| near.clone()))
}
