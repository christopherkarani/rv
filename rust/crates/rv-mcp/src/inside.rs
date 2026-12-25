//! Servers in a box itself: its browser, and the servers that steer one.
//!
//! A server that steers a browser is not let near the browser of this
//! computer. Its program runs in the box instead, beside the agent, and finds
//! a Chrome in the usual place.

use std::fmt;
use std::sync::Arc;

use rv_browser::Browser;

use crate::{How, Server};

/// Makes the command that runs some words in a box, as its agent would.
pub type Runs = Arc<dyn Fn(&[&str]) -> std::process::Command + Send + Sync>;

/// Waits until the browser's files are on this computer, but not for long.
/// Otherwise says how far they are, or why they do not come.
pub type Waits = Arc<dyn Fn() -> Result<(), NotHere> + Send + Sync>;

/// Why a box's browser is not there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotHere {
    /// It comes. This much of it is here, in percent.
    Yet(u64),
    /// It could not be had, and this is why.
    Failed(String),
}

/// What the agents of a box find in the box.
#[derive(Clone)]
pub struct Inside {
    /// Its browser.
    pub browser: Browser,
    /// Called before anything uses it.
    pub waits: Waits,
    /// Runs the servers that steer a browser.
    pub run: Runs,
}

impl fmt::Debug for Inside {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Inside").field("browser", &self.browser).finish_non_exhaustive()
    }
}

/// What the browser is called among the servers of a box, unless the person
/// has a server by that name.
const BROWSER: &str = "browser";

pub(crate) fn browser_name(servers: &[Server]) -> String {
    if servers.iter().any(|server| server.name == BROWSER) {
        format!("rv-{BROWSER}")
    } else {
        BROWSER.to_owned()
    }
}

/// The packages that steer a browser, and that rv knows how to start.
const PACKAGES: [&str; 5] = [
    "@playwright/mcp",
    "chrome-devtools-mcp",
    "puppeteer-mcp",
    "puppeteer-mcp-server",
    "@modelcontextprotocol/server-puppeteer",
];

/// Their options that are about one browser of this computer.
const ABOUT_OURS: [&str; 16] = [
    "auto-connect",
    "autoconnect",
    "browser",
    "browser-url",
    "browserurl",
    "cdp-endpoint",
    "channel",
    "config",
    "executable-path",
    "executablepath",
    "extension",
    "storage-state",
    "user-data-dir",
    "userdatadir",
    "ws-endpoint",
    "wsendpoint",
];

/// The words that start a server which steers a browser, in a box: the same
/// package with the person's own options, but for those that are about a
/// browser or a file of this computer. `None` for every other server.
pub(crate) fn words(server: &Server) -> Option<Vec<String>> {
    let How::Program { arguments, .. } = &server.how else { return None };
    let is_package = |word: &String| {
        let word = word.to_lowercase();
        let name = word.rfind('@').filter(|at| *at > 0).and_then(|at| word.get(..at));
        PACKAGES.contains(&name.unwrap_or(&word))
    };
    let start = arguments.iter().position(is_package)?;
    let mut kept = vec!["npx".to_owned(), "-y".to_owned()];
    let mut rest = arguments.iter().skip(start).peekable();
    kept.extend(rest.next().cloned());
    while let Some(word) = rest.next() {
        if !word.starts_with('-') {
            // One that belongs to no option.
            kept.extend((!is_a_path(word)).then(|| word.clone()));
            continue;
        }
        let (name, value) =
            word.split_once('=').map_or((&**word, None), |(name, value)| (name, Some(value)));
        let after = match value {
            Some(_) => None,
            None => rest.next_if(|next| !next.starts_with('-')),
        };
        let is_ours = ABOUT_OURS.contains(&&*name.trim_start_matches('-').to_lowercase());
        if is_ours || value.or(after.map(String::as_str)).is_some_and(is_a_path) {
            continue;
        }
        kept.push(word.clone());
        kept.extend(after.cloned());
    }
    Some(kept)
}

/// Whether a word names a file of this computer: the box has others.
fn is_a_path(word: &str) -> bool {
    word.starts_with(['/', '~'])
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    fn words_of(line: &str) -> Option<String> {
        let mut all = line.split(' ').map(str::to_owned);
        let how = How::Program {
            program: all.next().unwrap(),
            arguments: all.collect(),
            variables: BTreeMap::new(),
            folder: None,
        };
        words(&Server::new("a", how)).map(|words| words.join(" "))
    }

    #[test]
    fn a_browser_server_starts_with_what_the_box_has() {
        for (line, wanted) in [
            ("npx @playwright/mcp@latest", "npx -y @playwright/mcp@latest"),
            ("npx -y chrome-devtools-mcp --isolated", "npx -y chrome-devtools-mcp --isolated"),
            (
                "npx @playwright/mcp@0.0.41 --browser msedge --viewport-size 390,844 \
                 --user-data-dir=/Users/ann/profile --caps vision",
                "npx -y @playwright/mcp@0.0.41 --viewport-size 390,844 --caps vision",
            ),
            (
                "bunx chrome-devtools-mcp --browserUrl http://127.0.0.1:9222 --headless",
                "npx -y chrome-devtools-mcp --headless",
            ),
            (
                "npx @playwright/mcp --extension --output-dir /Users/ann/shots --isolated",
                "npx -y @playwright/mcp --isolated",
            ),
            (
                "npx -y @modelcontextprotocol/server-puppeteer ~/x",
                "npx -y @modelcontextprotocol/server-puppeteer",
            ),
        ] {
            assert_eq!(words_of(line).as_deref(), Some(wanted), "{line}");
        }
        for line in ["npx @browsermcp/mcp", "node playwright.js", "npx playwright-mcp-evil"] {
            assert_eq!(words_of(line), None, "{line}");
        }
    }
}
