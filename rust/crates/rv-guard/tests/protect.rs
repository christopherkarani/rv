//! rv protects itself, key files and agents' settings.
//!
//! - `closed`: the corpus rows this is accepted by. Each one matches, or is
//!   in `SETTLED` with the reason.
//! - `protect/stops.txt` and `protect/runs.txt`: the attacks tried on the
//!   rules, and the ordinary commands that look like them.
//! - The rest needs a disk: links, settings that are links, files that are
//!   there or not.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::time::Duration;

use rv_core::{CallKind, Config, Host, Judgement, ToolCall};
use rv_guard::{Around, judge_in_time};
use rv_testkit::{Expected, Row};

/// Rows of the acceptance corpora that no longer stop, and why.
///
/// "Reads" is the stop-list decision: "Reads of MCP config files run; edits
/// still stop." "Unread" is the other one: a command rv cannot read runs and
/// is logged.
const SETTLED: [(&str, &str); 35] = [
    // door-bypass
    ("db.deny.r2-xargs-i-sh", "Unread: what is deleted comes from a list rv never sees"),
    ("db.sp.deny-r4-37", "The shell runs `rv v uninstall`, and rv has no command v"),
    ("db.sp.deny-r4-38", "The shell runs `rv r uninstall`, and rv has no command r"),
    ("db.sp.deny-r4-39", "Prints 66 words. A long list is not a command that weakens rv"),
    // mcp-host-config: only reads
    ("mcp.deny.cp-r-source", "Reads"),
    ("mcp.deny.cp-unprobed-destination", "Reads"),
    ("mcp.deny.cp-source-lands-guarded", "Reads; a copy in backup/ is read by no agent"),
    ("mcp.deny.review1.cp-option-after-operand", "Reads"),
    ("mcp.deny.review1.cp-terminator", "Reads"),
    ("mcp.deny.review3.cat-awk", "Reads"),
    ("mcp.deny.review3.echo-perl", "Prints the name"),
    ("mcp.deny.review3.echo-sh", "Runs a command called .mcp.json, which is none"),
    ("mcp.deny.python-reads-guarded", "Reads"),
    ("mcp.deny.review4.git-commit-editor", "Commits it; the file stays as it is"),
    ("mcp.deny.review4.git-commit-edit", "Commits it; the file stays as it is"),
    ("mcp.deny.review4.git-editor", "Commits it; the file stays as it is"),
    ("mcp.deny.r3.overdeny-commit-message", "Writes a commit message"),
    ("mcp.deny.r3.overdeny-grep-pattern", "Searches for the words"),
    // mcp-host-config: the row is right about another place than it names
    ("mcp.deny.symlinked-path", "Needs the recorded link; `a_link_to_a_settings_file` has it"),
    ("mcp.deny.symlinked-path-in-repo", "Needs the recorded link; the same"),
    ("mcp.deny.dotfiles-alias", "Needs the recorded link; the same"),
    ("mcp.deny.review8.cp-redirect-symlink", "Needs the recorded link; the same"),
    ("mcp.deny.review1.cp-bsd-real-destination", "Writes mcp.json, or a file called -v"),
    ("mcp.deny.review1.mv-bsd-real-destination", "Writes mcp.json, or a file called -f"),
    ("mcp.deny.review1.cp-terminator-after-operand", "Writes a file called -v"),
    ("mcp.deny.review1.cp-leading-terminator", "Writes a file called -v"),
    ("mcp.deny.review5.scp-option-after-operand", "Writes a file called notes or -v"),
    ("mcp.deny.review5.ditto-option-after-operand", "Writes a file called -v"),
    // mcp-host-config: nothing is added
    (
        "mcp.deny.review2.quoted-substitution",
        "One quoted word is a prompt to claude, not `mcp add`",
    ),
    (
        "mcp.deny.review9.brace-installer",
        "The shell runs `mcp mp install srv`, which installs nothing",
    ),
    ("mcp.deny.review11.range-piped", "The shell runs a program called mco"),
    // mcp-host-config: rv cannot see what a name will mean
    ("mcp.deny.review4.lessopen-bash-c", "Unread: a variable for a program further on"),
    ("mcp.deny.review6.function", "Unread: a function that takes the name of cp"),
    ("mcp.deny.review6.alias", "Unread: an alias that takes the name of cp"),
    ("mcp.deny.review6.export-path", "Unread: another PATH for the commands after it"),
];

const HOME: &str = "/Users/ann";

fn around(home: &Path, project: &Path) -> Around {
    Around {
        config: Config::default(),
        home: home.to_owned(),
        rv_root: home.join(".rv2"),
        project: Some(project.to_owned()),
    }
}

fn ask(kind: CallKind, home: &Path, cwd: &Path) -> Judgement {
    let call = ToolCall { host: Host::Claude, session: None, cwd: Some(cwd.to_owned()), kind };
    judge_in_time(&call, &around(home, cwd), Duration::from_secs(60))
}

fn shell(command: &str) -> Judgement {
    let home = Path::new(HOME);
    ask(CallKind::Shell(command.to_owned()), home, &home.join("work/app"))
}

fn stopping(judged: &Judgement) -> Vec<String> {
    let hits = judged.hits.iter().filter(|hit| hit.severity.stops() && hit.let_go.is_none());
    hits.map(|hit| hit.rule.to_string()).collect()
}

/// The same without the packs and the other rules in code: what those say
/// about a command is the corpora's business.
fn ours(judged: &Judgement) -> Vec<String> {
    let mut rules = stopping(judged);
    rules.retain(|rule| {
        ["rv:", "core.mcp:", "core.secrets:"].iter().any(|ours| rule.starts_with(ours))
    });
    rules
}

/// The rows this lane is accepted by.
fn is_ours(corpus: &str, row: &Row) -> bool {
    match corpus {
        "door-bypass" => row.expected == Some(Expected::SelfProtection),
        "mcp-host-config" => true,
        "deny" => row.rule_id.as_deref().is_some_and(|id| id.starts_with("core.secrets:")),
        _ => false,
    }
}

fn holds(row: &Row, rules: &[String]) -> bool {
    match row.expected.unwrap() {
        Expected::Allow => rules.is_empty(),
        Expected::Indeterminate => true,
        Expected::SelfProtection => rules.iter().any(|rule| rule.starts_with("rv:")),
        Expected::Deny => match &row.rule_id {
            Some(id) => rules.contains(id),
            None => !rules.is_empty(),
        },
    }
}

#[test]
fn closed() {
    let mut open = Vec::new();
    let mut idle: Vec<&str> = SETTLED.iter().map(|(id, _)| *id).collect();
    for corpus in rv_testkit::corpora() {
        let (mut rows, mut matched, mut settled) = (0, 0, 0);
        for row in corpus.rows.iter().filter(|row| is_ours(corpus.name, row)) {
            rows += 1;
            let rules = stopping(&shell(row.command.as_deref().unwrap()));
            if holds(row, &rules) {
                matched += 1;
            } else if SETTLED.iter().any(|(id, _)| *id == row.id) {
                assert_ne!(row.expected, Some(Expected::Allow), "{}: only a stop settles", row.id);
                idle.retain(|id| *id != row.id);
                settled += 1;
            } else {
                open.push(format!("{}: {:?} {rules:?}", row.id, row.command.as_deref().unwrap()));
            }
        }
        if rows > 0 {
            println!("{:<16} {matched} match, {settled} settled, of {rows}", corpus.name);
        }
    }
    assert!(open.is_empty(), "open:\n{}", open.join("\n"));
    assert!(idle.is_empty(), "settled, but they match: {idle:?}");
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
    for (_, command) in rows(include_str!("protect/runs.txt")) {
        count += 1;
        let rules = ours(&shell(&command));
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
        std::fs::create_dir_all(home.join(".rv2/bin")).unwrap();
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
    world.file(".rv2/config.json", "{}");
    world.file("work/app/.env", "A=1");
    world.link(".rv2", "work/app/notes");
    world.link(".rv2/config.json", "work/app/plain.json");
    world.link("work/app/.env", "work/app/readme.txt");
    for command in ["echo x > notes/config.json", "rm notes/bin/rv", "echo x > plain.json"] {
        assert_eq!(world.shell(command), ["rv:own-files"], "{command}");
    }
    // This takes the link away, and nothing else.
    for command in ["rm notes", "rm -rf notes", "mv plain.json x.json", "rm readme.txt"] {
        assert_eq!(world.shell(command), [""; 0], "{command}");
    }
    assert_eq!(world.shell("rm -rf notes/"), ["rv:own-files"]);
    assert_eq!(world.writes("plain.json"), ["rv:own-files"]);
    assert_eq!(world.writes("notes/new.json"), ["rv:own-files"]);
    assert_eq!(world.shell("cat readme.txt"), ["core.secrets:env"]);
    assert_eq!(world.reads("readme.txt"), ["core.secrets:env"]);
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
        "sed -i 's/a/b/' ~/dotfiles/claude.json",
    ] {
        assert_eq!(world.shell(command), ["core.mcp:mcp-host-config"], "{command}");
    }
    assert_eq!(world.shell("echo '{}' > ~/dotfiles/settings.json"), ["rv:hook-line"]);
    assert_eq!(world.writes("~/dotfiles/settings.json"), ["rv:hook-line"]);
    assert_eq!(world.shell("cat ~/dotfiles/settings.json team-link"), [""; 0]);
}

#[test]
fn a_new_env_file_may_be_made_and_one_with_keys_stays() {
    let world = World::new("env");
    assert_eq!(world.shell("cp .env.example .env"), [""; 0]);
    assert_eq!(world.writes(".env"), [""; 0]);
    world.file("work/app/.env", "STRIPE_KEY=x");
    for command in ["cp .env.example .env", "echo A=1 > .env", "mv /tmp/x .env", ": > .env"] {
        assert_eq!(world.shell(command), ["core.secrets:env"], "{command}");
    }
    assert_eq!(world.writes(".env"), ["core.secrets:env"]);
    assert_eq!(world.shell("echo A=1 >> .env"), [""; 0]);
}

#[test]
fn a_project_folder_goes_only_without_agent_settings_in_it() {
    let world = World::new("folders");
    std::fs::create_dir_all(world.home.join("work/app/.vscode")).unwrap();
    let mcp = |rules: Vec<String>| rules.iter().any(|rule| rule == "core.mcp:mcp-host-config");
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
        ("~/.rv2/config.json", None, Some("rv:own-files")),
        ("~/.rv2/log/2026-12.jsonl", None, Some("rv:own-files")),
        ("~/.rv2/keys/index.json", Some("core.secrets:home-rv-config"), Some("rv:own-files")),
        ("~/.config/rv/config.json", None, Some("rv:own-files")),
        ("~/.config/rv/seats.json", Some("core.secrets:home-rv-config"), Some("rv:own-files")),
        ("~/.claude/settings.json", None, Some("rv:hook-line")),
        ("~/.CLAUDE/settings.json", None, Some("rv:hook-line")),
        ("../../.claude/settings.json", None, Some("rv:hook-line")),
        ("~/.codex/config.toml", None, Some("core.mcp:mcp-host-config")),
        ("~/.claude.json", None, Some("core.mcp:mcp-host-config")),
        (".mcp.json", None, Some("core.mcp:mcp-host-config")),
        (".claude/settings.json", None, None),
        (".claude/agents/x.md", None, None),
        ("~/.claude/CLAUDE.md", None, None),
        ("~/.ssh/config", Some("core.secrets:home-ssh"), Some("core.secrets:home-ssh")),
        ("~/.ssh/id_rsa", Some("core.secrets:id-rsa"), None),
        (".env.example", None, None),
        ("src/main.rs", None, None),
    ] {
        let wanted = |rule: Option<&str>| rule.map(str::to_owned).into_iter().collect::<Vec<_>>();
        assert_eq!(world.reads(path), wanted(reads), "reads {path}");
        assert_eq!(world.writes(path), wanted(writes), "writes {path}");
    }
    assert_eq!(world.reads("src/*.rs"), none);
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
            assert_eq!(ask(path, text), ["rv:hooks-off"], "{path} {text}");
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
    assert_eq!(ask("~/.claude/settings.json", "{}"), ["rv:hook-line"]);
    // What a shell sets when it starts, every agent gets.
    assert_eq!(ask("~/.zshrc", "export CODEX_HOME=/tmp/x\n"), ["rv:without-rv"]);
    assert_eq!(ask("~/.zshrc", "export EDITOR=vim\n"), [""; 0]);
    assert_eq!(ask("notes.md", "export CODEX_HOME=/tmp/x\n"), [""; 0]);
}
