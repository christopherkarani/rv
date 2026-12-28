//! Which files a computer runs by itself, and which links lead away.

use std::collections::BTreeSet;
use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};

use crate::tree::{Tree, What, folded};

const AT_A_COMMIT: &str = "at every commit";
const WHEN_GIT_RUNS: &str = "when git runs";
const AN_AGENT_STARTS: &str = "when an agent starts";
const CLAUDE_HOOKS: &str = "as Claude Code hooks";
const FROM_YOUR_EDITOR: &str = "from your editor";
const INTO_THE_FOLDER: &str = "when you cd into the folder";

/// A path that something starts, folded, and when.
pub(super) type Run = (String, &'static str);

/// Folders whose files run by themselves. A link in place of one brings them
/// in from wherever it points.
const FOLDERS: [&str; 18] = [
    ".husky",
    ".lefthook",
    ".claude",
    ".cursor",
    ".codex",
    ".vscode",
    ".opencode",
    ".pi",
    ".gemini",
    ".grok",
    ".agents",
    ".github",
    ".idea",
    ".run",
    ".zed",
    ".devcontainer",
    ".mise",
    ".rv",
];

/// When a path would run on this computer by itself, or `None` for an
/// ordinary file. Names are compared as a Mac's disk does it, without case.
///
/// `runs` are the paths that the person's own settings start, and when. Git's
/// own folder is looked at in [`in_git`].
pub(super) fn when(path: &Path, is_link: bool, runs: &[Run]) -> Option<&'static str> {
    let path = folded(path);
    let parts: Vec<&str> = path.split('/').collect();
    let name = *parts.last()?;
    if name == ".git" {
        return Some(WHEN_GIT_RUNS);
    }
    if is_link && FOLDERS.contains(&name) {
        return Some("from the folder it stands for");
    }
    let is_run = |(run, _): &&Run| {
        path == *run
            || path.starts_with(&format!("{run}/"))
            || (is_link && run.starts_with(&format!("{path}/")))
    };
    if let Some((_, when)) = runs.iter().find(is_run) {
        return Some(when);
    }
    let is_in = |folder: &str| {
        path.starts_with(&format!("{folder}/")) || path.contains(&format!("/{folder}/"))
    };
    if is_in(".husky") || is_in(".lefthook") {
        return Some(AT_A_COMMIT);
    }
    if is_in(".claude/hooks") {
        return Some(CLAUDE_HOOKS);
    }
    let folders = [
        ".opencode/plugin",
        ".opencode/plugins",
        ".pi/extensions",
        ".github/hooks",
        ".grok/hooks",
        ".codex/hooks",
        ".cursor/hooks",
        ".gemini/hooks",
    ];
    if folders.iter().any(|folder| is_in(folder)) {
        return Some(AN_AGENT_STARTS);
    }
    if [".idea", ".run", ".zed"].iter().any(|folder| is_in(folder)) {
        return Some(FROM_YOUR_EDITOR);
    }
    if is_in(".devcontainer") || name == ".devcontainer.json" {
        return Some("when your editor opens the project");
    }
    if is_in(".mise") || is_in(".config/mise") {
        return Some(INTO_THE_FOLDER);
    }
    // direnv loads one in any folder a person goes into, and an agent reads
    // its folder's settings wherever it starts.
    match (parts.iter().rev().nth(1).copied().unwrap_or(""), name) {
        (_, ".envrc") => Some(INTO_THE_FOLDER),
        (_, name) if is_mise(name) => Some(INTO_THE_FOLDER),
        (".claude", "settings.json" | "settings.local.json") => Some(CLAUDE_HOOKS),
        (_, ".mcp.json" | "opencode.json" | "opencode.jsonc")
        | (".cursor" | ".agents", "mcp.json" | "mcp_config.json" | "hooks.json")
        | (".codex", "config.toml" | "hooks.json")
        | (".gemini" | ".pi", "settings.json")
        | (".pi", "mcp.json") => Some(AN_AGENT_STARTS),
        (".vscode", "tasks.json" | "launch.json" | "settings.json" | "mcp.json")
        | (_, ".exrc" | ".nvimrc" | ".nvim.lua") => Some(FROM_YOUR_EDITOR),
        (_, name) if name.ends_with(".code-workspace") => Some(FROM_YOUR_EDITOR),
        ("", ".pre-commit-config.yaml") => Some(AT_A_COMMIT),
        ("", name) if is_lefthook(name) => Some(AT_A_COMMIT),
        _ => None,
    }
}

/// `mise.toml`, `.mise.local.toml`.
fn is_mise(name: &str) -> bool {
    let name = name.strip_prefix('.').unwrap_or(name);
    name == "mise.toml" || (name.starts_with("mise.") && name.ends_with(".toml"))
}

/// Whether a skill, a command or an agent of Claude Code brings hooks of its
/// own, in the settings at its top.
pub(super) fn brings_hooks(path: &Path, text: &str) -> Option<&'static str> {
    let path = folded(path);
    let is_one = path.ends_with(".md")
        && ["skills", "agents", "commands"].iter().any(|folder| {
            let folder = format!(".claude/{folder}/");
            path.starts_with(&folder) || path.contains(&format!("/{folder}"))
        });
    let mut lines = text.trim_start_matches('\u{feff}').lines();
    let has_settings = is_one && lines.next().is_some_and(|line| line.trim_end() == "---");
    let mut settings = lines.take_while(|line| line.trim_end() != "---");
    let is_hooks = |line: &str| line.trim_start_matches(['"', '\'']).starts_with("hooks");
    (has_settings && settings.any(is_hooks)).then_some(CLAUDE_HOOKS)
}

fn is_lefthook(name: &str) -> bool {
    let Some((name, end)) = name.trim_start_matches('.').split_once('.') else { return false };
    ["lefthook", "lefthook-local"].contains(&name) && ["yml", "yaml", "toml", "json"].contains(&end)
}

/// When a hook in the project's `.git/hooks` runs. `None` for an example.
pub(super) fn hook(path: &Path) -> Option<&'static str> {
    let path = folded(path);
    match path.rsplit('/').next()? {
        name if name.ends_with(".sample") => None,
        "pre-commit" | "commit-msg" => Some(AT_A_COMMIT),
        "pre-push" => Some("at every push"),
        _ => Some("when git runs it"),
    }
}

/// The Git folder a path is in, when that is not the project's own: a clone
/// inside the project, a submodule's, or an ordinary folder that Git would
/// take for one. Git reads the settings and hooks of each when it runs there.
pub(super) fn git_folder(path: &Path, names: &BTreeSet<String>) -> Option<PathBuf> {
    let mut folder = PathBuf::new();
    for part in path.components() {
        folder.push(part);
        let name = folded(&folder);
        // On a disk that tells `.GIT` from `.git`, it is another one.
        let is_own = folder == Path::new(".git");
        if name == ".git" && !is_own || name.ends_with("/.git") {
            return Some(folder);
        }
        let has = |inside: &str| names.contains(&format!("{name}/{inside}"));
        let is_git = has("head") && ((has("objects") && has("refs")) || has("commondir"));
        if is_git && !is_own {
            return Some(folder);
        }
    }
    None
}

/// Whether a link stays in the project, read one step at a time as the
/// system would. An absolute one does not: the box's `/work` is nowhere here.
pub(super) fn stays(link: &Path, target: &Path, tree: &Tree) -> bool {
    let mut place: Vec<&OsStr> = link.parent().map(|p| p.iter().collect()).unwrap_or_default();
    let mut rest: Vec<Component<'_>> = target.components().rev().collect();
    // As many links as a system follows.
    let mut links = 40;
    while let Some(part) = rest.pop() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                if place.pop().is_none() {
                    return false;
                }
            }
            Component::Normal(name) => {
                place.push(name);
                let here: PathBuf = place.iter().collect();
                if let Some(What::Link(next)) = tree.get(&here).map(|seen| &seen.what) {
                    links -= 1;
                    if links == 0 {
                        return false;
                    }
                    place.pop();
                    rest.extend(next.components().rev());
                }
            }
            Component::RootDir | Component::Prefix(_) => return false,
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tree::Seen;

    fn runs(path: &str) -> Option<&'static str> {
        when(Path::new(path), false, &[])
    }

    #[test]
    fn files_that_run_by_themselves_in_any_case() {
        for path in [
            ".envrc",
            "sub/.envrc",
            ".ENVRC",
            "sub/.Envrc",
            ".claude/settings.json",
            ".Claude/settings.local.json",
            "packages/app/.claude/settings.json",
            ".claude/hooks/check.sh",
            ".HUSKY/pre-push",
            "web/.husky/pre-commit",
            ".hu\u{17f}ky/pre-commit",
            ".MCP.json",
            "sub/.mcp.json",
            ".VSCode/tasks.json",
            ".vscode/launch.json",
            ".cursor/hooks.json",
            ".codex/config.toml",
            "lefthook-local.yml",
            "lefthook.toml",
            ".lefthook/pre-commit/check.sh",
            ".pre-commit-config.yaml",
            ".opencode/plugin/x.ts",
            ".gemini/settings.json",
            ".vscode/settings.json",
            "shop.code-workspace",
            ".idea/workspace.xml",
            ".zed/tasks.json",
            ".devcontainer/devcontainer.json",
            "api/.devcontainer.json",
            "mise.toml",
            "web/.mise.local.toml",
            ".config/mise/conf.d/x.toml",
            ".github/hooks/check.json",
            ".nvim.lua",
        ] {
            assert!(runs(path).is_some(), "{path}");
        }
        for path in [
            "src/main.rs",
            "docs/config",
            ".vscode/extensions.json",
            "promise.toml",
            ".claude/skills/x/SKILL.md",
            "docs/lefthook.yml",
            "CLAUDE.md",
            ".github/workflows/ci.yml",
        ] {
            assert_eq!(runs(path), None, "{path}");
        }
    }

    #[test]
    fn a_link_in_place_of_such_a_folder_runs_too() {
        let runs = [("scripts/hooks".to_owned(), "when git runs it")];
        let is = |path: &str| when(Path::new(path), true, &runs).is_some();
        for path in [".husky", ".Claude", ".vscode", ".git", "sub/.claude", ".rv", "scripts"] {
            assert!(is(path), "{path}");
        }
        assert!(!is("docs/latest"));
    }

    #[test]
    fn a_skill_with_hooks_of_its_own_is_seen() {
        let is = |path: &str, text: &str| brings_hooks(Path::new(path), text).is_some();
        let with = "---\nname: x\nhooks:\n  Stop:\n    - command: ./x\n---\nDo it.\n";
        assert!(is(".claude/skills/x/SKILL.md", with));
        assert!(is("web/.Claude/agents/x.md", with));
        assert!(!is("docs/x.md", with));
        assert!(!is(".claude/skills/x/SKILL.md", "---\nname: x\n---\nhooks: none\n"));
        assert!(!is(".claude/commands/x.md", "hooks: x\n"));
    }

    #[test]
    fn hooks_say_when_they_run() {
        let when = |name: &str| hook(&Path::new(".git/hooks").join(name));
        assert_eq!(when("pre-commit"), Some("at every commit"));
        assert_eq!(when("pre-push"), Some("at every push"));
        assert_eq!(when("post-merge"), Some("when git runs it"));
        assert_eq!(when("pre-commit.sample"), None);
    }

    #[test]
    fn a_folder_that_git_would_take_for_its_own_is_one() {
        let names =
            ["data/head", "data/objects", "data/refs", "odd/head", "odd/commondir", "x/head"];
        let names: BTreeSet<String> = names.map(str::to_owned).into();
        let folder = |path: &str| git_folder(Path::new(path), &names);
        assert_eq!(folder("data/config"), Some("data".into()));
        assert_eq!(folder("odd/hooks/x"), Some("odd".into()));
        assert_eq!(folder("x/config"), None);
        assert_eq!(folder("vendor/x/.Git/hooks/x"), Some("vendor/x/.Git".into()));
        assert_eq!(folder(".git/hooks/x"), None);
        assert_eq!(folder(".GIT/hooks/x"), Some(".GIT".into()));
        assert_eq!(folder("lib/.git"), Some("lib/.git".into()));
    }

    #[test]
    fn a_link_is_read_one_step_at_a_time() {
        let seen = |target: &str| Seen::link(target);
        let tree: Tree = [("away", "/etc"), ("up", ".."), ("a/deep", "../b"), ("loop", "loop")]
            .into_iter()
            .map(|(name, target)| (PathBuf::from(name), seen(target)))
            .collect();
        let stays = |link: &str, target: &str| stays(Path::new(link), Path::new(target), &tree);
        for (link, target) in
            [("x", "a.txt"), ("d/x", "../a.txt"), ("x", "./d/../a"), ("x", "a/deep/y")]
        {
            assert!(stays(link, target), "{link} {target}");
        }
        for (link, target) in [
            ("x", "../a"),
            ("d/x", "../../a"),
            ("x", "/work/a"),
            ("x", "away/passwd"),
            ("x", "up/y"),
            ("x", "a/deep/../../.."),
            ("x", "loop"),
        ] {
            assert!(!stays(link, target), "{link} {target}");
        }
    }
}
