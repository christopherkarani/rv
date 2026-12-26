//! The words every rv crate shares: what the agent asked for, what the guard
//! answered, where files live, and how rv fails.
//!
//! Nothing here does I/O except [`config::Config::load`] and
//! [`config::Config::save`]. No other rv crate is a dependency of this one.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod app;
pub mod call;
pub mod config;
pub mod error;
mod id;
pub mod paths;
pub mod redact;
pub mod verdict;

pub use app::App;
pub use call::{CallKind, Host, Takes, ToolCall};
pub use config::{Analytics, Config};
pub use error::{Error, Result};
pub use id::new_id;
pub use paths::Paths;
pub use verdict::{Deed, Judgement, RuleId, Stop, Unread, Verdict};

/// The longest command the guard reads. A longer one stops: otherwise a
/// command could be padded until the part that matters is never looked at.
pub const COMMAND_BYTE_CAP: usize = 65_536;
