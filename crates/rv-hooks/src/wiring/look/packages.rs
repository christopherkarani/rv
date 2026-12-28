//! The Pi packages a person uses, by name, so that Pi in a box installs them
//! itself (Chris's yes, 28 December 2026).
//!
//! Only names that Pi fetches from npm or from a git host come in. A package
//! on the person's own disk stays out, and so does an address with a sign-in
//! in it. Pi installs what its settings name when it starts, inside the box.

use std::path::Path;

use rv_core::Result;
use serde_json::{Map, Value};

use super::super::boxed::{edit, set};
use super::{Values, at, take};

/// Where they stand in Pi's settings, and in what rv sends into a box.
pub(super) const PACKAGES: &str = "packages";
/// The most that come in.
const MOST: usize = 40;
/// What the object form may narrow, from Pi's manual.
const KINDS: [&str; 4] = ["extensions", "skills", "prompts", "themes"];

/// The packages in the person's own Pi settings that may go into a box.
pub(super) fn outside(all: &Value) -> Option<Value> {
    let named = all.get(PACKAGES)?.as_array()?;
    let fit: Vec<Value> = named.iter().filter_map(package).take(MOST).collect();
    (!fit.is_empty()).then_some(Value::Array(fit))
}

/// Gives Pi in the box those packages. Packages chosen in the box stay.
pub(super) fn inside(file: &Path, seen: &Values, last: &mut Values) -> Result<()> {
    let Some(wanted) = seen.get(PACKAGES).and_then(Value::as_array) else { return Ok(()) };
    let wanted: Vec<Value> = wanted.iter().filter_map(package).take(MOST).collect();
    if wanted.is_empty() {
        return Ok(());
    }
    edit(file, |now| {
        if let Some(value) = take(at(now, PACKAGES), PACKAGES, Some(Value::Array(wanted)), last) {
            set(now, &[PACKAGES], value);
        }
    })
}

/// One package as it may go in, or nothing.
fn package(entry: &Value) -> Option<Value> {
    match entry {
        Value::String(source) => is_source(source).then(|| entry.clone()),
        Value::Object(all) => {
            let source = all.get("source")?.as_str().filter(|source| is_source(source))?;
            let mut fit = Map::new();
            fit.insert("source".to_owned(), Value::String(source.to_owned()));
            for (name, value) in all {
                if name == "source" {
                    continue;
                }
                // A narrowing that can't come in would let the box load more
                // than the person does: the whole package stays out then.
                let kind = KINDS.iter().find(|kind| **kind == name)?;
                let patterns = value.as_array()?;
                if patterns.len() > MOST
                    || !patterns.iter().all(|p| p.as_str().is_some_and(is_pattern))
                {
                    return None;
                }
                fit.insert((*kind).to_owned(), value.clone());
            }
            Some(Value::Object(fit))
        }
        _ => None,
    }
}

/// A package that Pi fetches by name: from npm, or from a git host, with no
/// sign-in in the address.
fn is_source(source: &str) -> bool {
    if source.len() > 200 {
        return false;
    }
    if let Some(name) = source.strip_prefix("npm:") {
        let is_usual = |c: char| c.is_ascii_alphanumeric() || "@/._-~^=<>*+".contains(c);
        return !name.is_empty() && name.chars().all(is_usual);
    }
    let place = source.strip_prefix("git:").or_else(|| source.strip_prefix("https://"));
    let Some(place) = place else { return false };
    let is_usual = |c: char| c.is_ascii_alphanumeric() || "/._-@~".contains(c);
    let host = place.split('/').next().unwrap_or_default();
    // `git@github.com:me/x` and `me:secret@github.com` both have a sign-in.
    !host.is_empty()
        && !host.contains('@')
        && host.contains('.')
        && place.contains('/')
        && place.chars().all(is_usual)
}

/// A pattern of Pi's for the files of a package.
fn is_pattern(text: &str) -> bool {
    let is_usual = |c: char| c.is_ascii_alphanumeric() || "/._-*!?{},@".contains(c);
    !text.is_empty() && text.len() <= 200 && text.chars().all(is_usual) && !text.contains("..")
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn only_packages_fetched_by_name_go_in() {
        for source in [
            "npm:pi-xai-oauth",
            "npm:@example/pi-tools@1.0.0",
            "npm:@example/pi-tools@^1.2",
            "git:github.com/example/pi-tools@v1",
            "git:github.com/example/pi-tools",
            "https://github.com/example/pi-tools",
        ] {
            assert!(is_source(source), "{source}");
        }
        for source in [
            "./pi-tools",
            "../x",
            "/Users/me/pi-tools",
            "~/pi-tools",
            "pi-tools",
            "npm:",
            "npm:x y",
            "npm:$(id)",
            "git:git@github.com:example/pi-tools",
            "https://me:secret@github.com/example/pi-tools",
            "https://token@github.com/example/pi-tools",
            "https://github.com/example/pi-tools?token=x",
            "http://github.com/example/pi-tools",
            "git:localhost/x",
            "git:github.com",
        ] {
            assert!(!is_source(source), "{source}");
        }
    }

    #[test]
    fn a_narrowed_package_keeps_its_narrowing() {
        let narrowed = json!({"source": "npm:@example/pi-tools", "extensions": ["!**/loud.ts"],
                              "skills": []});
        assert_eq!(package(&narrowed), Some(narrowed.clone()));
        // Anything else in it, or a narrowing that can't come in, keeps the
        // whole package out.
        let more = json!({"source": "npm:x", "env": {"KEY": "secret"}});
        let odd = json!({"source": "npm:x", "extensions": ["../../outside.ts"]});
        let local = json!({"source": "./x"});
        for entry in [more, odd, local, json!(3), json!(null)] {
            assert_eq!(package(&entry), None, "{entry}");
        }
    }

    #[test]
    fn the_person_s_list_keeps_its_order() {
        let all = json!({"packages": ["./mine", "npm:a", {"source": "git:github.com/b/c"},
                                      "https://me:x@github.com/d/e", "npm:f"]});
        let fit = json!(["npm:a", {"source": "git:github.com/b/c"}, "npm:f"]);
        assert_eq!(outside(&all), Some(fit));
        assert_eq!(outside(&json!({"packages": ["./mine"]})), None);
        assert_eq!(outside(&json!({"packages": "npm:a"})), None);
    }
}
