//! rv's entry in every app's list of MCP servers.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::fs;

use rv_core::{App, Paths};
use rv_hooks::wiring::Wired;
use rv_hooks::wiring::servers::{Theirs, check, install, is_here, of_project, remove, theirs};
use serde_json::{Value, json};

struct Home {
    folder: tempfile::TempDir,
    paths: Paths,
}

impl Home {
    fn new() -> Self {
        let folder = tempfile::tempdir().unwrap();
        let paths = Paths::at(folder.path().join(".rv"), folder.path());
        let home = Self { folder, paths };
        home.put(".rv/bin/rv", "");
        home
    }

    fn put(&self, file: &str, text: &str) {
        let file = self.folder.path().join(file);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, text).unwrap();
    }

    fn read(&self, file: &str) -> Option<String> {
        fs::read_to_string(self.folder.path().join(file)).ok()
    }

    fn named(&self, app: App, name: &str) -> Theirs {
        theirs(app, &self.paths).unwrap().into_iter().find(|one| one.name == name).unwrap()
    }
}

/// The file of each app, and where in it the servers are.
fn file(app: App) -> (&'static str, &'static str) {
    let support = |mac, linux| if cfg!(target_os = "macos") { mac } else { linux };
    match app {
        App::Claude => (".claude.json", "/mcpServers"),
        App::ClaudeDesktop => (
            support(
                "Library/Application Support/Claude/claude_desktop_config.json",
                ".config/Claude/claude_desktop_config.json",
            ),
            "/mcpServers",
        ),
        App::Codex => (".codex/config.toml", "/mcp_servers"),
        App::Cursor => (".cursor/mcp.json", "/mcpServers"),
        App::Opencode => (".config/opencode/opencode.json", "/mcp"),
        App::Antigravity => (".gemini/antigravity/mcp_config.json", "/mcpServers"),
        App::Gemini => (".gemini/settings.json", "/mcpServers"),
        App::Vscode => (
            support("Library/Application Support/Code/User/mcp.json", ".config/Code/User/mcp.json"),
            "/servers",
        ),
        App::Windsurf => (".codeium/windsurf/mcp_config.json", "/mcpServers"),
        App::Muse => (".config/muse/settings.json", "/mcpServers"),
    }
}

fn parsed(app: App, text: &str) -> Value {
    if app == App::Codex {
        return serde_json::to_value(text.parse::<toml::Table>().unwrap()).unwrap();
    }
    serde_json::from_str(text).unwrap()
}

#[test]
fn every_app_starts_rv_and_loses_nothing() {
    for app in App::ALL {
        let home = Home::new();
        let (file, under) = file(app);
        assert_eq!(
            home.folder.path().join(file).parent().unwrap() == home.folder.path(),
            app == App::Claude
        );
        let theirs = match app {
            App::Codex => {
                "model = \"x\" # mine\n\n[mcp_servers.tasks]\nurl = \"http://127.0.0.1:3000\"\n"
            }
            App::Opencode => {
                "{\n  // mine\n  \"mcp\": {\n    \"tasks\": {\"type\": \"remote\", \"url\": \"http://127.0.0.1:3000\"}\n  }\n}\n"
            }
            App::Vscode => {
                "{\n  \"servers\": {\n    \"tasks\": {\"url\": \"http://127.0.0.1:3000\"}\n  },\n  \"inputs\": []\n}\n"
            }
            _ => {
                "{\n  \"theme\": \"dark\",\n  \"mcpServers\": {\n    \"tasks\": {\"url\": \"http://127.0.0.1:3000\"}\n  }\n}\n"
            }
        };
        home.put(file, theirs);
        assert_eq!(check(app, &home.paths).unwrap(), Wired::No, "{app}");
        install(app, &home.paths, &[]).unwrap();
        let with = home.read(file).unwrap();
        assert_eq!(check(app, &home.paths).unwrap(), Wired::Yes, "{app}: {with}");
        assert!(with.contains("mine") == theirs.contains("mine"));
        let plain = with.replace("  // mine\n", "");
        let entry = parsed(app, &plain).pointer(&format!("{under}/rv")).unwrap().clone();
        let words =
            [entry["command"].clone(), entry["args"].clone()].map(|v| v.to_string()).join(" ");
        for word in [".rv/bin/rv", "\"mcp\"", "\"serve\"", &format!("\"{app}\"")] {
            assert!(words.contains(word), "{app}: {words}");
        }
        install(app, &home.paths, &[]).unwrap();
        assert_eq!(home.read(file).unwrap(), with, "{app}");
        remove(app, &home.paths, &[]).unwrap();
        assert_eq!(home.read(file).unwrap(), theirs, "{app}");
        assert_eq!(home.named(app, "tasks").entry["url"], "http://127.0.0.1:3000");
    }
}

#[test]
fn a_server_moves_to_rv_and_back() {
    for app in App::ALL {
        let home = Home::new();
        let (file, under) = file(app);
        let text = match app {
            App::Codex => "[mcp_servers.docs]\ncommand = \"npx\"\nargs = [\"docs\"]\nenv = { DOCS_KEY = \"k\" }\n".to_owned(),
            _ => json!({"other": 1, under.trim_start_matches('/'): {"docs": {
                "command": "npx", "args": ["docs"], "env": {"DOCS_KEY": "k"}
            }}}).to_string(),
        };
        home.put(file, &text);
        let docs = home.named(app, "docs");
        install(app, &home.paths, std::slice::from_ref(&docs)).unwrap();
        assert!(theirs(app, &home.paths).unwrap().is_empty(), "{app}");
        assert!(!home.read(file).unwrap().contains("DOCS_KEY"));
        assert_eq!(check(app, &home.paths).unwrap(), Wired::Yes);
        remove(app, &home.paths, std::slice::from_ref(&docs)).unwrap();
        assert_eq!(theirs(app, &home.paths).unwrap(), std::slice::from_ref(&docs), "{app}");
        assert_eq!(parsed(app, &home.read(file).unwrap()), parsed(app, &text), "{app}");
        // The person changed it since rv looked: it is not rv's to take.
        let old = Theirs { entry: json!({"command": "other"}), ..docs.clone() };
        install(app, &home.paths, std::slice::from_ref(&old)).unwrap();
        assert_eq!(theirs(app, &home.paths).unwrap(), std::slice::from_ref(&docs));
        remove(app, &home.paths, &[old]).unwrap();
        assert_eq!(theirs(app, &home.paths).unwrap(), [docs]);
    }
}

#[test]
fn a_file_that_rv_made_goes_with_rv() {
    let home = Home::new();
    for folder in [".cursor", ".codex", ".gemini/antigravity", ".gemini/config"] {
        fs::create_dir_all(home.folder.path().join(folder)).unwrap();
    }
    for (app, files) in [
        (App::Cursor, vec![".cursor/mcp.json"]),
        (App::Codex, vec![".codex/config.toml"]),
        (
            App::Antigravity,
            vec![".gemini/antigravity/mcp_config.json", ".gemini/config/mcp_config.json"],
        ),
    ] {
        install(app, &home.paths, &[]).unwrap();
        assert!(files.iter().all(|file| home.read(file).is_some()), "{app}");
        assert_eq!(check(app, &home.paths).unwrap(), Wired::Yes);
        remove(app, &home.paths, &[]).unwrap();
        assert!(files.iter().all(|file| home.read(file).is_none()), "{app}");
    }
}

#[test]
fn only_apps_that_are_here_get_it() {
    let home = Home::new();
    for app in [App::ClaudeDesktop, App::Gemini, App::Vscode, App::Windsurf] {
        assert!(!is_here(app, &home.paths));
        assert_eq!(check(app, &home.paths).unwrap(), Wired::NoAgent);
        install(app, &home.paths, &[]).unwrap();
        assert!(home.read(file(app).0).is_none(), "{app}");
    }
}

#[test]
fn another_rv_is_not_a_server() {
    let home = Home::new();
    home.put(
        ".cursor/mcp.json",
        r#"{"mcpServers": {"rv2": {"command": "/Users/ann/.rv2/bin/rv", "args": ["mcp", "serve", "cursor"]}, "rv": {"command": "/Users/ann/.local/bin/rv", "args": ["mcp", "serve", "--host", "cursor"]}}}"#,
    );
    assert!(theirs(App::Cursor, &home.paths).unwrap().is_empty());
    install(App::Cursor, &home.paths, &[]).unwrap();
    let text = home.read(".cursor/mcp.json").unwrap();
    assert!(!text.contains("--host") && !text.contains("rv2"), "{text}");
    // One from an rv that moved is put right.
    home.put(".cursor/mcp.json", &text.replace(".rv/bin/rv", "old/bin/rv"));
    assert!(matches!(check(App::Cursor, &home.paths).unwrap(), Wired::Broken(_)));
    install(App::Cursor, &home.paths, &[]).unwrap();
    assert_eq!(check(App::Cursor, &home.paths).unwrap(), Wired::Yes);
}

#[test]
fn a_broken_file_is_left_alone() {
    let home = Home::new();
    for (app, text) in [(App::Cursor, "{\"mcpServers\": {"), (App::Codex, "a = \n[x")] {
        home.put(file(app).0, text);
        for refused in [install(app, &home.paths, &[]), remove(app, &home.paths, &[])] {
            assert!(refused.unwrap_err().to_string().contains(file(app).0), "{app}");
        }
        assert!(check(app, &home.paths).is_err() && theirs(app, &home.paths).is_err());
        assert_eq!(home.read(file(app).0).unwrap(), text);
    }
}

#[test]
fn a_projects_own_file_is_read() {
    let home = Home::new();
    let project = home.paths.home().join("shop");
    assert!(of_project(&project).unwrap().is_empty());
    let entry = json!({"command": "npx", "args": ["-y", "acme-mcp"]});
    let rv = json!({"command": "/x/.rv/bin/rv", "args": ["mcp", "serve", "claude"]});
    let all = json!({"mcpServers": {"acme": entry, "rv": rv}});
    home.put("shop/.mcp.json", &all.to_string());
    let found = of_project(&project).unwrap();
    assert_eq!((found.len(), found[0].name.as_str(), &found[0].entry), (1, "acme", &entry));
    home.put("shop/.mcp.json", "{");
    assert!(of_project(&project).is_err());
}
