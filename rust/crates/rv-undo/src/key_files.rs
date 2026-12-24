//! Files that hold keys. rv keeps a copy of one only when a command deletes
//! it, because then nothing else holds what was in it. One that is only
//! changed is left out of the copy, and the copy says so.

use std::path::Path;

const NAMES: [&str; 11] = [
    ".env",
    ".npmrc",
    ".pypirc",
    ".netrc",
    ".git-credentials",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "credentials",
    ".credentials.json",
    "oauth_creds.json",
];

/// Folders and files, by the end of their path from any home folder.
const BELOW_HOME: [&[&str]; 13] = [
    &[".ssh"],
    &[".aws"],
    &[".gcp"],
    &[".config", "gcloud"],
    &[".kube", "config"],
    &[".docker", "config.json"],
    &[".azure"],
    &[".gnupg"],
    &["Library", "Keychains"],
    &[".local", "share", "keyrings"],
    &[".password-store"],
    &[".config", "gh"],
    &[".rv2", "keys"],
];

/// Whether a file is one that holds keys. The names are those of the Swift
/// rv's `SecretPathCatalog`.
pub(crate) fn is_key_file(path: &Path) -> bool {
    let parts: Vec<String> =
        path.components().map(|c| c.as_os_str().to_string_lossy().to_lowercase()).collect();
    let Some(name) = parts.last() else { return false };
    let folder = parts.iter().rev().nth(1).map_or("", String::as_str);
    let is_example =
        ["example", "sample", "template", "dist"].iter().any(|end| name.ends_with(end));
    NAMES.contains(&name.as_str())
        || (name.starts_with(".env.") && !is_example)
        // `~/.codex/auth.json`, `~/.pi/agent/auth.json`.
        || (name == "auth.json" && (folder.starts_with('.') || folder == "agent" || folder == "opencode"))
        || BELOW_HOME.iter().any(|end| {
            parts.windows(end.len()).any(|part| {
                part.iter().zip(*end).all(|(have, want)| have.eq_ignore_ascii_case(want))
            })
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn key_files_are_known_by_name_and_place() {
        for path in [
            "/p/.env",
            "/p/app/.env.local",
            "/h/.ssh/config",
            "/h/.AWS/credentials",
            "/h/.kube/config",
            "/h/.codex/auth.json",
            "/h/.pi/agent/auth.json",
            "/h/.config/gh/hosts.yml",
        ] {
            assert!(is_key_file(Path::new(path)), "{path}");
        }
        for path in
            ["/p/.env.example", "/p/env", "/p/src/auth.json", "/p/config.json", "/p/.environment"]
        {
            assert!(!is_key_file(Path::new(path)), "{path}");
        }
    }
}
