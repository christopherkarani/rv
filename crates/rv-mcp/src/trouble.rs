//! Why a server cannot be used, in words that follow its name.

use std::error::Error as StdError;
use std::fmt;
use std::io::ErrorKind;

use rmcp::ServiceError;
use rmcp::service::ClientInitializeError;
use rmcp::transport::streamable_http_client::{
    AuthRequiredError, HttpStatusError, InsufficientScopeError, StreamableHttpError,
};
use serde::{Deserialize, Serialize};

/// What went wrong. It reads as a sentence after the server's name:
/// "playwright needs npx, which is not on this computer."
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
#[non_exhaustive]
pub enum Trouble {
    /// Its program is not on this computer.
    NotInstalled(String),
    /// Its program ended. What it said last.
    Stopped(Option<String>),
    /// It did not answer in time.
    Slow,
    /// It wants a person to sign in, again or for the first time.
    SignIn,
    /// It does not take the key it was given.
    KeyRefused,
    /// rv cannot give it what it needs.
    NoKey(String),
    /// Nothing answers at its address.
    Unreachable(String),
    /// The browser of the box, which rv gets at this moment.
    Coming {
        /// How much of it is here.
        percent: u64,
    },
    /// Something else, in the words of whoever noticed.
    Other(String),
}

impl fmt::Display for Trouble {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotInstalled(program) => {
                write!(f, "needs {program}, which is not on this computer.")
            }
            Self::Stopped(None) => f.write_str("stopped without a word."),
            Self::Stopped(Some(said)) => write!(f, "stopped. It said: {}", sentence(said)),
            Self::Slow => f.write_str("does not answer."),
            Self::SignIn => f.write_str("wants you to sign in."),
            Self::KeyRefused => f.write_str("does not take its key."),
            Self::NoKey(why) => write!(f, "has no key. {why}"),
            Self::Unreachable(host) => write!(f, "cannot be reached at {host}."),
            Self::Coming { percent } => write!(
                f,
                "is on its way: rv gets it once for this computer, and {percent}% of it is here. \
                 Go on with something else, and call this again in half a minute."
            ),
            Self::Other(why) => write!(f, "does not work: {}", sentence(why)),
        }
    }
}

impl StdError for Trouble {}

/// Programs often leave out the full stop, and more words follow.
fn sentence(said: &str) -> String {
    let said = said.trim_end();
    let is_open = said.ends_with(|c: char| c.is_alphanumeric() || ")]'\"`".contains(c));
    if is_open { format!("{said}.") } else { said.to_owned() }
}

impl Trouble {
    /// Whether it stays until somebody does something about it.
    pub(crate) const fn stays(&self) -> bool {
        !matches!(self, Self::Slow | Self::Other(_))
    }

    /// What the library says about a server that did not start.
    pub(crate) fn at_start(why: &ClientInitializeError, has_key: bool, host: &str) -> Self {
        match why {
            ClientInitializeError::ConnectionClosed(_) => Self::Stopped(None),
            ClientInitializeError::JsonRpcError(said) => Self::Other(tidy(&said.message)),
            why if why.is_authorization_required() => refused(has_key),
            ClientInitializeError::TransportError { error, .. } => {
                Self::of(&*error.error, has_key, host)
            }
            why => Self::of(why, has_key, host),
        }
    }

    /// The same about one that ran and could not answer.
    pub(crate) fn at_work(why: &ServiceError, has_key: bool, host: &str) -> Self {
        match why {
            ServiceError::TransportClosed => Self::Stopped(None),
            ServiceError::Timeout { .. } => Self::Slow,
            ServiceError::McpError(said) => Self::Other(tidy(&said.message)),
            why if why.auth_challenge().is_some() => refused(has_key),
            ServiceError::TransportSend(error) => Self::of(&*error.error, has_key, host),
            why => Self::of(why, has_key, host),
        }
    }

    /// What is behind an error, however deep.
    fn of(why: &(dyn StdError + 'static), has_key: bool, host: &str) -> Self {
        let mut deepest = why.to_string();
        let mut next = Some(why);
        while let Some(error) = next {
            if error.is::<AuthRequiredError>() || error.is::<InsufficientScopeError>() {
                return refused(has_key);
            }
            if let Some(status) = error.downcast_ref::<HttpStatusError>() {
                return Self::Other(format!("{host} answered with error {}.", status.status));
            }
            let error = match error.downcast_ref::<StreamableHttpError<reqwest::Error>>() {
                Some(StreamableHttpError::Client(inside)) => inside,
                _ => error,
            };
            if let Some(error) = error.downcast_ref::<reqwest::Error>() {
                if error.is_timeout() {
                    return Self::Slow;
                }
                if error.is_connect() {
                    return Self::Unreachable(host.to_owned());
                }
            }
            // A program that ended before it read what rv wrote to it. One on
            // a website has a host.
            let broken = |error: &std::io::Error| error.kind() == ErrorKind::BrokenPipe;
            if host.is_empty() && error.downcast_ref().is_some_and(broken) {
                return Self::Stopped(None);
            }
            deepest = error.to_string();
            next = error.source();
        }
        // The library puts the number into its words for these.
        if ["401", "403"].iter().any(|number| deepest.contains(&format!("HTTP {number}"))) {
            return refused(has_key);
        }
        Self::Other(tidy(&deepest))
    }
}

const fn refused(has_key: bool) -> Trouble {
    if has_key { Trouble::KeyRefused } else { Trouble::SignIn }
}

/// One line, without what a terminal would act on.
pub(crate) fn tidy(text: &str) -> String {
    let mut out = String::new();
    let mut letters = text.trim().chars().peekable();
    while let Some(c) = letters.next() {
        match c {
            // A colour: ESC [ … letter.
            '\u{1b}' if letters.next_if_eq(&'[').is_some() => {
                while letters.next().is_some_and(|c| !c.is_ascii_alphabetic()) {}
            }
            c if c.is_whitespace() => {
                if !out.ends_with(' ') {
                    out.push(' ');
                }
            }
            c if c.is_control() => {}
            c => out.push(c),
        }
        if out.len() > 240 {
            out.push('…');
            break;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_reads_as_a_sentence() {
        let says = |trouble: Trouble| format!("tasks {trouble}");
        assert_eq!(says(Trouble::Slow), "tasks does not answer.");
        assert_eq!(
            says(Trouble::NotInstalled("npx".into())),
            "tasks needs npx, which is not on this computer."
        );
    }

    #[test]
    fn a_servers_words_are_one_plain_line() {
        assert_eq!(tidy("\u{1b}[31mError:\u{1b}[0m no\n\n  key\u{7} \n"), "Error: no key");
        let long = tidy(&"é".repeat(500));
        assert!(long.ends_with('…') && long.len() < 260);
    }
}
