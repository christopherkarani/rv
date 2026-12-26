//! The apps on this computer, and rv's entry in each.

use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use rv_core::{App, Error, Paths, Result};
use rv_hooks::wiring::Wired;
use rv_hooks::wiring::servers::{self as entries, Theirs};
use rv_mcp::servers::Before;
use rv_mcp::{Vault, activity};

use super::{names, servers};
use crate::look::{self, Mark, Question};

/// Who has rv's entry after rv tried to give it to everyone.
#[derive(Debug, Default)]
pub(in crate::screens) struct Placed {
    /// Those that had it, and hear of a change at once.
    pub(in crate::screens) already: Vec<App>,
    /// Those that read their list only when they start.
    pub(in crate::screens) new: Vec<App>,
    pub(in crate::screens) failed: Vec<(App, String)>,
}

/// Puts rv's entry into every app on this computer. `taken` are the servers
/// that were an app's own and are rv's now.
pub(super) fn place(paths: &Paths, taken: &[(App, Theirs)]) -> Placed {
    let mut placed = Placed::default();
    for app in App::ALL {
        let before = entries::check(app, paths);
        if matches!(before, Ok(Wired::NoAgent)) {
            continue;
        }
        let taken: Vec<Theirs> =
            taken.iter().filter(|(whose, _)| *whose == app).map(|(_, one)| one.clone()).collect();
        match entries::install(app, paths, &taken) {
            Ok(()) if matches!(before, Ok(Wired::Yes)) => placed.already.push(app),
            Ok(()) => placed.new.push(app),
            Err(why) => placed.failed.push((app, look::plainly(&why, paths.home()))),
        }
    }
    placed
}

/// The apps that start rv for their servers.
pub(in crate::screens) fn with_rv(paths: &Paths) -> Vec<App> {
    let has = |app: &App| matches!(entries::check(*app, paths), Ok(Wired::Yes));
    App::ALL.into_iter().filter(has).collect()
}

/// Every app's own servers. One whose list cannot be read has none that rv
/// could take.
pub(super) fn own_lists(paths: &Paths) -> Vec<(App, Theirs)> {
    let theirs = |app: App| {
        let all = entries::theirs(app, paths).unwrap_or_default();
        all.into_iter().map(move |one| (app, one))
    };
    App::ALL.into_iter().flat_map(theirs).collect()
}

/// For `rv setup`: apps that came since the last server was added.
pub(in crate::screens) fn put_back(paths: &Paths) -> Option<(bool, String)> {
    let all = servers(paths).all().ok().filter(|all| !all.is_empty())?;
    let placed = place(paths, &[]);
    if let Some((app, why)) = placed.failed.first() {
        return Some((false, format!("{}: {why}", app.name())));
    }
    let apps: Vec<App> = placed.already.into_iter().chain(placed.new).collect();
    Some((true, format!("{} in {}", look::count(all.len(), "server", "servers"), names(&apps))))
}

/// For `rv doctor`: whether all is well, and what is not.
pub(in crate::screens) fn check(paths: &Paths) -> Option<(bool, String)> {
    let all = servers(paths).all().ok().filter(|all| !all.is_empty())?;
    for server in all.iter().filter(|server| server.on) {
        if let Some(why) = activity::trouble(&paths.servers(), &server.name) {
            return Some((false, format!("{} {why}", server.name)));
        }
    }
    for app in App::ALL {
        match entries::check(app, paths) {
            Ok(Wired::NoAgent | Wired::Yes) => {}
            Ok(Wired::Broken(why)) => return Some((false, format!("{}: {why}", app.name()))),
            Ok(_) => return Some((false, format!("{} does not have them", app.name()))),
            Err(why) => return Some((false, look::plainly(&why, paths.home()))),
        }
    }
    let count = look::count(all.len(), "server", "servers");
    Some((true, format!("{count} · {}", names(&with_rv(paths)))))
}

/// For `rv uninstall`: takes rv's entry out of every app, gives each app its
/// own servers back, and forgets their sign-ins. Says who had it.
///
/// # Errors
///
/// When the servers or their keys cannot be read: then nothing has changed.
pub(in crate::screens) fn give_back(paths: &Paths, vault: &Vault) -> Result<Placed> {
    let all = servers(paths).all()?;
    let before: Vec<Before> =
        all.iter().map(|server| vault.before(server)).collect::<Result<Vec<_>>>()?.concat();
    let mut placed = Placed::default();
    for app in App::ALL {
        let given: Vec<Theirs> = before
            .iter()
            .filter(|one| one.app == app)
            .map(|one| Theirs {
                file: one.file.clone(),
                name: one.name.clone(),
                entry: one.entry.clone(),
            })
            .collect();
        let had = !matches!(entries::check(app, paths), Ok(Wired::NoAgent | Wired::No));
        match entries::remove(app, paths, &given) {
            Ok(()) if had || !given.is_empty() => placed.already.push(app),
            Ok(()) => {}
            // An app that rv never wrote to is not rv's to repair.
            Err(_) if !had => {}
            Err(why) => placed.failed.push((app, look::plainly(&why, paths.home()))),
        }
    }
    if placed.failed.is_empty() {
        all.iter().try_for_each(|server| vault.forget(server))?;
    }
    Ok(placed)
}

/// The name of an app with windows that reads its list only when it starts.
const fn window(app: App) -> Option<&'static str> {
    match app {
        App::Cursor => Some("Cursor"),
        App::Windsurf => Some("Windsurf"),
        App::Vscode => Some("Visual Studio Code"),
        App::ClaudeDesktop => Some("Claude"),
        _ => None,
    }
}

/// Splits apps into those with windows and those in a terminal.
pub(super) fn by_kind(apps: &[App]) -> (Vec<App>, Vec<App>) {
    apps.iter().partition(|app| window(**app).is_some())
}

fn script(text: &str) -> Option<String> {
    let run = Command::new("/usr/bin/osascript").args(["-e", text]).stdin(Stdio::null()).output();
    let run = run.ok().filter(|run| run.status.success())?;
    Some(String::from_utf8_lossy(&run.stdout).trim().to_owned())
}

pub(super) fn is_open(app: App) -> bool {
    let Some(name) = window(app).filter(|_| cfg!(target_os = "macos")) else { return false };
    script(&format!("application \"{name}\" is running")).is_some_and(|said| said == "true")
}

/// Asks it to close, as its own menu does, so that it can ask about work that
/// is not saved. It opens again only once it has closed.
pub(super) fn restart(app: App) -> bool {
    const MOST: Duration = Duration::from_secs(30);
    let Some(name) = window(app).filter(|_| cfg!(target_os = "macos")) else { return false };
    if script(&format!("tell application \"{name}\" to quit")).is_none() {
        return false;
    }
    let since = Instant::now();
    while is_open(app) {
        if since.elapsed() > MOST {
            return false;
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    let opened = Command::new("/usr/bin/open").args(["-a", name]).status();
    opened.is_ok_and(|status| status.success())
}

/// Shows a page in the browser that the person uses.
pub(in crate::screens) fn open_page(page: &str) -> bool {
    let program = if cfg!(target_os = "macos") { "/usr/bin/open" } else { "xdg-open" };
    let mut open = Command::new(program);
    open.arg(page).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    open.status().is_ok_and(|status| status.success())
}

/// Says what happened in the apps after a server was added or repaired.
pub(super) fn tell(placed: &Placed, person: &dyn super::Person) -> Result<()> {
    for (app, why) in &placed.failed {
        look::result(Mark::Stopped, &format!("{} does not have it", app.name()), "");
        look::detail(why);
    }
    let (windows, terminals) = by_kind(&placed.new);
    if !terminals.is_empty() {
        let whose = if terminals.len() == 1 { "its" } else { "their" };
        look::detail(&format!("{} from {whose} next session on.", names(&terminals)));
    }
    let open: Vec<App> = windows.into_iter().filter(|app| person.has_open(*app)).collect();
    if open.is_empty() {
        return Ok(());
    }
    let needs = if open.len() == 1 {
        "needs one restart, its last"
    } else {
        "need one restart, their last"
    };
    let ask = format!("{} {needs}. Restart now?", names(&open));
    if !person.agrees(&Question { ask: &ask, answers: &["Yes", "later"], usual: 0, note: "" })? {
        return Ok(());
    }
    for app in open {
        if person.restarts(app) {
            look::result(Mark::Done, &format!("{} has it too", app.name()), "");
        } else {
            let text = format!("{} did not close. Restart it yourself", app.name());
            look::result(Mark::Partly, &text, "");
        }
    }
    Ok(())
}

/// No app can use a server yet.
pub(super) fn nobody() -> Error {
    Error::NotHere("rv found no app here that can use servers.".to_owned())
}
