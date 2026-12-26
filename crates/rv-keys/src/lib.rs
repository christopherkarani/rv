//! Keys the agent uses without ever holding them.
//!
//! The real value sits in a [`store`]. The agent's process gets a stand-in of
//! the same shape. When it calls the one API a key belongs to, the [`proxy`]
//! on the way out puts the real value in, and takes it out of whatever comes
//! back. Anywhere else the stand-in is worthless.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod ask;
mod authority;
mod follow;
pub mod index;
pub mod known;
pub mod proxy;
mod run;
pub mod scrub;
mod sealed;
mod sign;
mod stand_in;
pub mod store;
mod swap;
mod trust;

use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

pub use ask::{hidden, hidden_or_none};
pub use follow::{Lending, follow};
pub use run::{Session, session_environment};
pub use stand_in::SHORTEST_VALUE;

/// What rv remembers about a key. Never the value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Key {
    /// The environment variable programs read it from: `STRIPE_SECRET_KEY`.
    pub name: String,
    /// Where it may go. A key with no place to go cannot be used.
    pub sites: Vec<Site>,
    /// How it proves who is calling.
    #[serde(default)]
    pub kind: KeyKind,
    /// Which one it is, when projects have different keys under one name. The
    /// first has no such word.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub which: Option<String>,
}

impl Key {
    /// The first key by a name.
    #[must_use]
    pub fn new(name: &str, sites: Vec<Site>, kind: KeyKind) -> Self {
        Self { name: name.to_owned(), sites, kind, which: None }
    }

    /// What its value is filed under: its name, and which one it is.
    #[must_use]
    pub fn filed(&self) -> String {
        match &self.which {
            None => self.name.clone(),
            Some(which) => format!("{}@{which}", self.name),
        }
    }
}

/// One place a key may go.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Site {
    /// The exact host name: `api.stripe.com`. No wildcards.
    pub host: String,
    /// 443 unless the person said otherwise.
    #[serde(default = "https")]
    pub port: u16,
}

const fn https() -> u16 {
    443
}

impl Site {
    /// A site on the usual HTTPS port.
    #[must_use]
    pub fn new(host: &str) -> Self {
        Self { host: host.to_ascii_lowercase(), port: https() }
    }
}

impl std::fmt::Display for Site {
    /// `api.stripe.com`, with the port when it is not the usual one.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.port == https() {
            f.write_str(&self.host)
        } else {
            write!(f, "{}:{}", self.host, self.port)
        }
    }
}

/// How a key is used on the wire.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum KeyKind {
    /// Sent as it is, in a header, in Basic sign-in or in the address.
    #[default]
    Sent,
    /// An AWS key: the value is `key id:secret key`. The secret is never sent;
    /// it signs. The proxy checks what the stand-ins signed and signs it again
    /// with the real pair.
    AwsSigning,
}

/// A key's real value. Wiped from memory when dropped, never printed.
#[derive(Clone)]
pub struct Value(Zeroizing<String>);

impl Value {
    /// Wraps a value.
    #[must_use]
    pub fn new(value: String) -> Self {
        Self(Zeroizing::new(value))
    }

    /// The value, for the store and the swap only.
    #[must_use]
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Debug for Value {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Value(hidden)")
    }
}

/// A key lent to one run of one program.
#[derive(Debug, Clone)]
pub struct Loan {
    /// The key.
    pub key: Key,
    /// What the program sees.
    pub stand_in: String,
    /// What the API sees.
    pub value: Value,
    /// A person took it away while the program runs. The stand-in then goes
    /// out as it is, and opens nothing.
    pub is_taken: bool,
}

impl Loan {
    /// Lends a key under a fresh stand-in.
    ///
    /// The stand-in keeps the value's length and the words before its random
    /// tail (`sk_live_`, `ghp_`), so a program that checks a key's shape is
    /// content, and so that swapping never changes the length of a message.
    ///
    /// # Errors
    ///
    /// When the system has no random numbers to give, or the value is so
    /// short that a stand-in could be guessed or found by accident.
    pub fn new(key: Key, value: Value) -> rv_core::Result<Self> {
        let stand_in = stand_in::for_value(key.kind, value.expose())?;
        Ok(Self { key, stand_in, value, is_taken: false })
    }

    /// Every secret in the value beside what the program sees of it: one
    /// pair, or two for AWS, whose key id counts as a secret too.
    pub(crate) fn pairs(&self) -> Vec<(&str, &str)> {
        let whole = (self.value.expose(), self.stand_in.as_str());
        match self.key.kind {
            KeyKind::Sent => vec![whole],
            KeyKind::AwsSigning => match (whole.0.split_once(':'), whole.1.split_once(':')) {
                (Some(real), Some(shown)) => vec![(real.0, shown.0), (real.1, shown.1)],
                _ => vec![whole],
            },
        }
    }

    /// Whether the key may go to this host and port.
    pub(crate) fn belongs_to(&self, host: &str, port: u16) -> bool {
        self.key.sites.iter().any(|site| site.host == host && site.port == port)
    }
}

/// Keeps other programs of the same person from reading rv's memory, and the
/// system from writing it to a core file. Called before a value is there.
pub fn keep_memory_private() {
    #[cfg(target_os = "linux")]
    {
        use rustix::process::{DumpableBehavior, set_dumpable_behavior};
        let _ = set_dumpable_behavior(DumpableBehavior::NotDumpable);
    }
    // A Mac refuses debuggers for a signed program by itself.
    #[cfg(not(target_os = "linux"))]
    {
        use rustix::process::{Resource, Rlimit, getrlimit, setrlimit};
        let now = getrlimit(Resource::Core);
        let _ = setrlimit(Resource::Core, Rlimit { current: Some(0), maximum: now.maximum });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_value_does_not_print() {
        let value = "hunter2hunter2";
        let key = Key::new("K", Vec::new(), KeyKind::Sent);
        let loan = Loan::new(key, Value::new(value.into())).unwrap();
        assert_eq!(format!("{:?}", loan.value), "Value(hidden)");
        assert!(!format!("{loan:?}").contains(value));
    }

    /// No other program of the same person may look into rv while it holds a
    /// value, and no crash writes one down.
    #[test]
    #[cfg(target_os = "linux")]
    fn rvs_memory_is_its_own() {
        use rustix::process::{DumpableBehavior, dumpable_behavior};
        keep_memory_private();
        assert_eq!(dumpable_behavior().unwrap(), DumpableBehavior::NotDumpable);
    }
}
