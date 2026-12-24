//! Keys the agent uses without ever holding them.
//!
//! The real value sits in a [`store`]. The agent's process gets a stand-in of
//! the same shape. When it calls the one API a key belongs to, the [`proxy`]
//! on the way out puts the real value in, and takes it out of whatever comes
//! back. Anywhere else the stand-in is worthless.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod authority;
pub mod proxy;
mod run;
pub mod scrub;
pub mod store;
mod swap;

use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

pub use run::{Session, session_environment};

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

/// How a key is used on the wire.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum KeyKind {
    /// Sent as it is, in a header, in Basic sign-in or in the address.
    #[default]
    Sent,
    /// An AWS secret key. It is never sent; it signs. The proxy checks the
    /// stand-in's signature shape and signs again with the real pair.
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
}

impl Loan {
    /// Lends a key under a fresh stand-in.
    ///
    /// The stand-in keeps the value's length and the part before its random
    /// tail (`sk_live_`, `ghp_`), so a program that checks a key's shape is
    /// content, and so that swapping never changes the length of a message.
    ///
    /// # Errors
    ///
    /// When the system has no random numbers to give, or the value is so
    /// short that a stand-in could be guessed or found by accident.
    pub fn new(key: Key, value: Value) -> rv_core::Result<Self> {
        let stand_in = stand_in(value.expose())?;
        Ok(Self { key, stand_in, value })
    }
}

/// The shortest value rv lends. Below this, scrubbing would hit ordinary text.
pub const SHORTEST_VALUE: usize = 12;

fn stand_in(value: &str) -> rv_core::Result<String> {
    const LETTERS: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
    let refuse = |why: &str| rv_core::Error::NotHere(why.to_owned());
    if value.len() < SHORTEST_VALUE || !value.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(refuse("This key is too short, or holds spaces, so rv cannot lend it safely."));
    }
    let kept = value
        .match_indices(['_', '-'])
        .map(|(at, _)| at + 1)
        .take_while(|at| *at <= 12 && value.len() - at >= SHORTEST_VALUE)
        .last()
        .unwrap_or(0);
    let mut random = vec![0_u8; value.len() - kept];
    getrandom::fill(&mut random).map_err(|_| refuse("This machine gave rv no random numbers."))?;
    let tail = random.iter().map(|b| {
        let index = usize::from(b % 32);
        char::from(LETTERS.get(index).copied().unwrap_or(b'a'))
    });
    Ok(value.chars().take(kept).chain(tail).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stand_in_looks_like_the_key_and_is_not_it() {
        for value in
            ["sk_live_51H8abcdefghijklmnop", "ghp_0123456789abcdefghij", "0123456789abcdef"]
        {
            let one = stand_in(value).unwrap();
            let two = stand_in(value).unwrap();
            assert_eq!(one.len(), value.len());
            assert_ne!(one, value);
            assert_ne!(one, two);
        }
        assert!(stand_in("sk_live_51H8abcdefghijklmnop").unwrap().starts_with("sk_live_"));
        assert!(stand_in("short").is_err());
    }

    #[test]
    fn a_value_does_not_print() {
        assert_eq!(format!("{:?}", Value::new("hunter2hunter2".into())), "Value(hidden)");
    }
}
