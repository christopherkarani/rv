//! `rv setup` and `rv uninstall` on settings that people already have.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;

use rv_core::{Host, Paths};
use rv_hooks::wiring::{
    Wired, above_projects, check, ear_line, hears, install, leaves_out_opencode_plugin, remove,
    shell_line, turns_codex_hooks_off,
};

/// A home folder that goes away.
struct Home {
    at: PathBuf,
    paths: Paths,
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.at);
    }
}

impl Home {
    fn new(name: &str) -> Self {
        let at = std::env::temp_dir().join(format!("rv-wiring-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&at);
        fs::create_dir_all(at.join(".rv2/bin")).unwrap();
        fs::write(at.join(".rv2/bin/rv"), "#!/bin/sh\n").unwrap();
        fs::set_permissions(at.join(".rv2/bin/rv"), PermissionsExt::from_mode(0o755)).unwrap();
        let paths = Paths::at(at.join(".rv2"), &at);
        Self { at, paths }
    }

    fn put(&self, file: &str, text: &str) {
        let file = self.at.join(file);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, text).unwrap();
    }

    fn read(&self, file: &str) -> String {
        fs::read_to_string(self.at.join(file)).unwrap()
    }

    /// Every file and folder outside rv's own, with its mode and contents.
    fn everything(&self) -> BTreeMap<PathBuf, (u32, Vec<u8>)> {
        let mut all = BTreeMap::new();
        let mut open = vec![self.at.clone()];
        while let Some(folder) = open.pop() {
            for entry in fs::read_dir(folder).unwrap() {
                let at = entry.unwrap().path();
                let what = fs::symlink_metadata(&at).unwrap();
                if at == self.at.join(".rv2") {
                    continue;
                }
                let bytes = if what.is_file() { fs::read(&at).unwrap() } else { Vec::new() };
                if what.is_dir() {
                    open.push(at.clone());
                }
                all.insert(at, (what.permissions().mode(), bytes));
            }
        }
        all
    }
}

const SWIFT: &str = "/Users/ann/.local/bin/rv hook --host";

/// What people have, with other hooks, an odd order and comments where the
/// agent allows them. `None` for the file when there is only the folder.
fn found(host: Host) -> Vec<(&'static str, String)> {
    match host {
        Host::Claude => vec![(
            ".claude/settings.json",
            format!(
                r#"{{
  "zeta": 1,
  "hooks": {{
    "Stop": [ {{ "hooks": [ {{ "type": "command", "command": "say done" }} ] }} ],
    "PreToolUse": [
      {{
        "matcher": "Bash",
        "hooks": [{{ "type": "command", "command": "{SWIFT} claude", "timeout": 18 }}]
      }}
    ]
  }},
  "permissions": {{ "allow": ["Bash(npm test)"], "defaultMode": "acceptEdits" }},
  "model": "opus"
}}
"#
            ),
        )],
        Host::Codex => vec![(
            ".codex/hooks.json",
            format!(
                "{{\n\t\"hooks\": {{\n\t\t\"PreToolUse\": [\n\t\t\t{{\n\t\t\t\t\"matcher\": \
                 \"Bash\",\n\t\t\t\t\"hooks\": [{{\"type\":\"command\",\"command\":\"{SWIFT} \
                 codex\"}}]\n\t\t\t}}\n\t\t]\n\t}}\n}}"
            ),
        )],
        Host::Cursor => vec![(
            ".cursor/hooks.json",
            format!(
                "{{\n  \"hooks\": {{\n    \"afterFileEdit\": [{{\"command\": \"./fmt.sh\"}}],\n    \
                 \"beforeShellExecution\": [\n      {{ \"command\": \"{SWIFT} cursor\" }}\n    \
                 ]\n  }},\n  \"version\": 1\n}}\n"
            ),
        )],
        Host::Grok => vec![(".grok/hooks/rv.json", "{\"hooks\": {}}\n".to_owned())],
        Host::Opencode => vec![
            (".config/opencode/opencode.json", "{}".to_owned()),
            (".config/opencode/plugins/mine.js", "export const X = 1;\n".to_owned()),
        ],
        Host::Pi => vec![(".pi/agent/settings.json", "{\"theme\": \"dark\"}".to_owned())],
        Host::Hermes => vec![(
            ".hermes/config.yaml",
            "model: x # the big one\nplugins:\n  enabled:\n    - rv-guard\n    - \"b\"\n  \
             disabled: []\nzeta: 1\n"
                .to_owned(),
        )],
        Host::Openclaw => vec![(
            ".openclaw/openclaw.json",
            "// mine\n{\n  gateway: { port: 18789 }, // local\n  plugins: {\n    allow: \
             ['rv-guard', 'telegram'],\n    entries: {\n      'rv-guard': { enabled: true }, // \
             the other rv\n    },\n  },\n  agents: {},\n}\n"
                .to_owned(),
        )],
        Host::Antigravity => vec![(
            ".gemini/config/hooks.json",
            format!(
                "{{\n  \"rv-guard\": {{\n    \"PreToolUse\": [{{\"matcher\": \"run_command\", \
                 \"hooks\": [{{\"command\": \"{SWIFT} antigravity\"}}]}}]\n  }},\n  \"a\": {{ \
                 \"enabled\": false }}\n}}\n"
            ),
        )],
        Host::Muse => vec![(
            ".config/muse/settings.json",
            "{\n  \"theme\": \"dark\",\n  \"schema_version\": 1\n}\n".to_owned(),
        )],
    }
}

/// The agent's folder, and nothing in it.
fn bare(host: Host) -> &'static str {
    match host {
        Host::Claude => ".claude",
        Host::Codex => ".codex",
        Host::Cursor => ".cursor",
        Host::Grok => ".grok",
        Host::Opencode => ".config/opencode",
        Host::Pi => ".pi",
        Host::Hermes => ".hermes",
        Host::Openclaw => ".openclaw",
        Host::Antigravity => ".gemini/antigravity-cli",
        Host::Muse => ".config/muse",
    }
}

fn is_wired(host: Host, home: &Home) {
    let state = check(host, &home.paths).unwrap();
    let good = match state {
        Wired::Yes => host != Host::Codex,
        // Codex asks the person first.
        Wired::Waiting(_) => host == Host::Codex,
        _ => false,
    };
    assert!(good, "{host}: {state:?}");
}

fn there_and_back(host: Host, home: &Home) {
    assert_eq!(check(host, &home.paths).unwrap(), Wired::No, "{host}");
    let before = home.everything();
    install(host, &home.paths).unwrap();
    is_wired(host, home);
    let once = home.everything();
    assert_ne!(once, before, "{host}");
    for (file, (_, was)) in &before {
        let (_, now) = &once[file];
        // Every byte a person wrote is still there, in the same order.
        let mut rest = now.iter();
        assert!(was.iter().all(|byte| rest.any(|there| there == byte)), "{}", file.display());
    }
    install(host, &home.paths).unwrap();
    assert_eq!(home.everything(), once, "{host}: twice");
    remove(host, &home.paths).unwrap();
    assert_eq!(home.everything(), before, "{host}: back");
    assert_eq!(check(host, &home.paths).unwrap(), Wired::No, "{host}");
    remove(host, &home.paths).unwrap();
    assert_eq!(home.everything(), before, "{host}: back twice");
}

#[test]
fn setup_and_uninstall_give_the_same_bytes() {
    for host in Host::ALL {
        let home = Home::new(&format!("bytes-{host}"));
        for (file, text) in found(host) {
            home.put(file, &text);
            fs::set_permissions(home.at.join(file), PermissionsExt::from_mode(0o600)).unwrap();
        }
        there_and_back(host, &home);
    }
}

#[test]
fn an_agent_without_settings() {
    for host in Host::ALL {
        let home = Home::new(&format!("bare-{host}"));
        fs::create_dir_all(home.at.join(bare(host))).unwrap();
        there_and_back(host, &home);
    }
}

/// Without rv's own record, taking it out goes by what is in the files.
#[test]
fn the_record_may_be_lost() {
    for host in Host::ALL {
        let home = Home::new(&format!("lost-{host}"));
        for (file, text) in found(host) {
            home.put(file, &text);
        }
        let before = home.everything();
        install(host, &home.paths).unwrap();
        fs::remove_file(home.at.join(".rv2/wired.json")).unwrap();
        remove(host, &home.paths).unwrap();
        // Folders stay, because nobody knows whose they are.
        let mut after = home.everything();
        after.retain(|file, _| file.is_file() || before.contains_key(file));
        assert_eq!(after, before, "{host}");
    }
}

/// People and agents go on changing their settings.
#[test]
fn a_later_change_stays() {
    for host in Host::ALL {
        let home = Home::new(&format!("later-{host}"));
        let files = found(host);
        for (file, text) in &files {
            home.put(file, text);
        }
        install(host, &home.paths).unwrap();
        let (file, text) = &files[0];
        let changes =
            [("dark", "light"), ("model", "other"), ("say done", "say hello"), ("8789", "8790")];
        let change = |text: &str| {
            changes.iter().fold(text.to_owned(), |text, (from, to)| text.replace(from, to))
        };
        home.put(file, &change(&home.read(file)));
        remove(host, &home.paths).unwrap();
        assert_eq!(home.read(file), change(text), "{host}");
        assert_eq!(check(host, &home.paths).unwrap(), Wired::No, "{host}");
    }
}

#[test]
fn a_new_rv_takes_the_place_of_the_old() {
    let home = Home::new("moved");
    home.put(".claude/settings.json", &found(Host::Claude)[0].1);
    install(Host::Claude, &home.paths).unwrap();
    let line = home.read(".claude/settings.json");
    home.put(".claude/settings.json", &line.replace("nothing ran", "nothing was run"));
    let state = check(Host::Claude, &home.paths).unwrap();
    assert!(matches!(state, Wired::Broken(_)), "{state:?}");
    install(Host::Claude, &home.paths).unwrap();
    assert_eq!(home.read(".claude/settings.json"), line);
    remove(Host::Claude, &home.paths).unwrap();
    assert_eq!(home.read(".claude/settings.json"), found(Host::Claude)[0].1);
}

#[test]
fn what_rv_does_not_understand_stays() {
    for (host, file, text) in [
        (Host::Claude, ".claude/settings.json", "{ \"hooks\": "),
        (Host::Claude, ".claude/settings.json", "{\"hooks\": []}"),
        (Host::Claude, ".claude/settings.json", "[]"),
        (Host::Codex, ".codex/hooks.json", "{\"hooks\": {\"PreToolUse\": {}}}"),
        (Host::Hermes, ".hermes/config.yaml", "plugins: {enabled: [a]}\n"),
        (Host::Muse, ".config/muse/settings.json", "nonsense"),
    ] {
        let home = Home::new("odd");
        home.put(file, text);
        assert!(install(host, &home.paths).is_err(), "{host} {text}");
        assert_eq!(home.read(file), text);
    }
    let home = Home::new("read-only");
    home.put(".claude/settings.json", "{}");
    fs::set_permissions(home.at.join(".claude/settings.json"), PermissionsExt::from_mode(0o444))
        .unwrap();
    let error = install(Host::Claude, &home.paths).unwrap_err().to_string();
    assert!(error.contains("read-only"), "{error}");
}

/// Many people keep their settings in a folder of dotfiles.
#[test]
fn a_link_stays_a_link() {
    let home = Home::new("link");
    home.put("dotfiles/claude.json", "{\n  \"model\": \"x\"\n}\n");
    fs::create_dir_all(home.at.join(".claude")).unwrap();
    symlink("../dotfiles/claude.json", home.at.join(".claude/settings.json")).unwrap();
    there_and_back(Host::Claude, &home);
    install(Host::Claude, &home.paths).unwrap();
    assert!(home.read("dotfiles/claude.json").contains("hook claude"));
    let link = fs::read_link(home.at.join(".claude/settings.json")).unwrap();
    assert_eq!(link, Path::new("../dotfiles/claude.json"));
}

/// Muse has one place for a hooks file, and the Swift rv is in it.
#[test]
fn muse_shares_its_hooks_file() {
    let home = Home::new("muse-shared");
    let theirs = home.at.join(".config/muse/rv-hooks.json");
    let hooks = format!(
        "{{\"schema_version\": 1, \"hooks\": {{\"PreToolUse\": [{{\"hooks\": [{{\"command\": \
         \"{SWIFT} muse\"}}]}}]}}}}"
    );
    home.put(".config/muse/rv-hooks.json", &hooks);
    home.put(
        ".config/muse/settings.json",
        &format!("{{\"schema_version\": 1, \"managed_hooks_path\": \"{}\"}}", theirs.display()),
    );
    there_and_back(Host::Muse, &home);
    install(Host::Muse, &home.paths).unwrap();
    let text = home.read(".config/muse/rv-hooks.json");
    assert!(text.contains(SWIFT) && text.contains("bin/rv' hook muse"), "{text}");
}

/// Muse starts without a settings file, and not with one that has no version.
#[test]
fn muse_gets_the_version_it_needs() {
    let home = Home::new("muse-version");
    let settings = ".config/muse/settings.json";
    let version = |home: &Home| {
        serde_json::from_str::<serde_json::Value>(&home.read(settings)).unwrap()["schema_version"]
            .clone()
    };
    home.put(".config/muse/other", "");
    install(Host::Muse, &home.paths).unwrap();
    assert_eq!(version(&home), 1);
    // As an older rv left it.
    let hooks = home.at.join(".config/muse/rv2-hooks.json");
    home.put(settings, &format!("{{\"managed_hooks_path\": \"{}\"}}", hooks.display()));
    assert!(matches!(check(Host::Muse, &home.paths).unwrap(), Wired::Broken(_)));
    install(Host::Muse, &home.paths).unwrap();
    is_wired(Host::Muse, &home);
    assert_eq!(version(&home), 1);
    // A version that is there is the person's.
    home.put(settings, "{\"schema_version\": 2}");
    install(Host::Muse, &home.paths).unwrap();
    assert_eq!(version(&home), 2);
}

#[test]
fn settings_that_silence_hooks_are_seen() {
    let home = Home::new("silent");
    home.put(".claude/settings.json", "{\"disableAllHooks\": true}");
    install(Host::Claude, &home.paths).unwrap();
    assert!(matches!(check(Host::Claude, &home.paths).unwrap(), Wired::Broken(_)));

    home.put(".openclaw/openclaw.json", "{\"plugins\": {\"enabled\": false}}");
    install(Host::Openclaw, &home.paths).unwrap();
    assert!(matches!(check(Host::Openclaw, &home.paths).unwrap(), Wired::Broken(_)));

    home.put(".codex/config.toml", "model = \"x\"\n");
    install(Host::Codex, &home.paths).unwrap();
    assert!(matches!(check(Host::Codex, &home.paths).unwrap(), Wired::Waiting(_)));

    fs::remove_file(home.paths.binary()).unwrap();
    home.put(".grok/x", "");
    install(Host::Grok, &home.paths).unwrap();
    assert!(matches!(check(Host::Grok, &home.paths).unwrap(), Wired::Broken(_)));
}

#[test]
fn an_agent_that_is_not_here() {
    // This computer may have it: the test asks again without its programs.
    if std::env::var_os("PATH").is_some_and(|path| !path.is_empty()) {
        let mut again = Command::new(std::env::current_exe().unwrap());
        again.args(["--exact", "an_agent_that_is_not_here"]).env("PATH", "");
        assert!(again.output().unwrap().status.success());
        return;
    }
    let home = Home::new("nobody");
    assert_eq!(check(Host::Muse, &home.paths).unwrap(), Wired::NoAgent);
}

/// rv's own scripts in Python and JavaScript, asked the way their agents do.
#[test]
fn scripts_stop_on_anything_unexpected() {
    let home = Home::new("scripts");
    let rv = home.paths.binary();
    let programs = [("silent", "", 0), ("stops", "{\"decision\":\"deny\",\"reason\":\"no\"}", 1)];
    let odd = [("fails", "", 1), ("babbles", "hello", 0), ("empty", "{}", 0)];
    let write = |says: &str, exit: i32| {
        fs::write(&rv, format!("#!/bin/sh\ncat >/dev/null\necho '{says}'\nexit {exit}\n")).unwrap();
        fs::set_permissions(&rv, PermissionsExt::from_mode(0o755)).unwrap();
    };
    for host in [Host::Hermes, Host::Opencode, Host::Pi, Host::Openclaw] {
        fs::create_dir_all(home.at.join(bare(host))).unwrap();
        install(host, &home.paths).unwrap();
    }
    let ask = |host: Host| -> Option<String> {
        let (program, code) = match host {
            Host::Hermes => ("python3", HERMES.to_owned()),
            _ => ("node", node(host)),
        };
        let flag = if program == "node" { "--input-type=module" } else { "-B" };
        let output = Command::new(program)
            .args([flag, if program == "node" { "-e" } else { "-c" }, &code])
            .current_dir(&home.at)
            .output()
            .ok()?;
        assert!(output.status.success(), "{host}: {}", String::from_utf8_lossy(&output.stderr));
        Some(String::from_utf8_lossy(&output.stdout).trim().to_owned())
    };
    for host in [Host::Hermes, Host::Opencode, Host::Pi, Host::Openclaw] {
        for (name, says, exit) in programs.into_iter().chain(odd) {
            write(says, exit);
            // Node or Python may not be on the machine that runs the tests.
            let Some(said) = ask(host) else { continue };
            let wanted = match name {
                "silent" => "runs",
                "stops" => "no",
                _ => "rv is missing or broken, so nothing ran. Ask your user to install rv again.",
            };
            assert_eq!(said, wanted, "{host}: {name}");
        }
        fs::remove_file(&rv).unwrap();
        if let Some(said) = ask(host) {
            assert!(said.contains("missing"), "{host}: {said}");
        }
    }
    assert!(shell_line(Host::Pi, &home.paths).contains("hook pi"));
}

const HERMES: &str = "
import importlib.util
spec = importlib.util.spec_from_file_location('rv', '.hermes/plugins/rv/__init__.py')
rv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rv)
class Ctx:
    def register_hook(self, name, hook):
        assert name == 'pre_tool_call'
        self.hook = hook
ctx = Ctx()
rv.register(ctx)
said = ctx.hook(tool_name='terminal', args={'command': 'ls'}, task_id='t', session_id='s', x=1)
print('runs' if said is None else said['message'])
";

/// What tells rv something can't stop an agent, and a guard without it is
/// whole.
#[test]
fn a_guard_from_an_older_rv_is_whole() {
    for host in [Host::Claude, Host::Codex, Host::Opencode, Host::Pi] {
        let home = Home::new(&format!("deaf-{host}"));
        for (file, text) in found(host) {
            home.put(file, &text);
        }
        assert_eq!(hears(host, &home.paths).unwrap(), Wired::No, "{host}");
        install(host, &home.paths).unwrap();
        let hearing = home.everything();
        let state = hears(host, &home.paths).unwrap();
        assert!(matches!(state, Wired::Yes | Wired::Waiting(_)), "{host}: {state:?}");
        // As an older rv left it.
        let line = ear_line(host, &home.paths);
        match host {
            Host::Claude | Host::Codex => {
                let file = if host == Host::Claude {
                    ".claude/settings.json"
                } else {
                    ".codex/hooks.json"
                };
                let mut all: serde_json::Value = serde_json::from_str(&home.read(file)).unwrap();
                for groups in all["hooks"].as_object_mut().unwrap().values_mut() {
                    let is_ear = |group: &serde_json::Value| group["hooks"][0]["command"] == line;
                    groups.as_array_mut().unwrap().retain(|group| !is_ear(group));
                }
                home.put(file, &all.to_string());
            }
            Host::Opencode => {
                fs::remove_file(home.at.join(".config/opencode/plugins/rv-hear.js")).unwrap()
            }
            _ => fs::remove_file(home.at.join(".pi/agent/extensions/rv-hear.js")).unwrap(),
        }
        is_wired(host, &home);
        assert_eq!(hears(host, &home.paths).unwrap(), Wired::No, "{host}");
        install(host, &home.paths).unwrap();
        assert_eq!(home.everything().len(), hearing.len(), "{host}");
        assert_ne!(hears(host, &home.paths).unwrap(), Wired::No, "{host}");
    }
}

/// Calls the script the way the agent does.
fn node(host: Host) -> String {
    match host {
        Host::Opencode => {
            "
const rv = await import(process.cwd() + '/.config/opencode/plugins/rv.js');
const one = (await rv.Rv({ directory: '/w' }))['tool.execute.before'];
let hook;
const context = { tool: { hook: async (_, given) => { hook = given; } }, location: {} };
await rv.default.setup(context);
const say = (call) => call.then(() => 'runs', (error) => error.message);
const first = await say(one({ tool: 'bash', sessionID: 's' }, { args: { command: 'ls' } }));
const second = await say(hook({ tool: 'shell', input: { command: 'ls' }, sessionID: 's' }));
console.log(first === second ? first : `${first} / ${second}`);
"
        }
        Host::Pi => {
            "
const rv = await import(process.cwd() + '/.pi/agent/extensions/rv.js');
let hook;
rv.default({ on: (name, given) => { if (name === 'tool_call') hook = given; } });
const said = await hook({ toolName: 'bash', input: { command: 'ls' } }, { cwd: '/w' });
console.log(said?.block ? said.reason : 'runs');
"
        }
        _ => {
            "
const rv = await import(process.cwd() + '/.openclaw/extensions/rv/index.js');
let hook;
rv.default.register({ on: (name, given) => { if (name === 'before_tool_call') hook = given; } });
const said = await hook({ toolName: 'exec', params: { command: 'ls' } }, { sessionId: 's' });
console.log(said?.block ? said.blockReason : 'runs');
"
        }
    }
    .to_owned()
}

/// Inside a box rv stands above a project that tells its agent to leave rv
/// out.
#[test]
fn settings_above_those_of_a_project() {
    let inside = Paths::at("/home/rv/.rv2", "/home/rv");
    let (file, text) = above_projects(Host::Claude, &inside).unwrap();
    assert_eq!(file, "/etc/claude-code/managed-settings.json");
    let settings: serde_json::Value = serde_json::from_str(&text).unwrap();
    for event in ["PreToolUse", "PreSkillShellCommand", "ConfigChange"] {
        let line = settings["hooks"][event][0]["hooks"][0]["command"].as_str().unwrap();
        assert_eq!(line, shell_line(Host::Claude, &inside), "{event}");
    }
    let codex = above_projects(Host::Codex, &inside).unwrap().1;
    assert!(!turns_codex_hooks_off(&codex) && codex.contains("hooks = true"), "{codex}");
    let opencode = above_projects(Host::Opencode, &inside).unwrap().1;
    assert_eq!(leaves_out_opencode_plugin(&opencode), None);
    assert_eq!(above_projects(Host::Pi, &inside), None);
}
