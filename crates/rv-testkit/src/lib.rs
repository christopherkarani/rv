//! Loads the corpora and recordings in `fixtures` for tests.
//!
//! This crate panics on a bad file, which is what a test wants; nothing
//! outside `[dev-dependencies]` may depend on it.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

use std::path::{Path, PathBuf};

use rv_core::Host;
use serde::Deserialize;

fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("fixtures")
}

/// One command and the answer it wants.
#[derive(Debug, Clone, Deserialize)]
pub struct Row {
    /// Unique within its file.
    pub id: String,
    /// The shell text.
    pub command: String,
    /// The answer.
    pub expected: Expected,
}

/// What a corpus row wants. The rows were written for an engine that does not
/// look at places: a row may say `deny` where rv runs the command.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Expected {
    /// It stops.
    Deny,
    /// It runs.
    Allow,
    /// It stops, because it changes rv itself.
    SelfProtection,
    /// That engine could not tell. rv has no such answer; it runs the command
    /// and logs what it could not read, or stops one that is too long.
    Indeterminate,
}

/// One corpus file.
#[derive(Debug, Clone)]
pub struct Corpus {
    /// The file's name without `.json`.
    pub name: &'static str,
    /// Its rows.
    pub rows: Vec<Row>,
}

/// The corpora. They want only the packs that are always on.
pub const CORPORA: [&str; 4] =
    ["agent-parse-stress", "door-bypass", "false-positive-stress", "mcp-host-config"];

/// Loads one corpus by name.
///
/// # Panics
///
/// When there is no such corpus or its file does not parse.
#[must_use]
pub fn corpus(name: &str) -> Corpus {
    let name = CORPORA.into_iter().find(|known| *known == name).expect("a known corpus");
    Corpus { name, rows: json(&corpus_folder().join(format!("{name}.json"))) }
}

/// Loads every corpus.
#[must_use]
pub fn corpora() -> Vec<Corpus> {
    CORPORA.into_iter().map(corpus).collect()
}

fn corpus_folder() -> PathBuf {
    fixtures().join("corpus")
}

/// What agents type all day. rv must run every one.
#[must_use]
pub fn ordinary() -> Vec<String> {
    text(&fixtures().join("ordinary.txt"))
        .lines()
        .filter(|line| !line.starts_with('#') && !line.trim().is_empty())
        .map(|line| serde_json::from_str(line).unwrap_or_else(|e| panic!("{line}: {e}")))
        .collect()
}

/// One recorded exchange with a host: what it sends and what rv must answer.
#[derive(Debug, Clone)]
pub struct WireCase {
    /// `deny-git-reset-hard`.
    pub name: String,
    /// The bytes the host writes to the hook.
    pub input: Vec<u8>,
    /// Expected standard output, when recorded.
    pub stdout: Option<String>,
    /// Expected standard error, when recorded.
    pub stderr: Option<String>,
    /// Expected exit code, when recorded.
    pub exit: Option<i32>,
}

/// The recorded exchanges for one host.
#[must_use]
pub fn wire_cases(host: Host) -> Vec<WireCase> {
    let folder = fixtures().join("hooks").join(host.word());
    let Ok(entries) = std::fs::read_dir(&folder) else { return Vec::new() };
    let mut inputs: Vec<PathBuf> = entries
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|e| e == "json" || e == "txt"))
        .collect();
    inputs.sort();
    inputs
        .into_iter()
        .map(|input| {
            let beside = |kind: &str| std::fs::read_to_string(input.with_extension(kind)).ok();
            WireCase {
                name: input.file_stem().unwrap().to_string_lossy().into_owned(),
                input: std::fs::read(&input).unwrap(),
                stdout: beside("out"),
                stderr: beside("err"),
                exit: beside("exit").map(|code| code.trim().parse().unwrap()),
            }
        })
        .collect()
}

/// The recorded stop cards for one host, as the fixture file has them: blocks
/// that start with `== title` and give `exit`, `stdout` and `stderr`.
#[must_use]
pub fn stop_shapes(host: Host) -> String {
    text(&fixtures().join("stop-shape").join(format!("{host}.txt")))
}

/// The recorded cards for a command that would weaken rv, in the same form.
#[must_use]
pub fn self_protection(host: Host) -> String {
    text(&fixtures().join("self-protection").join(format!("{host}.txt")))
}

/// One folder of AWS's published signing vectors.
#[derive(Debug, Clone)]
pub struct SigningVector {
    /// The folder's name.
    pub name: String,
    /// `context.json`: example credentials, region, service and time.
    pub context: serde_json::Value,
    /// The request before signing.
    pub request: String,
    /// The canonical request.
    pub canonical: String,
    /// The string to sign.
    pub to_sign: String,
    /// The signature, in hex.
    pub signature: String,
    /// The request after signing.
    pub signed: String,
}

/// AWS's signing vectors.
#[must_use]
pub fn signing_vectors() -> Vec<SigningVector> {
    let mut folders: Vec<PathBuf> = std::fs::read_dir(fixtures().join("aws-sigv4"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.is_dir())
        .collect();
    folders.sort();
    folders
        .into_iter()
        .map(|folder| SigningVector {
            name: folder.file_name().unwrap().to_string_lossy().into_owned(),
            context: json(&folder.join("context.json")),
            request: text(&folder.join("request.txt")),
            canonical: text(&folder.join("header-canonical-request.txt")),
            to_sign: text(&folder.join("header-string-to-sign.txt")),
            signature: text(&folder.join("header-signature.txt")),
            signed: text(&folder.join("header-signed-request.txt")),
        })
        .collect()
}

fn text(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

fn json<T: serde::de::DeserializeOwned>(path: &Path) -> T {
    serde_json::from_str(&text(path)).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::*;

    #[test]
    fn no_corpus_is_forgotten() {
        let on_disk: BTreeSet<String> = std::fs::read_dir(corpus_folder())
            .unwrap()
            .map(|e| e.unwrap().path().file_stem().unwrap().to_string_lossy().into_owned())
            .collect();
        let named: BTreeSet<String> = CORPORA.map(str::to_owned).into();
        assert_eq!(on_disk, named);
    }

    #[test]
    fn rows_are_all_there() {
        let rows: usize = corpora().iter().map(|c| c.rows.len()).sum();
        assert!(rows >= 905, "{rows} corpus rows");
        assert!(ordinary().len() >= 649);
        assert!(signing_vectors().len() >= 20, "{}", signing_vectors().len());
    }

    #[test]
    fn every_host_has_wire_cases_and_stop_shapes() {
        for host in Host::ALL {
            assert!(!wire_cases(host).is_empty(), "{host}");
            assert!(!stop_shapes(host).is_empty(), "{host}");
            assert!(!self_protection(host).is_empty(), "{host}");
        }
    }
}
