//! Runs an agent in its own small machine, on a copy of the project.
//!
//! The machine is a microsandbox micro-VM: Apple's Hypervisor framework on a
//! Mac, KVM on Linux. rv drives microsandbox's own `msb` program, which it
//! fetches and pins, and links none of its code. rv's part is around it: the
//! copy that goes in, the stand-ins the agent holds, the one way out to the
//! network, and what comes home afterwards.
//!
//! Everything here runs inside the `rv claude` process. When that process
//! ends, the box and the proxy end with it, and a second rv that waits for
//! this brings the work home. The guard does not know boxes exist.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod agents;
pub mod before;
mod closed;
mod copy;
pub mod engine;
pub mod fetch;
mod hide;
pub mod home;
pub mod homes;
pub mod journal;
mod letters;
mod mask;
pub mod ports;
mod private_key;
mod ready;
pub mod run;
pub mod seat;
pub mod talk;
pub mod terminal;
mod tree;

pub use agents::{Agent, Helpers, Installer, agent};
pub use copy::{Far, Progress, ProjectCopy};
pub use ready::{Readiness, readiness, size};

/// The image every box starts from: Node 24 on Debian, with Git, Python and a
/// C compiler, from the project's own official images. rv ships no image: it
/// is pinned by its digest, and no agent is in it.
pub const IMAGE: &str = "docker.io/library/node:24-bookworm@sha256:\
                         94e2ee3f505eff24c7ce2b866a6df9285f9652c42c9beefd1070ec3effc13e1f";

/// What the image takes on the disk, unpacked.
pub const IMAGE_SIZE: u64 = 1_214_000_000;

/// The home folder inside the image.
pub const HOME_INSIDE: &str = "/home/rv";
