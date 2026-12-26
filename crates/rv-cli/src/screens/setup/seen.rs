//! What setup has offered before. A second setup asks only about what is new,
//! so a no stays a no until something changes.

use std::path::PathBuf;

use rv_core::Paths;
use serde::{Deserialize, Serialize};

#[derive(Debug, Default, Serialize, Deserialize)]
pub(super) struct Seen {
    #[serde(default)]
    servers: Vec<String>,
    #[serde(default)]
    keys: Vec<String>,
}

/// What it is about.
#[derive(Debug, Clone, Copy)]
pub(super) enum Of {
    Servers,
    Keys,
}

impl Seen {
    /// What a file that cannot be read held: nothing, so everything is new.
    pub(super) fn read(paths: &Paths) -> Self {
        let text = std::fs::read_to_string(file(paths)).unwrap_or_default();
        serde_json::from_str(&text).unwrap_or_default()
    }

    pub(super) fn has(&self, of: Of, id: &str) -> bool {
        self.list(of).iter().any(|one| one == id)
    }

    pub(super) fn add(&mut self, of: Of, ids: impl IntoIterator<Item = String>) {
        let list = match of {
            Of::Servers => &mut self.servers,
            Of::Keys => &mut self.keys,
        };
        for id in ids {
            if !list.contains(&id) {
                list.push(id);
            }
        }
    }

    /// Writes it down. A setup that cannot asks again next time, which is
    /// all that is lost.
    pub(super) fn write(&self, paths: &Paths) {
        if let Ok(text) = serde_json::to_string_pretty(self) {
            let _ = std::fs::write(file(paths), text + "\n");
        }
    }

    fn list(&self, of: Of) -> &[String] {
        match of {
            Of::Servers => &self.servers,
            Of::Keys => &self.keys,
        }
    }
}

fn file(paths: &Paths) -> PathBuf {
    paths.root().join("setup.json")
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    #[test]
    fn what_was_offered_is_not_new_again() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv2"), home.path());
        std::fs::create_dir_all(paths.root()).unwrap();
        let mut seen = Seen::read(&paths);
        assert!(!seen.has(Of::Servers, "linear"));
        seen.add(Of::Servers, ["linear".to_owned(), "linear".to_owned()]);
        seen.write(&paths);
        let seen = Seen::read(&paths);
        assert!(seen.has(Of::Servers, "linear") && !seen.has(Of::Keys, "linear"));
        std::fs::write(file(&paths), "{").unwrap();
        assert!(!Seen::read(&paths).has(Of::Servers, "linear"));
    }
}
