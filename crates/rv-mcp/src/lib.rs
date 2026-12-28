//! One set of MCP servers for every agent on this computer.
//!
//! Each app gets one entry, which starts `rv mcp serve <app>`. That process
//! answers for all [`servers`]: what they offer comes from a copy on disk, so
//! the app starts at once, and a server's own program starts only when an
//! agent first uses it. It ends with the app's session. Nothing else runs.
//!
//! A server never sees a real key where rv can help it. A program gets
//! stand-ins, as under `rv run`. A server on the internet gets its header or
//! its sign-in from rv, and the agent sees neither.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

pub mod activity;
mod clean;
pub mod copied;
mod files;
mod for_box;
mod gateway;
mod inside;
pub mod known;
mod link;
pub mod names;
pub mod offer;
pub mod open;
mod reach;
mod relay;
mod renew;
pub mod servers;
mod sign_in;
mod trouble;
mod vault;
mod view;

pub use for_box::{ForBox, ROOM, Sorted};
pub use gateway::serve;
#[doc(hidden)]
pub use gateway::serve_over;
pub use inside::{Inside, NotHere, Runs, Waits};
pub use link::{Around, look};
pub use offer::{Catalog, Offer};
pub use reach::{InBoxes, Reach, in_boxes, reach};
pub use servers::{How, Server, Servers};
pub use sign_in::{NoSignIn, Stop, sign_in, sign_out};
pub use trouble::Trouble;
pub use vault::Vault;

/// What connections run on.
fn runtime() -> rv_core::Result<tokio::runtime::Runtime> {
    let started =
        tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build();
    started.map_err(|why| rv_core::Error::NotHere(format!("rv could not start: {why}.")))
}
