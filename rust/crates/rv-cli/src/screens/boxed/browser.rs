//! The browser of a box. Every box has one, and its agent knows. Its files
//! come once for this computer, while the first box is at work: it starts
//! without them, and never waits.

use std::ffi::OsString;
use std::fs::File;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use rv_box::engine::Who;
use rv_box::{fetch, run};
use rv_browser::{Browser, Logins};
use rv_core::{Error, Paths, Result};
use rv_mcp::{NotHere, Waits};

use super::super::run::few;
use super::THIS_COMPUTER;
use super::start::{Start, Started, is_disk_full, is_offline};
use crate::look::{self, Arrived, Mark, Stage, line, typed};

/// How long an agent's call waits for the files. Some agents give a tool one
/// minute, and then never hear why.
const A_CALL: Duration = Duration::from_secs(45);
/// How often rv looks whether another one of it got the browser.
const LOOK: Duration = Duration::from_millis(80);

/// Puppeteer would get a Chrome of its own, which lacks libraries in there.
/// Playwright has no such variable; it finds the Chrome when it is asked for
/// the channel `chrome`, and rv tells the agent so.
pub(super) fn environment() -> [(String, OsString); 2] {
    [("PUPPETEER_EXECUTABLE_PATH", rv_browser::CHROME), ("PUPPETEER_SKIP_DOWNLOAD", "1")]
        .map(|(name, value)| (name.to_owned(), value.into()))
}

/// Gets the browser for this computer, unless it is here. One rv gets it, and
/// others wait for it. `false` when `goes_on` ended it; what arrived is kept.
fn get(paths: &Paths, goes_on: &dyn Fn() -> bool) -> Result<bool> {
    loop {
        if fetch::has_browser(paths) {
            return Ok(true);
        }
        if !goes_on() {
            return Ok(false);
        }
        match run::try_turn(paths, "browser")? {
            // The one before may have got it.
            Some(_turn) if fetch::has_browser(paths) => return Ok(true),
            Some(_turn) => return fetch::fetch_browser(paths, &mut |_, _| goes_on()),
            None => std::thread::sleep(LOOK),
        }
    }
}

/// Why it could not be had, in a few words.
fn why_not(why: &Error) -> String {
    let why = why.to_string();
    if is_disk_full(&why) {
        format!("{THIS_COMPUTER}'s disk is full")
    } else if is_offline(&why) {
        "no connection".to_owned()
    } else {
        look::plain(&why).trim_end_matches('.').to_owned()
    }
}

/// The same for a person who waits. `None` when they stopped it.
pub(in crate::screens) fn get_for_a_person(
    paths: &Paths,
    stage: &Stage,
    goes_on: &(dyn Fn() -> bool + Sync),
) -> Option<std::result::Result<(), String>> {
    if fetch::has_browser(paths) {
        return Some(Ok(()));
    }
    let step = stage.act("Chromium", "Getting the browser for boxes");
    let is_over = AtomicBool::new(false);
    let got = std::thread::scope(|scope| {
        let gets = scope.spawn(|| {
            let got = get(paths, goes_on);
            is_over.store(true, Ordering::Relaxed);
            got
        });
        let mut arrived = Arrived::new();
        while !is_over.load(Ordering::Relaxed) {
            arrived.now(fetch::browser_arrived(paths), fetch::BROWSER_SIZE);
            step.bar(&arrived);
            std::thread::sleep(LOOK);
        }
        gets.join().unwrap_or(Ok(false))
    });
    match got {
        Ok(true) => {
            let size = look::megabytes(fetch::BROWSER_SIZE);
            step.done(&format!("{size} MB, only this once"));
            Some(Ok(()))
        }
        Ok(false) => None,
        // Ctrl-C ends the program that downloads too, sometimes first.
        Err(_) if !goes_on() => None,
        Err(why) => Some(Err(why_not(&why))),
    }
}

/// Gets the browser while a box is at work. Dropping it ends that; what
/// arrived is kept.
pub(super) struct Gets(Arc<Getting>);

/// Gets it, unless it is here, for as long as the box runs.
type Fetches = Box<dyn Fn(&dyn Fn() -> bool) -> Result<bool> + Send + Sync>;

struct Getting {
    paths: Paths,
    fetches: Fetches,
    browser: Browser,
    state: Mutex<State>,
    changed: Condvar,
    is_over: AtomicBool,
}

#[derive(Default)]
struct State {
    is_going: bool,
    /// Why it did not come the last time.
    failed: Option<String>,
}

impl Gets {
    pub(super) fn new(paths: &Paths, browser: Browser) -> Self {
        let here = paths.clone();
        Self::with(paths, browser, Box::new(move |goes_on| get(&here, goes_on)))
    }

    fn with(paths: &Paths, browser: Browser, fetches: Fetches) -> Self {
        Self(Arc::new(Getting {
            paths: paths.clone(),
            fetches,
            browser,
            state: Mutex::default(),
            changed: Condvar::new(),
            is_over: AtomicBool::new(false),
        }))
    }

    /// Gets it now, before anybody asks: a Chromium that a project gets by
    /// itself needs its libraries and fonts too. Whoever asks later hears
    /// why it did not come.
    pub(super) fn begin(&self) {
        if !fetch::has_browser(&self.0.paths) {
            let _ = self.0.go(&mut self.0.state());
        }
    }

    /// What a call waits for before it uses the browser.
    pub(super) fn waits(&self) -> Waits {
        let getting = Arc::clone(&self.0);
        Arc::new(move || getting.wait(A_CALL))
    }
}

impl Drop for Gets {
    fn drop(&mut self) {
        self.0.is_over.store(true, Ordering::Relaxed);
    }
}

impl Getting {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn wait(self: &Arc<Self>, patience: Duration) -> std::result::Result<(), NotHere> {
        if !fetch::has_browser(&self.paths) {
            let mut state = self.state();
            self.go(&mut state).map_err(|why| NotHere::Failed(why.to_string()))?;
            let goes = |state: &mut State| state.is_going;
            let waited = self.changed.wait_timeout_while(state, patience, goes);
            let (state, _) = waited.unwrap_or_else(PoisonError::into_inner);
            if let Some(why) = &state.failed {
                return Err(NotHere::Failed(why.clone()));
            }
        }
        if fetch::has_browser(&self.paths) {
            // Another box of this computer may have got it.
            self.browser.has_come();
            return Ok(());
        }
        let here = fetch::browser_arrived(&self.paths);
        Err(NotHere::Yet(here.saturating_mul(100) / fetch::BROWSER_SIZE))
    }

    fn go(self: &Arc<Self>, state: &mut State) -> std::io::Result<()> {
        if !state.is_going {
            state.failed = None;
            let getting = Arc::clone(self);
            let gets = std::thread::Builder::new().name("rv-browser-gets".to_owned());
            gets.spawn(move || getting.get())?;
            state.is_going = true;
        }
        Ok(())
    }

    fn get(&self) {
        let got = (self.fetches)(&|| !self.is_over.load(Ordering::Relaxed));
        if matches!(got, Ok(true)) {
            self.browser.has_come();
        }
        let mut state = self.state();
        state.is_going = false;
        state.failed = match got {
            Ok(true) => None,
            Ok(false) => Some("this box ends".to_owned()),
            Err(why) => Some(why_not(&why)),
        };
        self.changed.notify_all();
    }
}

impl Start<'_> {
    /// The browser of this box, with the sign-ins of this project, and what
    /// is wrong with it.
    pub(super) fn browser(&self) -> (Browser, Option<String>) {
        let step = self.stage.step("Browser", "Opening the box's browser");
        step.when_slow("A window is asking to use rv's keys: choose Always Allow.");
        let logins = Logins::of(self.project, self.paths);
        let (browser, wrong) = match Browser::new(logins.clone()) {
            Ok(browser) => (browser, None),
            Err(why) => {
                let sites: Vec<String> =
                    logins.sites().iter().map(|site| site.name().to_owned()).collect();
                let why = look::plainly(&why, self.paths.home());
                let wrong = format!("signed out of {}: {why}", few(&sites));
                (Browser::signed_out(logins), Some(wrong))
            }
        };
        let mut found = format!("{} shows it live", typed("rv browser"));
        let sites = browser.sites();
        if !sites.is_empty() {
            found.push_str(&format!(" · signed in to {}", few(&sites)));
        }
        step.done(&found);
        (browser, wrong)
    }
}

impl Started {
    /// Starts the browser's service, now that the box runs. An agent that
    /// asks for the browser before waits for it.
    pub(super) fn start_browser(&mut self, browser: &Browser) {
        match self.run_browser(browser) {
            Ok(running) => self.doors.browser = Some(running),
            Err(why) => self.wrong.push(browser_line(&look::plain(&why.to_string()))),
        }
    }

    fn run_browser(&self, browser: &Browser) -> Result<rv_browser::Running> {
        let words = rv_browser::program();
        let mut command = self.engine.beside_command(&self.run.name(), Who::Root, &words);
        let said = self.run.folder().join("browser.log");
        command.stderr(File::create(&said).map_err(Error::file("Writing", &said))?);
        let trusts: Vec<&str> = self.doors.proxy.own_key_hash().into_iter().collect();
        browser.start(command, &trusts, &self.run.folder().join(rv_browser::SOCKET))
    }
}

/// `◐ Browser   signed out of shop.com: the key store is locked`
pub(super) fn browser_line(wrong: &str) -> String {
    line(Mark::Partly, "Browser", wrong, "")
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::AtomicUsize;
    use std::time::Instant;

    use super::*;

    const SHORT: Duration = Duration::from_millis(60);
    const LONG: Duration = Duration::from_secs(20);

    struct World {
        _home: tempfile::TempDir,
        paths: Paths,
        asked: Arc<AtomicUsize>,
    }

    impl World {
        fn new() -> Self {
            let home = tempfile::tempdir().unwrap();
            let paths = Paths::at(home.path().join(".rv2"), home.path());
            Self { _home: home, paths, asked: Arc::default() }
        }

        fn gets(
            &self,
            how: impl Fn(&dyn Fn() -> bool) -> Result<bool> + Send + Sync + 'static,
        ) -> Gets {
            let browser = Browser::signed_out(Logins::of(self.paths.home(), &self.paths));
            let asked = Arc::clone(&self.asked);
            let fetches = move |goes_on: &dyn Fn() -> bool| {
                asked.fetch_add(1, Ordering::Relaxed);
                how(goes_on)
            };
            Gets::with(&self.paths, browser, Box::new(fetches))
        }

        fn comes(paths: &Paths) {
            let place = fetch::browser(paths).join("bin");
            std::fs::create_dir_all(&place).unwrap();
            std::fs::write(place.join("chromium"), "").unwrap();
        }
    }

    #[test]
    fn a_call_waits_and_then_says_how_far_it_is() {
        let world = World::new();
        let go = Arc::new(AtomicBool::new(false));
        let (paths, goes) = (world.paths.clone(), Arc::clone(&go));
        let gets = world.gets(move |_| {
            while !goes.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(5));
            }
            World::comes(&paths);
            Ok(true)
        });
        assert_eq!(gets.0.wait(SHORT), Err(NotHere::Yet(0)));
        // Two agents wait for the same one.
        let other = Arc::clone(&gets.0);
        let other = std::thread::spawn(move || other.wait(LONG));
        go.store(true, Ordering::Relaxed);
        assert_eq!((gets.0.wait(LONG), other.join().unwrap()), (Ok(()), Ok(())));
        assert_eq!(world.asked.load(Ordering::Relaxed), 1);
        // From now on it is simply there.
        assert_eq!(gets.0.wait(Duration::ZERO), Ok(()));
        assert_eq!(world.asked.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn it_comes_before_anybody_asks() {
        let world = World::new();
        let paths = world.paths.clone();
        let gets = world.gets(move |_| {
            World::comes(&paths);
            Ok(true)
        });
        gets.begin();
        assert_eq!(gets.0.wait(LONG), Ok(()));
        gets.begin();
        assert_eq!(world.asked.load(Ordering::Relaxed), 1);
    }

    #[test]
    fn what_went_wrong_is_said_and_tried_again() {
        let world = World::new();
        let gets = world.gets(|_| {
            let why = "curl: (6) Could not resolve host: ghcr.io".to_owned();
            Err(Error::Program { program: "curl".to_owned(), why })
        });
        for tries in 1..=2 {
            let failed = Err(NotHere::Failed("no connection".to_owned()));
            assert_eq!(gets.0.wait(LONG), failed);
            assert_eq!(world.asked.load(Ordering::Relaxed), tries);
        }
    }

    #[test]
    fn it_ends_with_the_box() {
        let world = World::new();
        let gets = world.gets(|goes_on| {
            while goes_on() {
                std::thread::sleep(Duration::from_millis(5));
            }
            Ok(false)
        });
        let begin = Instant::now();
        let call = Arc::clone(&gets.0);
        let call = std::thread::spawn(move || call.wait(LONG));
        while world.asked.load(Ordering::Relaxed) == 0 {
            std::thread::sleep(Duration::from_millis(5));
        }
        drop(gets);
        assert_eq!(call.join().unwrap(), Err(NotHere::Failed("this box ends".to_owned())));
        assert!(begin.elapsed() < LONG);
    }
}
