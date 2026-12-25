//! The browser of a box: got once for this computer, and there for every
//! project with web pages. A box can do without it, so nothing here ends a
//! start but Ctrl-C.

use std::ffi::OsString;
use std::fs::File;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use rv_box::engine::Who;
use rv_box::{fetch, run};
use rv_browser::{Browser, Logins};
use rv_core::{Error, Result};

use super::super::run::few;
use super::THIS_COMPUTER;
use super::start::{NotStarted, Start, Started, Step, is_disk_full, is_offline};
use crate::look::{self, Arrived, Mark, line, typed};

/// Web projects run a dev server and a browser beside the agent.
pub(super) const MEMORY: u32 = 4096;

/// Puppeteer would get a Chrome of its own, which lacks libraries in there.
/// Playwright has no such variable; it finds the Chrome when it is asked for
/// the channel `chrome`, and rv tells the agent so.
pub(super) fn environment() -> [(String, OsString); 2] {
    [("PUPPETEER_EXECUTABLE_PATH", rv_browser::CHROME), ("PUPPETEER_SKIP_DOWNLOAD", "1")]
        .map(|(name, value)| (name.to_owned(), value.into()))
}

/// Whether this box gets a browser.
pub(super) enum Got {
    /// No web pages here.
    NotWanted,
    Yes,
    /// It could not be had, and this is why.
    No(String),
}

impl Start<'_> {
    /// Chromium for boxes, when this project wants it. One rv gets it, and
    /// others wait for it.
    pub(super) fn get_browser(&self, is_over: &AtomicBool) -> Step<Got> {
        if !self.project.join("package.json").is_file() {
            return Ok(Got::NotWanted);
        }
        if fetch::has_browser(self.paths) {
            return Ok(Got::Yes);
        }
        let goes_on = || !self.interrupt.is_typed() && !is_over.load(Ordering::Relaxed);
        // Also a start that is otherwise brief waits for this.
        let step = self.stage.act("Chromium", "Getting a browser for the box");
        let mut arrived = Arrived::new();
        let got = loop {
            match run::try_turn(self.paths, "browser") {
                Err(why) => break Err(why),
                Ok(Some(_turn)) => {
                    // The one before may have got it.
                    if fetch::has_browser(self.paths) {
                        break Ok(true);
                    }
                    break fetch::fetch_browser(self.paths, &mut |now, all| {
                        arrived.now(now, all);
                        step.bar(&arrived);
                        self.title(&format!("{}%", arrived.percent()));
                        goes_on()
                    });
                }
                Ok(None) if goes_on() => std::thread::sleep(Duration::from_millis(80)),
                Ok(None) => break Ok(false),
            }
        };
        match got {
            Ok(true) => {
                let size = look::megabytes(fetch::BROWSER_SIZE);
                step.done(&format!("{size} MB, only this once"));
                Ok(Got::Yes)
            }
            _ if self.interrupt.is_typed() => {
                Err(NotStarted::Stopped(Some(format!("{} kept", arrived.of()))))
            }
            Ok(false) => Err(NotStarted::Stopped(None)),
            Err(why) => {
                let why = why.to_string();
                Ok(Got::No(if is_disk_full(&why) {
                    format!("{THIS_COMPUTER}'s disk is full")
                } else if is_offline(&why) {
                    "no connection".to_owned()
                } else {
                    look::plain(&why)
                }))
            }
        }
    }

    /// The browser of this box, with the sign-ins of this project, and what
    /// is wrong with it.
    pub(super) fn browser(&self, got: Got) -> (Option<Browser>, Option<String>) {
        match got {
            Got::NotWanted => return (None, None),
            Got::No(why) => {
                return (
                    None,
                    Some(format!("this box has none: {why} · the next start tries again")),
                );
            }
            Got::Yes => {}
        }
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
        (Some(browser), wrong)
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

/// `◐ Browser   this box has none: no connection`
pub(super) fn browser_line(wrong: &str) -> String {
    line(Mark::Partly, "Browser", wrong, "")
}
