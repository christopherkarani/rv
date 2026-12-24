//! Turns the Swift rv's pack files into Rust tables, so that a running rv
//! never opens, parses or trusts a pack file.
//!
//! For every pattern it also works out [`needs`]: words that any match must
//! contain. The guard looks for those first and compiles a pattern only when
//! they are all there, which is what makes a fresh process fast enough.

#![allow(clippy::unwrap_used, clippy::expect_used, clippy::panic, missing_docs)]

mod needs;

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use serde::Deserialize;

#[derive(Deserialize)]
struct Pack {
    id: String,
    name: String,
    keywords: Vec<String>,
    #[serde(default)]
    safe_patterns: Vec<Safe>,
    #[serde(default)]
    destructive_patterns: Vec<Rule>,
}

#[derive(Deserialize)]
struct Safe {
    pattern: String,
}

#[derive(Deserialize)]
struct Rule {
    name: String,
    pattern: String,
    severity: String,
    description: String,
    harm: Option<String>,
    safer_command: Option<String>,
    safer_note: Option<String>,
    who_acts: Option<String>,
}

/// A pattern that can never match. The Swift rv uses it for rule names that
/// its own code raises; `src/rules/` raises them here.
const NEVER: &str = "(?!)";

fn main() {
    let packs =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Sources/RVPacks/Resources/packs");
    println!("cargo::rerun-if-changed={}", packs.display());
    println!("cargo::rerun-if-changed=build");

    let mut files: Vec<PathBuf> = std::fs::read_dir(&packs)
        .unwrap_or_else(|e| panic!("no packs at {}: {e}", packs.display()))
        .map(|entry| entry.unwrap().path())
        .filter(|p| p.extension().is_some_and(|e| e == "json"))
        .filter(|p| p.file_name().is_some_and(|n| n != "index.json"))
        .collect();
    files.sort();

    let mut out = String::from("pub(crate) static PACKS: &[Pack] = &[\n");
    let mut count = 0;
    for file in files {
        let text = std::fs::read_to_string(&file).unwrap();
        let pack: Pack = serde_json::from_str(&text)
            .unwrap_or_else(|e| panic!("{} is not a pack: {e}", file.display()));
        write_pack(&mut out, &pack, &mut count);
    }
    out.push_str("];\n");
    writeln!(out, "pub(crate) const PATTERNS: usize = {count};").unwrap();
    let to = PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("packs.rs");
    std::fs::write(to, out).unwrap();
}

fn write_pack(out: &mut String, pack: &Pack, count: &mut usize) {
    writeln!(
        out,
        "Pack {{ id: {:?}, title: {:?}, keywords: &{:?}, safe: &[",
        pack.id, pack.name, pack.keywords
    )
    .unwrap();
    for safe in &pack.safe_patterns {
        writeln!(out, "{},", pattern(&safe.pattern, count)).unwrap();
    }
    out.push_str("], rules: &[\n");
    for rule in &pack.destructive_patterns {
        let severity = match rule.severity.as_str() {
            "critical" => "Critical",
            "high" => "High",
            "medium" => "Medium",
            "low" => "Low",
            other => panic!("{}:{} has severity {other}", pack.id, rule.name),
        };
        writeln!(
            out,
            "Rule {{ name: {:?}, severity: Severity::{severity}, harm: {:?}, \
             instead: {:?}, instead_note: {:?}, who_acts: {:?}, by_code: {}, pattern: {} }},",
            rule.name,
            rule.harm.as_deref().unwrap_or(&rule.description),
            rule.safer_command,
            rule.safer_note,
            rule.who_acts,
            rule.pattern == NEVER,
            pattern(&rule.pattern, count),
        )
        .unwrap();
    }
    out.push_str("] },\n");
}

fn pattern(text: &str, count: &mut usize) -> String {
    let needs: Vec<String> =
        needs::needs(text).into_iter().map(|any_of| format!("&{any_of:?}")).collect();
    let id = *count;
    *count += 1;
    format!(
        "Pattern {{ id: {id}, source: {text:?}, spans: {}, needs: &[{}] }}",
        names_a_separator(text),
        needs.join(", ")
    )
}

/// Whether the pattern names a command separator outside `[…]`: an escaped
/// `\|`, `\;`, `\&` or `\n`, or a bare `;`, `&` or newline. Only these run
/// on the whole text; the rest run on one command at a time.
fn names_a_separator(pattern: &str) -> bool {
    let mut class = 0_usize;
    let mut chars = pattern.chars();
    while let Some(c) = chars.next() {
        match c {
            '\\' => match chars.next() {
                Some('|' | ';' | '&' | 'n') if class == 0 => return true,
                Some(_) => {}
                None => return false,
            },
            '[' => class += 1,
            ']' if class > 0 => class -= 1,
            ';' | '&' | '\n' if class == 0 => return true,
            _ => {}
        }
    }
    false
}
