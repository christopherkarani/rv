//! The ten agents.
//!
//! They ask the same few things under different names, so one reader knows
//! every name (`request`). What differs is how each one wants its answer
//! (`reply`).

mod reply;
mod request;

use std::path::Path;

use rv_core::{Host, Stop};

use crate::{Codec, Reply, Request};

/// One agent.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Agent(Host);

impl Agent {
    pub(crate) const fn of(host: Host) -> &'static Self {
        match host {
            Host::Claude => &Self(Host::Claude),
            Host::Codex => &Self(Host::Codex),
            Host::Cursor => &Self(Host::Cursor),
            Host::Grok => &Self(Host::Grok),
            Host::Opencode => &Self(Host::Opencode),
            Host::Pi => &Self(Host::Pi),
            Host::Hermes => &Self(Host::Hermes),
            Host::Openclaw => &Self(Host::Openclaw),
            Host::Antigravity => &Self(Host::Antigravity),
            Host::Muse => &Self(Host::Muse),
        }
    }
}

impl Codec for Agent {
    fn host(&self) -> Host {
        self.0
    }

    fn read(&self, input: &[u8]) -> Request {
        request::read(self.0, input)
    }

    fn run(&self) -> Reply {
        reply::run(self.0)
    }

    fn run_and_tell(&self, line: &str) -> Reply {
        reply::run_and_tell(self.0, line)
    }

    fn stop(&self, stop: &Stop, person: Option<&str>) -> Reply {
        reply::stop(self.0, stop, person)
    }

    fn keep_out(&self, stop: &Stop, file: &Path) -> Reply {
        reply::keep_out(stop, file)
    }
}
