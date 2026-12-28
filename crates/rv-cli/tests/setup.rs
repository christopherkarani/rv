//! `rv setup`, `rv doctor`, `rv protect` and `rv uninstall`, in a home
//! folder that goes away.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

#[allow(dead_code, unreachable_pub)]
#[path = "common/terminal.rs"]
mod terminal;

use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use terminal::Terminal;

struct Installed {
    home: tempfile::TempDir,
}

impl Installed {
    /// rv, and the folders of these agents.
    fn with(agents: &[&str]) -> Self {
        let home = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
        let bin = home.path().join(".rv/bin");
        fs::create_dir_all(&bin).unwrap();
        fs::hard_link(env!("CARGO_BIN_EXE_rv"), bin.join("rv")).unwrap();
        fs::create_dir_all(home.path().join(".local/bin")).unwrap();
        std::os::unix::fs::symlink(bin.join("rv"), home.path().join(".local/bin/rv")).unwrap();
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
        said(&self.command(&self.at(".rv/bin/rv")).args(args).output().unwrap())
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
    // Nine agents are too many to say "all nine": they are named.
    let guarded = "Claude, Cursor, Grok, OpenCode, Pi, Hermes, OpenClaw, Antigravity and Muse";
    assert!(text.contains(&format!("✓ Guarded         {guarded} ask rv first")), "{text}");
    // Every label stands in one column, however long an agent's name.
    assert!(text.contains("◐ Codex           open Codex, type /hooks and say yes to rv"), "{text}");
    assert!(text.contains("✓ Test stop       stopped before it ran"), "{text}");
    assert!(text.contains("\n✓ Ready           rv guards 9 agents"), "{text}");
    let (code, text) = rv.rv(&["doctor"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(
        text.contains("    Codex waits for your yes\n    Open Codex, type /hooks and"),
        "{text}"
    );
    assert_eq!(text.matches("(answers in ").count(), 9, "{text}");
    // The doctor's own questions are not in the log.
    let log = rv.at(".rv/log");
    assert_eq!(fs::read_dir(log).unwrap().count(), 0);
}

/// Codex keeps its yes and no by the place of a hook. When one before rv's
/// goes, rv's can get the place of one that was switched off.
#[test]
fn a_hook_switched_off_in_codex_says_what_to_do() {
    let rv = Installed::with(&[".codex"]);
    let place = format!("{}:pre_tool_use:0:0", rv.at(".codex/hooks.json").display());
    let settings = format!("[hooks.state.\"{place}\"]\nenabled = false\n");
    fs::write(rv.at(".codex/config.toml"), settings).unwrap();
    let what = "Open Codex, type /hooks and switch it on";
    let (code, text) = rv.rv(&["setup"]);
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains(what), "{text}");
    let (_, text) = rv.rv(&["doctor"]);
    assert!(text.contains(what) && !text.contains("Repair the agents"), "{text}");
}

/// Some agents set no mark, and a script can take one away: the processes
/// above still tell. An agent gets the list, and nothing comes in.
#[test]
fn an_agent_without_its_mark_cannot_say_yes_for_a_person() {
    let rv = Installed::with(&[".claude"]);
    let servers =
        r#"{"mcpServers": {"notes": {"type": "http", "url": "https://example.invalid/mcp"}}}"#;
    fs::write(rv.at(".claude.json"), servers).unwrap();
    let key = ["51H8abcd", "efGHIJKL", "mnop"].concat();
    let tavily = ["tvly-", &key, &key].concat();
    let start =
        format!("export ACME_API_KEY={key}\nexport TAVILY_API_KEY={tavily}\nalias l='ls -la'\n");
    fs::write(rv.at(".zshrc"), &start).unwrap();
    // A pretend agent, by its name only.
    let agent = rv.at("tools/grok");
    fs::create_dir_all(agent.parent().unwrap()).unwrap();
    fs::write(&agent, "#!/bin/bash\n\"$1\" setup --yes\necho done\n").unwrap();
    let mut command = rv.command(Path::new("/bin/bash"));
    command.arg(&agent).arg(rv.at(".rv/bin/rv")).env("HOME", rv.home.path());
    let (code, text) = said(&command.output().unwrap());
    assert_eq!(code, Some(0), "{text}");
    assert!(text.contains("◉ notes") && text.contains("◉ TAVILY_API_KEY     Tavily"), "{text}");
    assert!(text.contains("Only a person can bring servers and keys in."), "{text}");
    // rv would not know where to send it, so it is not offered.
    assert!(!text.contains("ACME_API_KEY"), "{text}");
    assert!(text.contains("✓ Guarded         Claude asks rv first"), "{text}");
    assert!(text.contains("✓ Ready           rv guards 1 agent  ["), "{text}");
    assert_eq!(fs::read_to_string(rv.at(".zshrc")).unwrap(), start);
    assert_eq!(fs::read_to_string(rv.at(".claude.json")).unwrap(), servers);
    assert!(!rv.at(".rv/setup.json").exists());
}

#[test]
fn a_computer_without_agents() {
    let rv = Installed::with(&[]);
    let (code, text) = rv.rv(&["setup"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(
        text.contains("○ There is no agent on this computer") && text.ends_with("rv setup\n"),
        "{text}"
    );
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
    fs::write(rv.at(".rv/log"), "").unwrap();
    fs::write(rv.at(".rv/config.json"), "{").unwrap();
    let project = rv.at("app/.claude");
    fs::create_dir_all(&project).unwrap();
    fs::write(project.join("settings.json"), "{\"disableAllHooks\": true}").unwrap();

    let mut doctor = rv.command(&rv.at(".rv/bin/rv"));
    doctor.arg("doctor").current_dir(rv.at("app")).env("CODEX_HOME", "/elsewhere");
    let (code, text) = said(&doctor.output().unwrap());
    assert_eq!(code, Some(1), "{text}");
    for line in [
        "✕ Seven things don't work",
        "Claude is not guarded\n    Its settings turn all hooks off (disableAllHooks).",
        "Cursor is not guarded\n    Its settings do not name rv.",
        "Pi is not guarded\n    Its hook is not the one this rv writes.",
        "Hermes is not guarded\n    ~/.hermes/config.yaml",
        "This project keeps Claude from asking rv\n    Take disableAllHooks out of ~/app/",
        "The tools you turned on are off\n    ~/.rv/config.json is damaged.",
        "rv can't write its log\n    ~/.rv/log can't be written",
        "Codex reads its settings from elsewhere\n    CODEX_HOME is set",
        "Working: Grok (answers in ",
        "> Repair the agents: rv setup",
    ] {
        assert!(text.contains(line), "{line} is not in\n{text}");
    }
    let (_, text) = rv.rv(&["setup"]);
    let guarded = text.lines().find(|line| line.starts_with("✓ Guarded")).unwrap_or_default();
    assert!(guarded.contains("Cursor") && guarded.contains("Pi"), "{text}");
}

/// A project that was cloned can bring this along.
#[test]
fn a_project_that_turns_hooks_off_is_not_called_guarded() {
    let rv = Installed::with(&[".claude", ".config/opencode", ".pi"]);
    rv.rv(&["setup"]);
    let in_project = |words: &[&str]| {
        let mut command = rv.command(&rv.at(".rv/bin/rv"));
        said(&command.args(words).current_dir(rv.at("app/src")).output().unwrap()).1
    };
    fs::create_dir_all(rv.at("app/src")).unwrap();
    fs::create_dir_all(rv.at("app/.claude")).unwrap();
    let guarded = in_project(&[]);
    assert!(
        guarded.contains("Claude · OpenCode · Pi") && !guarded.contains("not guarded"),
        "{guarded}"
    );
    assert!(!in_project(&["log"]).contains("disableAllHooks"));

    fs::write(rv.at("app/.claude/settings.local.json"), "{\"disableAllHooks\": true}").unwrap();
    let place = "Take disableAllHooks out of ~/app/.claude/settings.local.json.";
    let text = in_project(&[]);
    for line in ["Guarding", "not Claude in this folder", "Claude is not guarded", place] {
        assert!(text.contains(line), "{line} is not in\n{text}");
    }
    fs::write(rv.at("app/opencode.json"), "{\"plugins\": [\"-*\"]}").unwrap();
    fs::create_dir_all(rv.at("app/src/.codex")).unwrap();
    fs::write(rv.at("app/src/.codex/config.toml"), "features = { hooks = false }").unwrap();
    for screen in ["log", "doctor"] {
        let text = in_project(&[screen]);
        for line in [
            "This project keeps Claude from asking rv",
            place,
            "This project keeps OpenCode from asking rv",
            "Take -* out of ~/app/opencode.json.",
            "This project keeps Codex from asking rv",
            "Take hooks = false out of ~/app/src/.codex/config.toml.",
        ] {
            assert!(text.contains(line), "{line} is not in\n{text}");
        }
    }
    let text = in_project(&[]);
    assert!(text.contains("Pi  not Claude and OpenCode in this folder"), "{text}");
}

#[test]
fn an_agent_that_reads_other_settings_is_not_called_guarded() {
    let rv = Installed::with(&[".claude", ".pi"]);
    let (_, text) = rv.rv(&["log"]);
    assert!(text.contains("rv setup"), "{text}");
    rv.rv(&["setup"]);
    let (_, text) = rv.rv(&["log"]);
    assert!(!text.contains("rv setup") && text.contains("See who is guarded: rv"), "{text}");
    let with = |folder: PathBuf| {
        let mut command = rv.command(&rv.at(".rv/bin/rv"));
        said(&command.env("CLAUDE_CONFIG_DIR", folder).output().unwrap()).1
    };
    std::os::unix::fs::symlink(rv.at(".claude"), rv.at("same")).unwrap();
    for same in [".claude", "same"] {
        assert!(with(rv.at(same)).contains("Claude · Pi"), "{same}");
    }
    let text = with(rv.at("work"));
    for line in ["Claude is not guarded", "CLAUDE_CONFIG_DIR is set"] {
        assert!(text.contains(line), "{line} is not in\n{text}");
    }
    assert!(!text.contains("Claude · Pi"), "{text}");
}

/// Agents, and nobody typed `rv setup` yet. A project can still have rv in its
/// own settings.
#[test]
fn doctor_before_setup() {
    let rv = Installed::with(&[".claude", ".cursor", ".pi"]);
    let (code, text) = rv.rv(&["doctor"]);
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains("✕ One thing doesn't work"), "{text}");
    assert!(text.contains("rv guards no agent yet\n    Run rv setup"), "{text}");

    // The hook that setup writes, in a project's settings alone.
    rv.rv(&["setup"]);
    let hook = fs::read_to_string(rv.at(".claude/settings.json")).unwrap();
    for file in [".claude/settings.json", ".cursor/hooks.json", ".pi/agent/extensions/rv.js"] {
        fs::remove_file(rv.at(file)).unwrap();
    }
    let within = rv.at("app/src");
    fs::create_dir_all(&within).unwrap();
    fs::create_dir_all(rv.at("app/.claude")).unwrap();
    let asks = |word: &[&str]| {
        said(&rv.command(&rv.at(".rv/bin/rv")).args(word).current_dir(&within).output().unwrap())
    };
    for file in ["settings.json", "settings.local.json"] {
        let file = rv.at("app/.claude").join(file);
        fs::write(&file, &hook).unwrap();
        let (code, text) = asks(&["doctor"]);
        assert_eq!(code, Some(0), "{text}");
        assert!(text.contains("Working: Claude in this folder (answers in "), "{text}");
        assert!(text.contains("rv guards only this folder\n    Run rv setup"), "{text}");
        let (_, text) = asks(&[]);
        assert!(text.contains("Claude in this folder only  not Cursor and Pi"), "{text}");
        fs::remove_file(file).unwrap();
    }
    fs::write(rv.at("app/.claude/settings.json"), hook.replace("onFailure", "on")).unwrap();
    let (code, text) = asks(&["doctor"]);
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains("Claude is not guarded in this folder\n    Its hook in this"), "{text}");
}

#[test]
fn protect_turns_packs_on_and_only_a_person_turns_them_off() {
    let rv = Installed::with(&[]);
    let stops = |rv: &Installed| rv.rv(&["test", "terraform destroy"]).0 == Some(1);
    assert!(!stops(&rv));
    let (_, text) = rv.rv(&["test", "terraform destroy"]);
    assert!(text.contains("rv has rules for Terraform and OpenTofu that stop it."), "{text}");
    assert!(text.contains("> Turn them on: rv protect terraform"), "{text}");
    assert!(!rv.rv(&["test", "terraform plan"]).1.contains("They are off"));
    // A name from an older or a newer rv.
    fs::write(rv.at(".rv/config.json"), r#"{"packs":["of.old"]}"#).unwrap();
    assert!(!stops(&rv));
    let (code, text) = rv.rv(&["protect", "tofu", "Amazon"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(text.contains("✓ Terraform and OpenTofu are on"), "{text}");
    assert!(text.contains("✓ Amazon Web Services is on"), "{text}");
    assert!(stops(&rv));
    let (code, text) = rv.rv(&["protect"]);
    assert_eq!(code, Some(0), "{text}");
    assert!(
        text.contains("Always on   folders, Git work") && text.contains("● terraform"),
        "{text}"
    );
    assert!(text.contains("○ google       Google Cloud"), "{text}");
    let (_, text) = rv.rv(&["doctor"]);
    assert!(text.contains("Terraform and OpenTofu · Amazon Web Services"), "{text}");

    // Something damages the file: what was on stays on.
    fs::write(rv.at(".rv/config.json"), "{").unwrap();
    assert!(stops(&rv));
    let (_, text) = rv.rv(&["doctor"]);
    assert!(text.contains("The list of your tools is damaged"), "{text}");
    rv.rv(&["protect"]);
    assert!(!rv.rv(&["doctor"]).1.contains("is damaged"));
    fs::write(rv.at(".rv/config.json"), "{").unwrap();
    assert_eq!(rv.rv(&["analytics", "off"]).0, Some(0));
    assert!(stops(&rv) && !rv.rv(&["doctor"]).1.contains("is damaged"));

    let (code, text) = rv.rv(&["protect", "--off", "terraform"]);
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains("Only a person can turn protection off."), "{text}");
    assert!(stops(&rv));
    let (code, text) = rv.rv(&["protect", "terraform", "off"]);
    assert_eq!((code, text.contains("Only a person can")), (Some(1), true), "{text}");
    assert!(stops(&rv));
    let (code, text) = rv.rv(&["protect", "--off", "git"]);
    assert_eq!((code, text.contains("Git is always on")), (Some(1), true), "{text}");
    let (code, text) = rv.rv(&["protect", "teraform"]);
    assert_eq!((code, text.contains("rv has no rules for teraform.")), (Some(2), true), "{text}");
    assert_eq!(rv.rv(&["protect", "--off"]).0, Some(64));
    assert_eq!(rv.rv(&["protect", "off"]).0, Some(64));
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
            ("fix.sh", "echo y | rv uninstall\n"),
        ] {
            // `install` writes it, and not this process: a program that another
            // test starts at this moment would hold the open file, and Linux
            // starts no file that somebody still writes.
            fs::write(rv.at("text"), text).unwrap();
            let mut install = Command::new("install");
            install.args(["-m", "755"]).args([rv.at("text"), rv.at(file)]);
            assert!(install.status().unwrap().success());
        }
        let (_, text) = said(&rv.command(&rv.at(agent)).output().unwrap());
        assert!(text.contains(&format!("\"started_by\": \"{agent}\"")), "{text}");
        assert!(text.contains("ended with 1"), "{text}");
        assert!(rv.at(".rv/bin/rv").exists());
        assert_eq!(fs::read(rv.at(".claude/settings.json")).unwrap(), settings);
    }
}

/// Without a terminal there is nobody to ask, and an agent's mark in the
/// environment says who it is.
#[test]
fn nobody_there_to_ask() {
    let rv = Installed::with(&[]);
    let mut command = rv.command(&rv.at(".rv/bin/rv"));
    let (code, text) = said(&command.arg("uninstall").env("CODEX_CI", "1").output().unwrap());
    assert_eq!(code, Some(1), "{text}");
    assert!(text.contains("\"started_by\": \"codex\""), "{text}");
    assert!(rv.at(".rv/bin/rv").exists());
}

/// Without echo, but line by line, some terminals take rv for a question for a
/// password, and their cursor becomes a lock.
#[test]
fn the_terminal_is_quiet_while_rv_works_and_as_before_after_it() {
    const HIDE: &str = "\u{1b}[?25l";
    const SHOW: &str = "\u{1b}[?25h";
    let here = Installed::with(&[".claude"]);
    let open = |line: &str| {
        let mut script = here.command(Path::new("script"));
        script.env("HOME", here.home.path()).env("TERM", "xterm").env("NO_COLOR", "1");
        Terminal::open(script, line)
    };
    let modes = |shown: &str| {
        let is_on = |mode| shown.split([' ', '\n', ';']).any(|word| word == mode);
        (is_on("echo"), is_on("icanon"))
    };
    let during = "(sleep 0.5; echo during; stty -a </dev/tty; echo that) &";
    let (shown, _) = open(&format!("{during} rv setup; echo after; stty -a")).end();
    let (_, rest) = shown.split_once("during\n").unwrap();
    let (during, rest) = rest.split_once("that\n").unwrap();
    assert!(during.contains("-echo ") && during.contains("-icanon"), "{shown}");
    // Ctrl-Z does nothing, or the shell would be left without a cursor.
    assert!(during.contains("susp = <undef>"), "{shown}");
    let (rv, after) = rest.split_once("after\n").unwrap();
    assert!(shown.find(HIDE).is_some() && rv.contains(SHOW) && !after.contains(HIDE), "{shown}");
    assert_eq!(modes(after), (true, true), "{shown}");

    let mut stopped = open("trap : INT; rv setup; echo code $?; stty -a");
    stopped.wait_for("Looking for agents");
    stopped.input.write_all(&[3]).unwrap();
    let (shown, _) = stopped.end();
    let (rv, after) = shown.split_once("code 130\n").unwrap();
    assert!(rv.rfind(SHOW) > rv.rfind(HIDE), "{shown}");
    assert_eq!(modes(after), (true, true), "{shown}");
}
