//! A person's side of the browser of a box that runs: what `rv browser` says
//! to it and hears from it.

use std::io::{self, BufReader, Write as _};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::thread;

use serde_json::{Value, json};

use crate::{LONGEST, Site, lines};

/// A connection to the browser. Dropping it hands the browser back to the
/// agent.
#[derive(Debug)]
pub struct Watcher(UnixStream);

/// One line from the browser, as far as a terminal cares.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Said {
    /// How things stand.
    State {
        /// Whether a sign-in to a site goes on.
        is_signing: bool,
        /// The sites it is signed in to.
        sites: Vec<String>,
    },
    /// The person signed in to a site, and pressed Done.
    Shared {
        /// Why the sign-in ends with this box, when it could not be kept.
        lost: Option<String>,
    },
    /// The person gave up a sign-in.
    Unshared,
    /// It is signed out of a site.
    Forgot {
        /// Why the sign-in is still kept outside, when it could not be
        /// deleted there.
        lost: Option<String>,
    },
    /// What was asked cannot be done.
    Error(String),
    /// For the window alone.
    Other,
}

impl Said {
    /// Reads a line. Pictures are not looked at.
    #[must_use]
    pub fn read(line: &[u8]) -> Self {
        if line.starts_with(b"{\"frame\"") {
            return Self::Other;
        }
        let Ok(said) = serde_json::from_slice::<Value>(line) else { return Self::Other };
        let words = |value: &Value| value.as_str().map(str::to_owned);
        let lost = said.get("lost").and_then(words);
        if let Some(state) = said.get("state") {
            let site = state.get("site").and_then(Value::as_str).unwrap_or_default();
            let sites = state.get("sites").and_then(Value::as_array).into_iter().flatten();
            Self::State { is_signing: !site.is_empty(), sites: sites.filter_map(words).collect() }
        } else if said.get("shared").is_some() {
            Self::Shared { lost }
        } else if said.get("unshared").is_some() {
            Self::Unshared
        } else if said.get("forgot").is_some() {
            Self::Forgot { lost }
        } else if let Some(why) = said.get("error").and_then(words) {
            Self::Error(why)
        } else {
            Self::Other
        }
    }
}

impl Watcher {
    /// Connects to [`SOCKET`](crate::SOCKET) in the folder of a run. `hears`
    /// gets each line, from another thread, and `None` when the browser is
    /// gone.
    ///
    /// # Errors
    ///
    /// When nobody listens there.
    pub fn connect(
        socket: &Path,
        mut hears: impl FnMut(Option<Vec<u8>>) + Send + 'static,
    ) -> io::Result<Self> {
        let stream = UnixStream::connect(socket)?;
        let mut from = BufReader::with_capacity(256 * 1024, stream.try_clone()?);
        thread::Builder::new().name("rv-browser-watch".to_owned()).spawn(move || {
            while let Some(line) = lines::next(&mut from, LONGEST) {
                hears(Some(line));
            }
            hears(None);
        })?;
        Ok(Self(stream))
    }

    /// Says a line that came from the [`Window`](crate::Window).
    pub fn say(&self, line: &[u8]) {
        // When it is gone, `hears` gets to know.
        let _ = (&self.0).write_all(line);
    }

    /// Opens a site in a place of its own, for the person to sign in.
    pub fn share(&self, site: &Site) {
        self.say(&lines::line(&json!({"do": "share", "site": site.name()})));
    }

    /// Signs out of a site.
    pub fn forget(&self, site: &Site) {
        self.say(&lines::line(&json!({"do": "forget", "site": site.name()})));
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        let _ = self.0.shutdown(Shutdown::Both);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_line_is_read_for_the_terminal() {
        let read = |line: &str| Said::read(line.as_bytes());
        let sites = vec!["a.com".to_owned(), "b.com".to_owned()];
        assert_eq!(
            read(r#"{"state": {"driver": "you", "site": "", "sites": ["a.com", "b.com"]}}"#),
            Said::State { is_signing: false, sites }
        );
        assert_eq!(
            read(r#"{"state": {"site": "a.com"}}"#),
            Said::State { is_signing: true, sites: Vec::new() }
        );
        assert_eq!(read(r#"{"shared": "a.com"}"#), Said::Shared { lost: None });
        assert_eq!(
            read(r#"{"forgot": "a.com", "lost": "no room"}"#),
            Said::Forgot { lost: Some("no room".to_owned()) }
        );
        assert_eq!(read(r#"{"error": "no"}"#), Said::Error("no".to_owned()));
        assert_eq!(read(r#"{"row": {"tool": "open"}}"#), Said::Other);
        assert_eq!(read("{"), Said::Other);
    }
}
