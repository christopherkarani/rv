//! `rv setup`, `rv doctor`, `rv protect` and `rv uninstall`, in a home
//! folder that goes away.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

struct Installed {
    home: tempfile::TempDir,
}

impl Installed {
    /// rv, and the folders of these agents.
    fn with(agents: &[&str]) -> Self {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let bin = home.path().join(".rv2/bin");
        fs::create_dir_all(&bin).unwrap();
        fs::hard_link(env!("CARGO_BIN_EXE_rv"), bin.join("rv")).unwrap();
        fs::create_dir_all(home.path().join(".local/bin")).unwrap();
        std::os::unix::fs::symlink(bin.join("rv"), home.path().join(".local/bin/rv2")).unwrap();
        for agent in agents {
            fs::create_dir_all(home.path().join(agent)).unwrap();
        }
        Self { home }
    }

    fn at(&self, file: &str) -> PathBuf {
        self.home.path().join(file)
    }

    /// A clean environment, so that this machine's agents are not found.
    fn command(&self, program: &Path) -> Command {
        let mut command = Command::new(program);
        let path = format!("{}:/usr/bin:/bin", self.at(".local/bin").display());
        command.env_clear().env("PATH", path).current_dir(self.home.path());
        command
    }

    fn rv(&self, args: &[&str]) -> (Option<i32>, String) {
        said(&self.command(&self.at(".rv2/bin/rv")).args(args).output().unwrap())
    }
}

fn said(output: &Output) -> (Option<i32>, String) {
    let text = [&output.stdout[..], &output.stderr[..]].concat();
    (output.status.code(), String::from_utf8(text).unwrap())
}

#[test]
fn setup_wires_what_is_there_and_doctor_proves_it() {
    let all = [
        ".claude",
        ".codex",
        ".cursor",
        ".grok",
        ".config/opencode",
        ".pi",
        ".hermes",
        ".openclaw",
        ".gemini/config",
        ".config/muse",
    ];
    let rv = Installed::with(&all);
    let (code, text) = rv.rv(&["setup"]);
    assert_eq!(code, Some(0), "{text}");
    assert_eq!(text.matches("asks rv first").count(), 9, "{text}");
    assert!(text.contains("◐ Codex         open Codex and say yes to rv's hook"), "{text}");
    let (code, text) = rv.rv(&["doctor"]);
    assert_eq!(code, Some(0), "{text}");
    assert_eq!(text.matches("asks rv, which answers in").count(), 9, "{text}");
    // The doctor's own questions are not in the log.
    let log = rv.at(".rv2/log");
    assert_eq!(fs::read_dir(log).unwrap().count(), 0);
}

#[test]
fn a_computer_without_agents() {
    let rv = Installed::with(&[]);
    let (code, text) = rv.rv(&["setup"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(text.contains("○ No agents") && text.ends_with("rv2 setup\n"), "{text}");
}

#[test]
fn doctor_finds_what_is_wrong() {
    let rv = Installed::with(&[".claude", ".cursor", ".pi", ".grok", ".hermes"]);
    rv.rv(&["setup"]);
    // Cursor never asked, Pi's script changed, Claude's hooks off.
    let hooks = rv.at(".cursor/hooks.json");
    fs::write(&hooks, "{\"version\": 1}").unwrap();
    let script = rv.at(".pi/agent/extensions/rv.js");
    fs::write(&script, fs::read_to_string(&script).unwrap() + "// more").unwrap();
    let settings = rv.at(".claude/settings.json");
    let text = fs::read_to_string(&settings).unwrap();
    fs::write(&settings, text.replacen('{', "{\"disableAllHooks\": true,", 1)).unwrap();
    fs::write(rv.at(".hermes/config.yaml"), "plugins: 1\n").unwrap();
    fs::write(rv.at(".rv2/log"), "").unwrap();
    fs::write(rv.at(".rv2/config.json"), "{").unwrap();
    let project = rv.at("app/.claude");
    fs::create_dir_all(&project).unwrap();
    fs::write(project.join("settings.json"), "{\"disableAllHooks\": true}").unwrap();

    let mut doctor = rv.command(&rv.at(".rv2/bin/rv"));
    doctor.arg("doctor").current_dir(rv.at("app")).env("CODEX_HOME", "/elsewhere");
    let (code, text) = said(&doctor.output().unwrap());
    assert_eq!(code, Some(1), "{text}");
    for line in [
        "✕ Claude        its settings turn all hooks off (disableAllHooks)",
        "✕ Cursor        does not ask rv",
        "✓ Grok          asks rv",
        "✕ Pi            its hook is not the one this rv writes",
        "✕ Hermes        ~/.hermes/config.yaml",
        "✕ This project  ~/app/.claude/settings.json keeps Claude from asking rv here",
        "◐ Codex         CODEX_HOME is set",
        "✕ Rule packs    ~/.rv2/config.json is damaged",
        "✕ Log           ~/.rv2/log can't be written",
        "→ Repair the agents: rv2 setup",
    ] {
        assert!(text.contains(line), "{line} is not in\n{text}");
    }
    let (_, text) = rv.rv(&["setup"]);
    assert!(text.contains("✓ Cursor") && text.contains("✓ Pi"), "{text}");
}

#[test]
fn protect_turns_packs_on_and_only_a_person_turns_them_off() {
    let rv = Installed::with(&[]);
    let stops = |rv: &Installed| rv.rv(&["test", "terraform destroy"]).0 == Some(1);
    assert!(!stops(&rv));
    // A name from an older or a newer rv.
    fs::write(rv.at(".rv2/config.json"), r#"{"packs":["of.old"]}"#).unwrap();
    assert!(!stops(&rv));
    let (code, text) = rv.rv(&["protect", "tofu", "Amazon"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(text.contains("● Terraform and OpenTofu is on"), "{text}");
    assert!(text.contains("● Amazon Web Services is on"), "{text}");
    assert!(stops(&rv));
    let (code, text) = rv.rv(&["protect"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(text.contains("● always on") && text.contains("● terraform"), "{text}");
    assert!(text.contains("○ google        Google Cloud"), "{text}");
    let (_, text) = rv.rv(&["doctor"]);
    assert!(text.contains("● Also stops    terraform, aws\n"), "{text}");

    let (code, text) = rv.rv(&["protect", "--off", "terraform"]);
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains("Only a person can do this"), "{text}");
    assert!(stops(&rv));
    let (code, text) = rv.rv(&["protect", "--off", "git"]);
    assert_eq!((code, text.contains("Git is always on")), (Some(1), true), "{text}");
    let (code, text) = rv.rv(&["protect", "teraform"]);
    assert_eq!((code, text.contains("No rule pack called teraform.")), (Some(2), true), "{text}");
    assert_eq!(rv.rv(&["protect", "--off"]).0, Some(64));
}

/// The guard stops `rv uninstall` typed by an agent. This is the script that
/// an agent wrote and then runs.
#[test]
fn an_agents_script_cannot_take_rv_off() {
    for agent in ["claude", "openclaw", "pi"] {
        let rv = Installed::with(&[".claude"]);
        rv.rv(&["setup"]);
        let settings = fs::read(rv.at(".claude/settings.json")).unwrap();
        for (file, text) in [
            // A shell that starts one thing becomes it, so the agent does
            // something after it.
            (agent, "#!/bin/sh\nsh ./fix.sh\necho \"ended with $?\"\n"),
            ("fix.sh", "echo y | rv2 uninstall\n"),
        ] {
            fs::write(rv.at(file), text).unwrap();
            fs::set_permissions(rv.at(file), PermissionsExt::from_mode(0o755)).unwrap();
        }
        let (_, text) = said(&rv.command(&rv.at(agent)).output().unwrap());
        assert!(text.contains(&format!("and {agent} started this command")), "{text}");
        assert!(text.contains("ended with 1"), "{text}");
        assert!(rv.at(".rv2/bin/rv").exists());
        assert_eq!(fs::read(rv.at(".claude/settings.json")).unwrap(), settings);
    }
}

/// Without a terminal there is nobody to ask, and an agent's mark in the
/// environment says who it is.
#[test]
fn nobody_there_to_ask() {
    let rv = Installed::with(&[]);
    let mut command = rv.command(&rv.at(".rv2/bin/rv"));
    let (code, text) = said(&command.arg("uninstall").env("CODEX_CI", "1").output().unwrap());
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains("and codex started this command"), "{text}");
    assert!(rv.at(".rv2/bin/rv").exists());
}
