//! Runs an agent in its own small machine, on a copy of the project.
//!
//! The machine is a microsandbox micro-VM: Apple's Hypervisor framework on a
//! Mac, KVM on Linux. rv drives microsandbox's own `msb` program, which it
//! ships and pins, and links none of its code. rv's part is around it: the
//! copy that goes in, the stand-ins the agent holds, the one way out to the
//! network, and what comes home afterwards.
//!
//! Everything here runs inside the `rv claude` process. When that process
//! ends, the box and the proxy end with it. The guard does not know boxes
//! exist.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

pub mod engine;
pub mod home;

use std::path::{Path, PathBuf};

use rv_core::{Host, Paths, Result};
use rv_keys::Loan;

/// The image every box starts from: Debian with Git, Node, Python and the
/// agents, built by `.github/workflows` in this repository and pinned by its
/// digest. The Swift rv uses the same one; `the_image_is_the_swift_one`
/// fails when that moves on.
pub const IMAGE: &str = "ghcr.io/christopherkarani/rv-agent@sha256:\
                         5b94139d6800cc37160fdfd8520917f01b31a58465c82b9d41f2f5eee17b6373";

/// The home folder inside the image.
pub const HOME_INSIDE: &str = "/home/rv";

/// The program `rv <word>` starts inside a box, or `None` for an agent the
/// image does not hold.
#[must_use]
pub const fn program(host: Host) -> Option<&'static str> {
    match host {
        Host::Claude => Some("claude"),
        Host::Codex => Some("codex"),
        Host::Opencode => Some("opencode"),
        Host::Pi => Some("pi"),
        Host::Antigravity => Some("agy"),
        Host::Cursor | Host::Grok | Host::Hermes | Host::Openclaw | Host::Muse => None,
    }
}

/// Whether this machine can run a box.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Readiness {
    /// It can.
    Ready,
    /// It cannot, and this sentence says why and what still works. rv then
    /// offers to run the agent with the guard alone, never silently.
    No(String),
}

/// Looks for the hypervisor (`kern.hv_support`, `/dev/kvm`) and for the `msb`
/// and `libkrunfw` files rv ships, and checks that these are the pinned ones.
#[must_use]
pub fn readiness(_paths: &Paths) -> Readiness {
    todo!("lane E")
}

/// The project as the box gets it.
///
/// Two clones are made at the start: `work`, which the box changes, and
/// `before`, which nobody does. Comparing the two later shows exactly what
/// the box did, and comparing `before` with the project shows what the
/// person did meanwhile. On APFS, Btrfs and XFS both are free.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProjectCopy {
    /// The real project.
    pub project: PathBuf,
    /// As it was when the box started.
    pub before: PathBuf,
    /// The box's own, mounted at `/work`.
    pub work: PathBuf,
}

impl ProjectCopy {
    /// Clones the project into `folder`. Sockets and devices are left out.
    /// Links are copied as links and never followed.
    ///
    /// # Errors
    ///
    /// When the project cannot be read or the disk is full.
    pub fn make(_project: &Path, _folder: &Path) -> Result<Self> {
        todo!("lane E")
    }

    /// Replaces the values in `.env`-style files of the copy with stand-ins,
    /// so that no real key enters the box in a file. Values whose site rv
    /// knows come back as loans; the others get a stand-in that works
    /// nowhere.
    ///
    /// # Errors
    ///
    /// When a file of the copy cannot be rewritten; the box then does not
    /// start.
    pub fn hide_keys(&self) -> Result<Vec<Loan>> {
        todo!("lane E")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_image_is_the_swift_one() {
        let swift = include_str!("../../../../Sources/RVIsolation/BoxAgentImage.swift");
        let digest = IMAGE.split_once('@').unwrap().1;
        assert!(swift.contains(digest), "the Swift rv moved to another image");
    }
}
