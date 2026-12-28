//! What rv term remembers from one look to the next: when that was, and which
//! jobs need no look any more. Without it, it only knows less.

use std::collections::HashSet;
use std::path::Path;

use jiff::Timestamp;
use serde::{Deserialize, Serialize};

use super::state::Term;

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub(super) struct Last {
    pub(super) looked: Option<Timestamp>,
    pub(super) seen: HashSet<String>,
}

impl Last {
    pub(super) fn load(path: &Path) -> Self {
        let text = std::fs::read(path).unwrap_or_default();
        serde_json::from_slice(&text).unwrap_or_default()
    }

    /// Of the jobs that are gone from the log, nothing stays.
    pub(super) fn of(term: &Term) -> Self {
        let known = term.world.jobs.iter().map(Term::seen_key);
        let seen = known.filter(|key| term.seen.contains(key)).collect();
        Self { looked: Some(term.world.now), seen }
    }

    pub(super) fn save(&self, path: &Path) {
        let new = path.with_extension("new");
        let text = serde_json::to_vec(self).unwrap_or_default();
        if std::fs::write(&new, text).is_ok() {
            let _ = std::fs::rename(&new, path);
        }
    }
}
