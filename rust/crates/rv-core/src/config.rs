//! `config.json`: which packs are on. Small, because rv has one posture.

use std::collections::BTreeSet;
use std::io::Write as _;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};

/// The packs that are on for everyone and cannot be turned off.
pub const ALWAYS_ON: [&str; 3] = ["core.filesystem", "core.git", "system.disk"];

/// What a person chose.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Config {
    /// Packs turned on with `rv protect`, besides [`ALWAYS_ON`].
    pub packs: BTreeSet<String>,
}

impl Config {
    /// Reads the file. A missing file is the default. A damaged file is also
    /// the default for the guard, which uses [`Config::load_or_default`]; a
    /// person's command reports it.
    ///
    /// # Errors
    ///
    /// When the file exists and cannot be read or parsed.
    pub fn load(path: &Path) -> Result<Self> {
        let bytes = match std::fs::read(path) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Self::default()),
            Err(e) => return Err(Error::file("Reading", path)(e)),
        };
        serde_json::from_slice(&bytes)
            .map_err(|e| Error::Damaged { path: path.to_path_buf(), why: e.to_string() })
    }

    /// The guard's way in: a damaged file never turns the guard off and never
    /// stops ordinary work. The three packs in [`ALWAYS_ON`] still apply.
    #[must_use]
    pub fn load_or_default(path: &Path) -> Self {
        Self::load(path).unwrap_or_default()
    }

    /// Writes the file next to itself and renames it into place, so a reader
    /// sees the old file or the new one.
    ///
    /// # Errors
    ///
    /// When the folder is not writable.
    pub fn save(&self, path: &Path) -> Result<()> {
        let temporary = path.with_extension("json.new");
        let mut text = serde_json::to_vec_pretty(self)
            .map_err(|e| Error::Damaged { path: path.to_path_buf(), why: e.to_string() })?;
        text.push(b'\n');
        let mut file =
            std::fs::File::create(&temporary).map_err(Error::file("Writing", &temporary))?;
        file.write_all(&text)
            .and_then(|()| file.sync_all())
            .map_err(Error::file("Writing", &temporary))?;
        std::fs::rename(&temporary, path).map_err(Error::file("Writing", path))
    }

    /// Whether a pack is on.
    #[must_use]
    pub fn has_pack(&self, id: &str) -> bool {
        ALWAYS_ON.contains(&id) || self.packs.contains(id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_damaged_file_keeps_the_core_packs_on() {
        let dir = std::env::temp_dir().join(format!("rv-config-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.json");
        std::fs::write(&path, b"{ not json").unwrap();
        assert!(Config::load(&path).is_err());
        let config = Config::load_or_default(&path);
        assert!(config.has_pack("core.git") && !config.has_pack("cloud.aws"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn saves_and_loads() {
        let dir = std::env::temp_dir().join(format!("rv-config-save-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.json");
        let config = Config { packs: ["cloud.aws".to_owned()].into() };
        config.save(&path).unwrap();
        assert_eq!(Config::load(&path).unwrap(), config);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
