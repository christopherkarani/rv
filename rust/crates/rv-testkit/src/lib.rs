//! Loads the Swift rv's corpora and fixtures for tests.
//!
//! Every file is read where the Swift tests keep it. Nothing is copied, so
//! both versions of rv are held to the same rows, and a row fixed for one is
//! fixed for the other. This crate panics on a bad file, which is what a test
//! wants; nothing outside `[dev-dependencies]` may depend on it.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::indexing_slicing)]

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

use rv_core::Host;
use serde::Deserialize;

/// The repository that holds both versions of rv.
#[must_use]
pub fn repository() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..").canonicalize().unwrap()
}

/// One command and the answer it wants.
#[derive(Debug, Clone, Deserialize)]
pub struct Row {
    /// Unique within its file.
    #[serde(default)]
    pub id: String,
    /// The shell text.
    pub command: Option<String>,
    /// The answer.
    pub expected: Option<Expected>,
}

/// What a corpus row wants. The rows were written for the Swift engine, which
/// does not look at places: a row may say `deny` where rv runs the command.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Expected {
    /// It stops.
    Deny,
    /// It runs.
    Allow,
    /// It stops, because it changes rv itself.
    SelfProtection,
    /// The engine could not tell. The Rust rv has no such answer; it runs the
    /// command and logs what it could not read, or stops one that is too long.
    Indeterminate,
}

/// One corpus file.
#[derive(Debug, Clone)]
pub struct Corpus {
    /// The file's name without `.json`.
    pub name: &'static str,
    /// The rows that hold a command and an expectation.
    pub rows: Vec<Row>,
}

/// The corpora that rv's own rows are in. They want only the packs that are
/// always on.
pub const CORPORA: [&str; 5] = [
    "agent-parse-stress",
    "door-bypass",
    "false-positive-stress",
    "mcp-host-config",
    "pin-overblock-stress",
];

/// Files next to them that only the Swift rv is held to.
#[cfg(test)]
const SWIFT_ONLY: [&str; 7] = [
    "all-packs-allow",
    "catalog-deny-stress",
    "deny",
    "lift_0_14",
    "near-miss",
    "quarantine",
    "skill-table",
];

/// Loads one corpus by name.
///
/// # Panics
///
/// When there is no such corpus or its file does not parse.
#[must_use]
pub fn corpus(name: &str) -> Corpus {
    #[derive(Deserialize)]
    struct File {
        cases: Vec<Row>,
    }
    let name = CORPORA.into_iter().find(|known| *known == name).expect("a known corpus");
    let path = corpus_folder().join(format!("{name}.json"));
    let mut rows = json::<File>(&path).cases;
    rows.retain(|row| row.command.is_some() && row.expected.is_some());
    Corpus { name, rows }
}

/// Loads every corpus.
#[must_use]
pub fn corpora() -> Vec<Corpus> {
    CORPORA.into_iter().map(corpus).collect()
}

fn corpus_folder() -> PathBuf {
    repository().join("Tests/RVEngineTests/Fixtures/corpus")
}

/// Ordinary commands that once were stopped by mistake. The Rust rv must run
/// every one that the Swift rv runs.
#[must_use]
pub fn false_stops() -> Vec<String> {
    let path = repository().join("Tests/RVServiceTests/Fixtures/false-stop/corpus.txt");
    text(&path)
        .lines()
        .filter(|line| !line.starts_with('#') && !line.trim().is_empty())
        .map(|line| serde_json::from_str(line).unwrap_or_else(|e| panic!("{line}: {e}")))
        .collect()
}

/// The false-stop commands the Swift rv still stops, as recorded in its
/// `baseline.tsv`.
#[must_use]
pub fn known_false_stops() -> BTreeSet<String> {
    let path = repository().join("Tests/RVServiceTests/Fixtures/false-stop/baseline.tsv");
    text(&path)
        .lines()
        .filter(|line| !line.starts_with('#'))
        .filter_map(|line| line.splitn(3, '\t').nth(2))
        .map(|command| serde_json::from_str(command).unwrap_or_else(|_| command.to_owned()))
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
    let folder = hook_folder().join(host.word());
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
pub fn stop_shapes(host: Host) -> Option<String> {
    let path = hook_folder().join("stop-shape").join(format!("{host}.txt"));
    std::fs::read_to_string(path).ok()
}

fn hook_folder() -> PathBuf {
    repository().join("Tests/RVHooksTests/Fixtures")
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

/// AWS's signing vectors, for the key-swap lane.
#[must_use]
pub fn signing_vectors() -> Vec<SigningVector> {
    let folder = repository().join("Tests/RVIsolationTests/Fixtures/aws-sigv4");
    let mut folders: Vec<PathBuf> = std::fs::read_dir(folder)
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
    use super::*;

    #[test]
    fn no_corpus_is_forgotten() {
        let on_disk: BTreeSet<String> = std::fs::read_dir(corpus_folder())
            .unwrap()
            .map(|e| e.unwrap().path().file_stem().unwrap().to_string_lossy().into_owned())
            .collect();
        let named: BTreeSet<String> =
            CORPORA.iter().chain(&SWIFT_ONLY).map(|name| (*name).to_owned()).collect();
        assert_eq!(on_disk, named);
    }

    #[test]
    fn rows_are_all_there() {
        let rows: usize = corpora().iter().map(|c| c.rows.len()).sum();
        assert!(rows >= 930, "{rows} corpus rows");
        assert!(false_stops().len() >= 600);
        assert!(signing_vectors().len() >= 20, "{}", signing_vectors().len());
    }

    #[test]
    fn every_host_has_wire_cases_and_stop_shapes() {
        for host in Host::ALL {
            assert!(!wire_cases(host).is_empty(), "{host}");
            assert!(stop_shapes(host).is_some(), "{host}");
        }
    }
}
