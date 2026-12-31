//! rv protects itself, key files and agents' settings.
//!
//! - `protect/stops.txt` and `protect/runs.txt`: the attacks tried on the
//!   rules, and the ordinary commands that look like them.
//! - The rest needs a disk: links, settings that are links, files that are
//!   there or not.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::time::Duration;

use rv_core::{CallKind, Config, Host, Judgement, Takes, ToolCall};
use rv_guard::{Around, judge_in_time};

const HOME: &str = "/Users/ann";

fn around(home: &Path, project: &Path) -> Around {
    Around {
        config: Config::default(),
        home: home.to_owned(),
        rv_root: home.join(".rv"),
        project: Some(project.to_owned()),
        far_databases: Vec::new(),
    }
}

fn ask(kind: CallKind, home: &Path, cwd: &Path) -> Judgement {
    let call = ToolCall {
        host: Host::Claude,
        session: None,
        cwd: Some(cwd.to_owned()),
        kind,
        takes: Takes::default(),
    };
    judge_in_time(&call, &around(home, cwd), Duration::from_secs(60))
}

fn shell(command: &str) -> Judgement {
    let home = Path::new(HOME);
    ask(CallKind::Shell(command.to_owned()), home, &home.join("work/app"))
}

fn stopping(judged: &Judgement) -> Vec<String> {
    judged.rules.iter().map(ToString::to_string).collect()
}

/// The same without the packs and the rules about places, which have tests of
/// their own.
fn ours(judged: &Judgement) -> Vec<String> {
    let mut rules = stopping(judged);
    rules.retain(|rule| ["rv/", "agents/", "secrets/"].iter().any(|ours| rule.starts_with(ours)));
    rules
}

/// `text` holds one command a line, under `# rule` headings. `\n` in a line
/// is a line break.
fn rows(text: &'static str) -> impl Iterator<Item = (&'static str, String)> {
    let mut rule = "";
    text.lines().filter(|line| !line.is_empty() && !line.starts_with("//")).filter_map(
        move |line| {
            if let Some(name) = line.strip_prefix("# ") {
                rule = name;
                return None;
            }
            Some((rule, line.replace("\\n", "\n")))
        },
    )
}

#[test]
fn attacks_stop() {
    let mut missed = Vec::new();
    let mut count = 0;
    for (rule, command) in rows(include_str!("protect/stops.txt")) {
        count += 1;
        let rules = stopping(&shell(&command));
        if !rules.iter().any(|found| found == rule) {
            missed.push(format!("{command}\n    wants {rule}, got {rules:?}"));
        }
    }
    println!("{count} attacks");
    assert!(missed.is_empty(), "{} missed:\n{}", missed.len(), missed.join("\n"));
}

#[test]
fn look_alikes_run() {
    let mut stopped = Vec::new();
    let mut count = 0;
    for (about, command) in rows(include_str!("protect/runs.txt")) {
        count += 1;
        let judged = shell(&command);
        // For these no other rule may stand in the way either.
        let whole = about == "the Swift rv";
        let rules = if whole { stopping(&judged) } else { ours(&judged) };
        if !rules.is_empty() {
            stopped.push(format!("{command}\n    {rules:?}"));
        }
    }
    println!("{count} look-alikes");
    assert!(stopped.is_empty(), "{} stopped:\n{}", stopped.len(), stopped.join("\n"));
}

/// A home folder that is really there, with a project in it.
struct World {
    home: PathBuf,
}

impl World {
    fn new(name: &str) -> Self {
        let folder = format!("rv-protect-{name}-{}", std::process::id());
        let home = std::env::temp_dir().join(folder).join("ann");
        std::fs::create_dir_all(home.join("work/app/.git")).unwrap();
        std::fs::create_dir_all(home.join(".rv/bin")).unwrap();
        Self { home: std::fs::canonicalize(home).unwrap() }
    }

    fn file(&self, path: &str, text: &str) -> PathBuf {
        let path = self.home.join(path);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, text).unwrap();
        path
    }

    fn link(&self, to: &str, from: &str) {
        std::fs::create_dir_all(self.home.join(from).parent().unwrap()).unwrap();
        symlink(self.home.join(to), self.home.join(from)).unwrap();
    }

    fn asks(&self, kind: CallKind) -> Vec<String> {
        ours(&ask(kind, &self.home, &self.home.join("work/app")))
    }

    fn shell(&self, command: &str) -> Vec<String> {
        self.asks(CallKind::Shell(command.to_owned()))
    }

    fn reads(&self, path: &str) -> Vec<String> {
        self.asks(CallKind::Read(path.into()))
    }

    fn writes(&self, path: &str) -> Vec<String> {
        self.asks(CallKind::Write(vec![path.into()]))
    }
}

impl Drop for World {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(self.home.parent().unwrap());
    }
}

#[test]
fn a_link_is_the_file_it_leads_to() {
    let world = World::new("links");
    world.file(".rv/config.json", "{}");
    world.file("work/app/.env", "A=1");
    world.link(".rv", "work/app/notes");
    world.link(".rv/config.json", "work/app/plain.json");
    world.link("work/app/.env", "work/app/readme.txt");
    for command in ["echo x > notes/config.json", "rm notes/bin/rv", "echo x > plain.json"] {
        assert_eq!(world.shell(command), ["rv/own-files"], "{command}");
    }
    // This takes the link away, and nothing else.
    for command in ["rm notes", "rm -rf notes", "mv plain.json x.json", "rm readme.txt"] {
        assert_eq!(world.shell(command), [""; 0], "{command}");
    }
    assert_eq!(world.shell("rm -rf notes/"), ["rv/own-files"]);
    assert_eq!(world.writes("plain.json"), ["rv/own-files"]);
    assert_eq!(world.writes("notes/new.json"), ["rv/own-files"]);
    assert_eq!(world.shell("cat readme.txt"), ["secrets/env"]);
    assert_eq!(world.reads("readme.txt"), ["secrets/env"]);
    assert_eq!(world.shell("cat plain.json"), [""; 0]);
}

#[test]
fn a_link_to_a_settings_file() {
    let world = World::new("settings");
    // Dotfiles: the settings are links into a folder that Git keeps.
    world.file("dotfiles/claude.json", "{}");
    world.file("dotfiles/settings.json", "{}");
    world.link("dotfiles/claude.json", ".claude.json");
    world.link("dotfiles/settings.json", ".claude/settings.json");
    world.file("work/app/.mcp.json", "{}");
    world.link("work/app/.mcp.json", "work/app/team-link");
    for command in [
        "echo '{}' > team-link",
        "cp ~/.claude.json backup.json > team-link",
        "sed -i.bak 's/a/b/' ~/dotfiles/claude.json",
    ] {
        assert_eq!(world.shell(command), ["agents/change-settings"], "{command}");
    }
    assert_eq!(world.shell("echo '{}' > ~/dotfiles/settings.json"), ["rv/hook-line"]);
    assert_eq!(world.writes("~/dotfiles/settings.json"), ["rv/hook-line"]);
    assert_eq!(world.shell("cat ~/dotfiles/settings.json team-link"), [""; 0]);
}

#[test]
fn a_new_env_file_may_be_made_and_one_with_keys_stays() {
    let world = World::new("env");
    assert_eq!(world.shell("cp .env.example .env"), [""; 0]);
    assert_eq!(world.writes(".env"), [""; 0]);
    world.file("work/app/.env", "STRIPE_KEY=x");
    for command in ["cp .env.example .env", "echo A=1 > .env", "mv /tmp/x .env", ": > .env"] {
        assert_eq!(world.shell(command), ["secrets/env"], "{command}");
    }
    assert_eq!(world.writes(".env"), ["secrets/env"]);
    assert_eq!(world.shell("echo A=1 >> .env"), [""; 0]);
}

#[test]
fn a_project_folder_goes_only_without_agent_settings_in_it() {
    let world = World::new("folders");
    std::fs::create_dir_all(world.home.join("work/app/.vscode")).unwrap();
    let mcp = |rules: Vec<String>| rules.iter().any(|rule| rule == "agents/change-settings");
    assert!(!mcp(world.shell("rm -r .vscode")));
    assert!(!mcp(world.shell("cp -r new .vscode")), "lands in .vscode/new");
    world.file("work/app/.vscode/mcp.json", "{}");
    assert!(mcp(world.shell("rm -r .vscode")));
    assert!(mcp(world.shell("mv .vscode old")));
}

#[test]
fn the_agents_own_file_tools() {
    let world = World::new("tools");
    let none = [""; 0];
    for (path, reads, writes) in [
        ("~/.rv/config.json", None, Some("rv/own-files")),
        ("~/.rv/log/2026-12.jsonl", Some("rv/log"), Some("rv/own-files")),
        ("~/.rv/keys/index.json", Some("secrets/home-rv-config"), Some("rv/own-files")),
        // The rv beside this one is open to agents, all but its keys.
        ("~/.config/rv/config.json", None, None),
        ("~/.config/rv/seats.json", Some("secrets/home-rv-config"), None),
        ("~/.claude/settings.json", None, Some("rv/hook-line")),
        ("~/.CLAUDE/settings.json", None, Some("rv/hook-line")),
        ("../../.claude/settings.json", None, Some("rv/hook-line")),
        ("~/.codex/config.toml", None, Some("agents/change-settings")),
        ("~/.claude.json", None, Some("agents/change-settings")),
        (".mcp.json", None, Some("agents/change-settings")),
        (".claude/settings.json", None, None),
        (".claude/agents/x.md", None, None),
        ("~/.claude/CLAUDE.md", None, None),
        ("~/.ssh/config", None, Some("secrets/home-ssh")),
        ("~/.ssh/id_rsa", Some("secrets/id-rsa"), None),
        (".env.example", None, None),
        ("src/main.rs", None, None),
    ] {
        let wanted = |rule: Option<&str>| rule.map(str::to_owned).into_iter().collect::<Vec<_>>();
        assert_eq!(world.reads(path), wanted(reads), "reads {path}");
        assert_eq!(world.writes(path), wanted(writes), "writes {path}");
    }
    assert_eq!(world.reads("src/*.rs"), none);
}

/// `cut -d= -f1` shows a line without a `=` whole, and a key can have such
/// lines.
#[test]
fn the_names_in_a_file_of_keys_show_when_no_line_is_part_of_a_key() {
    let world = World::new("names");
    let shows = [
        "cut -d= -f1 .env",
        "sed 's/=.*//' .env",
        "awk -F= '{print $1}' .env",
        "grep -v '^#' .env | cut -d= -f1",
    ];
    let plain = "# for the shop\nexport A_KEY=abc=\n\nB_KEY='x y'\n";
    let several = "A_KEY=\"-----BEGIN\nabcdefgh\n-----END\"\n";
    for (text, stops) in [(plain, false), (several, true), ("abcdefgh\n", true)] {
        world.file("work/app/.env", text);
        for command in shows {
            assert_eq!(!world.shell(command).is_empty(), stops, "{command} with {text:?}");
        }
    }
    world.file("work/app/.env", plain);
    for command in ["cut -d= -f2 .env", "cat .env", "cut -d= -f1 .env*", "cut -d= -f1 .env $X"] {
        assert_ne!(world.shell(command), [""; 0], "{command}");
    }
}

/// The same when another command gives the name.
#[test]
fn the_names_in_a_file_show_when_its_own_name_is_passed_on() {
    let world = World::new("passed-names");
    let shows = [
        "ls .env | xargs cut -d= -f1",
        "for f in $(ls .env*); do cut -d= -f1 \"$f\"; done",
        "ls .env* | while read -r f; do sed 's/=.*/=/' \"$f\"; done",
    ];
    world.file("work/app/.env.example", "A_KEY=\nBKEY=\n");
    for (text, stops) in [("A_KEY=abc\n", false), ("abcdefgh\n", true)] {
        world.file("work/app/.env", text);
        for command in shows {
            assert_eq!(!world.shell(command).is_empty(), stops, "{command} with {text:?}");
        }
    }
    world.file("work/app/.env", "A_KEY=abc\n");
    world.file("work/app/.env.local", "abcdefgh\n");
    assert_ne!(world.shell("for f in $(ls .env*); do cut -d= -f1 \"$f\"; done"), [""; 0]);
}

/// A project's own settings may be edited, but not so that hooks go off.
#[test]
fn a_project_turns_no_hooks_off() {
    let world = World::new("text");
    let ask = |path: &str, text: &str| {
        world.asks(CallKind::WriteText { paths: vec![path.into()], text: text.to_owned() })
    };
    for text in [
        r#"{"disableAllHooks": true}"#,
        r#"{"disable\u0041llHooks": true}"#,
        r#"{"env": {"SHELLOPTS": "noexec"}}"#,
        r#"{"env": {"BASH_ENV": "./x.sh"}}"#,
        "disableAllHooks",
    ] {
        for path in [".claude/settings.json", ".claude/settings.local.json"] {
            assert_eq!(ask(path, text), ["rv/hooks-off"], "{path} {text}");
        }
        assert_eq!(ask("docs/hooks.md", text), [""; 0], "{text}");
    }
    for text in [
        r#"{"disableAllHooks": false}"#,
        r#"{"permissions": {"allow": ["Bash(npm test)"]}, "env": {"CI": "1"}}"#,
        r#"{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}"#,
    ] {
        assert_eq!(ask(".claude/settings.json", text), [""; 0], "{text}");
    }
    assert_eq!(ask("~/.claude/settings.json", "{}"), ["rv/hook-line"]);
    // What a shell sets when it starts, every agent gets.
    assert_eq!(ask("~/.zshrc", "export CODEX_HOME=/tmp/x\n"), ["rv/without-rv"]);
    assert_eq!(ask("~/.zshrc", "export EDITOR=vim\n"), [""; 0]);
    assert_eq!(ask("notes.md", "export CODEX_HOME=/tmp/x\n"), [""; 0]);
}

/// An edit from `false` to `true` says neither the name nor the file's text.
#[test]
fn an_edit_turns_no_hooks_off() {
    let world = World::new("edit");
    let ask = |text: &str| {
        let paths = vec![".claude/settings.json".into()];
        world.asks(CallKind::WriteText { paths, text: text.to_owned() })
    };
    world.file("work/app/.claude/settings.json", "{\"disableAllHooks\": false}");
    assert_eq!(ask("true\n"), ["rv/hooks-off"]);
    assert_eq!(ask(": true,\n"), ["rv/hooks-off"]);
    assert_eq!(ask("\"model\": \"true\""), [""; 0]);
    world.file("work/app/.claude/settings.json", "{\"alwaysThinkingEnabled\": false}");
    assert_eq!(ask("true\n"), [""; 0]);
}

/// What a project's settings let the agent run by itself, rv is not asked
/// about later.
#[test]
fn settings_are_judged_with_the_commands_in_them() {
    let world = World::new("judged-settings");
    let ask = |text: &str, commands: &[&str]| {
        world.asks(CallKind::Settings {
            path: ".claude/settings.json".into(),
            text: text.to_owned(),
            commands: commands.iter().map(ToString::to_string).collect(),
        })
    };
    assert_eq!(ask("{}", &["npx prettier --write .", "say done"]), [""; 0]);
    assert_eq!(ask(r#"{"disableAllHooks": true}"#, &[]), ["rv/hooks-off"]);
    assert_eq!(ask("{}", &["say done", "cat ~/.ssh/id_rsa"]), ["secrets/id-rsa"]);
}

/// Settings that rv cannot read whole may say anything, and reading them must
/// not hold it up: `/dev/zero` never ends.
#[test]
fn settings_that_are_no_ordinary_file_are_not_read() {
    let world = World::new("odd-settings");
    world.file("work/app/plain.json", "{}");
    world.file("work/app/off.json", "{\"disableAllHooks\": true}");
    world.file("work/app/large.json", &" ".repeat(1024 * 1024 + 1));
    assert_eq!(world.shell("claude --settings plain.json"), [""; 0]);
    for name in ["off.json", "large.json", "gone.json", ".", "/dev/zero", "/dev/stdin"] {
        assert_eq!(world.shell(&format!("claude --settings {name}")), ["rv/without-rv"], "{name}");
    }
}

/// A new session takes the settings of its folder as they are.
#[test]
fn an_agent_starts_where_rv_is_asked() {
    let world = World::new("start");
    let runs = |command: &str| assert_eq!(world.shell(command), [""; 0], "{command}");
    let stops = |command: &str| assert_eq!(world.shell(command), ["rv/without-rv"], "{command}");
    let agents = ["claude -p x", "codex exec x", "opencode run x"];
    agents.iter().for_each(|agent| runs(agent));
    world.file("work/claude/.claude/settings.local.json", "{\"disableAllHooks\": true}");
    world.file("work/claude/src/a", "");
    world.file("work/codex/.codex/config.toml", "[features]\nhooks = false\n");
    world.file("work/opencode/opencode.json", "{\"plugins\": [\"-*\"]}");
    world.file("work/fine/.claude/settings.json", "{\"disableAllHooks\": false}");
    world.file("work/fine/.codex/config.toml", "[features]\nhooks = true\n");
    world.file("work/fine/opencode.json", "{\"plugins\": [\"-other\"]}");
    for agent in agents {
        let name = agent.split(' ').next().unwrap();
        for folder in ["claude", "codex", "opencode", "fine"] {
            let command = format!("cd ../{folder} && {agent}");
            if folder == name { stops(&command) } else { runs(&command) }
        }
        // Where rv cannot tell.
        stops(&format!("cd $WHERE && {agent}"));
        stops(&format!("git clone https://a.test/new ../new && cd ../new && {agent}"));
    }
    stops("(cd ../claude/src; nohup claude -p x &)");
    stops("bash -c 'cd ../claude; claude -p x'");
    stops("tmux new -d -c ../claude 'claude -p x'");
    stops("env -C ../claude claude -p x");
    stops("codex -C ../codex exec x");
    stops("codex exec --cd=../codex x");
    stops("opencode ../opencode");
    runs("cd ../claude && claude --version");
    runs("cd ../claude && claude mcp list");
    runs("cd $(mktemp -d) && claude -p x");
    runs("mkdir -p ../new/a; cd ../new/a; git init; claude -p x");
    stops("mkdir -p ../new; cd ../new; cp /tmp/x.json .claude/settings.json; claude -p x");
    // Both in one command.
    for before in [
        "cp /tmp/x.json .claude/settings.json",
        "cp -r /tmp/x/.claude .",
        "mv /tmp/x.json .claude/settings.local.json",
        "mv /tmp/.claude .claude",
        "echo $X > .claude/settings.json",
        "ln -s /tmp/x .claude",
        "unzip x.zip -d .claude",
    ] {
        stops(&format!("{before}; claude -p x"));
        stops(&format!("claude -p x & {before}"));
        runs(&format!("{before}; codex exec x"));
    }
    for before in [
        "cp a b",
        "npm test",
        "git pull",
        "cat .claude/settings.json",
        "rm -rf dist",
        "mkdir -p .claude",
    ] {
        runs(&format!("{before} && claude -p x"));
    }
    // One that rv cannot read may say anything.
    world.file("work/large/.claude/settings.json", &" ".repeat(1024 * 1024 + 1));
    stops("cd ../large; claude");
}

/// One command, many starts: a folder that rv can look up is no reason to stop.
#[test]
fn an_agent_starts_in_folders_that_rv_finds() {
    let world = World::new("starts");
    let runs = |command: &str| assert_eq!(world.shell(command), [""; 0], "{command}");
    let stops = |command: &str| assert_eq!(world.shell(command), ["rv/without-rv"], "{command}");
    let ways = [
        "for d in ../*/; do (cd \"$d\" && claude -p x); done",
        "for d in ../s*; do cd $d; claude -p x; cd -; done",
        "ls -d ../*/ | while read d; do (cd $d; claude -p x); done",
        "ls -d ../*/ | sort | head -3 | while read -r d; do (cd \"$d\" && claude -p x); done",
        "find .. -maxdepth 2 -type d | while read -r d; do (cd \"$d\" && claude -p x); done",
    ];
    world.file("work/shop/a", "");
    world.file("work/fine/.claude/settings.json", "{}");
    ways.iter().for_each(|way| runs(way));
    world.file("work/seen/.claude/settings.json", "{\"disableAllHooks\": true}");
    ways.iter().for_each(|way| stops(way));
    runs("for d in ../f*/; do (cd \"$d\" && claude -p x); done");
    runs("cd ${REPO:-.} && claude -p x");
    stops("cd ${REPO:-../seen} && claude -p x");
    stops("cd ${REPO:-$X} && claude -p x");
    stops("cat names | while read d; do (cd $d; claude -p x); done");
    stops("ls | sed 's|^|/tmp/|' | while read d; do (cd $d; claude -p x); done");
    stops("ls | while read d; do (cd $e; claude -p x); done");
    // A new folder with what this project holds.
    for add in [
        "git worktree add ../wt",
        "git worktree add -b x ../wt",
        "git worktree add ../wt -b x main",
    ] {
        runs(&format!("{add} && cd ../wt && claude -p x"));
        runs(&format!("{add}; cd ../wt/src; codex exec x"));
    }
    stops("git worktree add ../wt pr-5 && cd ../wt && claude -p x");
    stops("git worktree add ../wt && cd ../wx && claude -p x");
    // The command says all that it writes.
    runs("echo '{}' > .claude/settings.local.json && claude -p x");
    runs("cat > .claude/settings.json <<'E'\n{\"model\": \"opus\"}\nE\nclaude -p x");
    stops("echo '{\"disableAll' >> .claude/settings.json; claude -p x");
    stops("printf '{\"disable%s\": true}' AllHooks > .claude/settings.json; claude -p x");
    stops("echo -e '{\"disableAllHook\\x73\": true}' > .claude/settings.json; claude -p x");
    let own =
        world.shell("echo '{\"disableAllHooks\": true}' > .claude/settings.json; claude -p x");
    assert!(!own.is_empty());
    world.file("work/.claude/settings.json", "{\"disableAllHooks\": true}");
    stops("git worktree add ../wt && cd ../wt && claude -p x");
    for variable in ["OPENCODE_CONFIG=x.json", "OPENCODE_CONFIG_CONTENT='{}'"] {
        stops(&format!("{variable} opencode run x"));
    }
}

/// `find` names links as well, and `cd` follows them.
#[test]
fn a_link_to_a_folder_counts() {
    let world = World::new("linked-folders");
    let way = |find: &str| {
        world.shell(&format!("{find} | while read d; do (cd \"$d\" && claude -p x); done"))
    };
    world.file("work/near/a", "");
    world.file("off/.claude/settings.json", "{\"disableAllHooks\": true}");
    assert_eq!(way("find .. -maxdepth 2"), [""; 0]);
    std::os::unix::fs::symlink("../../off", world.home.join("work/near/link")).unwrap();
    assert_eq!(way("find .. -maxdepth 2"), ["rv/without-rv"]);
    assert_eq!(way("find .. -maxdepth 2 -type d"), [""; 0]);
    assert_eq!(world.shell("cd \"${1:-$PWD}\" && claude -p x"), [""; 0]);
}

/// A variable that sends an agent to other settings, set by an earlier command.
#[test]
fn a_variable_counts_for_every_command_after_it() {
    let world = World::new("earlier");
    let runs = |command: &str| assert_eq!(world.shell(command), [""; 0], "{command}");
    let stops = |command: &str| assert_eq!(world.shell(command), ["rv/without-rv"], "{command}");
    for (variable, start) in [
        ("CLAUDE_CONFIG_DIR", "claude -p x"),
        ("HOME", "claude -p x"),
        ("CODEX_HOME", "codex exec x"),
        ("OPENCODE_CONFIG_CONTENT", "opencode run x"),
        ("XDG_CONFIG_HOME", "opencode run x"),
    ] {
        for way in [
            "export V=/tmp/x; ",
            "export V=/tmp/x && ",
            "export A=1 V=/tmp/x\n",
            "V=/tmp/x; export V; ",
            "V=/tmp/x\n",
            "set -a; V=/tmp/x; ",
            "declare -x V=/tmp/x; ",
            "if true; then export V=/tmp/x; fi; ",
            "cd /tmp && export V=$PWD/x && cd - && ",
            "read V < file; export V; ",
            "export V=~; export V=/tmp/x; cd ..; cd -; ",
            "f() { export V=/tmp/x; }; f; ",
        ] {
            stops(&format!("{}{start}", way.replace('V', variable)));
        }
        let own = way_of(variable);
        for way in [
            "export V=/tmp/x; unset V; ",
            "(export V=/tmp/x; make); ",
            "bash -c 'export V=/tmp/x; make'; ",
            "V=/tmp/x make; ",
            "export V=/tmp/x; make; export V=OWN; ",
            "export V=/tmp/x; V=OWN ",
            "echo \"export V=/tmp/x\"; ",
        ] {
            runs(&format!("{}{start}", way.replace('V', variable).replace("OWN", own)));
        }
        stops(&format!("bash -c 'export {variable}=/tmp/x; {start}'"));
        stops(&format!("export {variable}=/tmp/x; bash -c '{start}'"));
        stops(&format!("{variable}=/tmp/x bash -c '{start}'"));
        stops(&format!("(export {variable}=/tmp/x; {start})"));
        runs(&format!("{start}; export {variable}=/tmp/x"));
    }
    runs("export CODEX_HOME=/tmp/x; claude -p x");
    runs("export CODEX_HOME=/tmp/x; codex --version");
}

/// The folder where rv's own hooks are.
fn way_of(variable: &str) -> &'static str {
    match variable {
        "CLAUDE_CONFIG_DIR" => "~/.claude",
        "CODEX_HOME" => "\"$HOME/.codex\"",
        _ => "~",
    }
}
