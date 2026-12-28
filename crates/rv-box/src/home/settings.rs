//! A Git settings file, read to tell which settings can start a program.
//!
//! Git itself reads the file, so rv sees what Git would do with it. Reading
//! starts nothing.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use crate::tree;

/// One setting: `core.hookspath`, `branch.fix/#12.remote`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub(crate) struct Setting {
    pub(crate) name: String,
    /// `None` for a name alone, which Git reads as true.
    pub(crate) value: Option<String>,
}

/// The settings in one file, without those it includes. `None` when Git
/// refuses the file. It gets the open file and not the name: a box could put a pipe
/// there, and Git would wait for it.
pub(crate) fn in_file(file: &Path) -> Option<Vec<Setting>> {
    let output = Command::new("git")
        .args(["config", "--no-includes", "--list", "-z", "--file", "-"])
        .stdin(tree::open_linked(file).ok()?)
        .current_dir("/")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env_remove("GIT_DIR")
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    let text = String::from_utf8(output.stdout).ok()?;
    Some(text.split_terminator('\0').map(setting).collect())
}

fn setting(text: &str) -> Setting {
    match text.split_once('\n') {
        Some((name, value)) => Setting { name: name.to_owned(), value: Some(value.to_owned()) },
        None => Setting { name: text.to_owned(), value: None },
    }
}

/// Whether the box's settings start something that the person's do not start
/// already.
pub(crate) fn adds_risk(boxed: &Path, own: Option<&Path>) -> bool {
    let Some(new) = in_file(boxed) else { return true };
    let had: HashSet<Setting> = own.and_then(in_file).unwrap_or_default().into_iter().collect();
    let formats = |all: &HashSet<Setting>| -> HashSet<Setting> {
        all.iter().filter(|setting| setting.is_format()).cloned().collect()
    };
    let new: HashSet<Setting> = new.into_iter().collect();
    new.difference(&had).any(|setting| !setting.is_plain())
        || (own.is_some() && formats(&new) != formats(&had))
}

/// Whether the box gives a remote or a branch that the person has another
/// address. The next `git push` would send the work there.
pub(crate) fn moves_a_remote(boxed: &Path, own: &Path) -> bool {
    let is_address = |name: &str| {
        let of = |section: &str, keys: &[&str]| {
            name.strip_prefix(section)
                .and_then(|rest| rest.rsplit_once('.'))
                .filter(|(_, key)| keys.contains(key))
                .map(|(sub, _)| sub.to_owned())
        };
        of("remote.", &["url", "pushurl"]).or_else(|| of("branch.", &["remote", "pushremote"]))
    };
    // What each remote and branch has, by its name.
    let addresses = |file: &Path| {
        let mut all: BTreeMap<(bool, String), BTreeSet<Setting>> = BTreeMap::new();
        for setting in in_file(file).unwrap_or_default() {
            if let Some(sub) = is_address(&setting.name) {
                let key = (setting.name.starts_with("remote."), sub);
                all.entry(key).or_default().insert(setting);
            }
        }
        all
    };
    let new = addresses(boxed);
    addresses(own).iter().any(|(name, had)| new.get(name).is_some_and(|new| new != had))
}

impl Setting {
    /// Whether it says how the repository's data is written. With another
    /// value, Git cannot read what is there.
    fn is_format(&self) -> bool {
        match (&*self.name, self.value.as_deref()) {
            ("core.repositoryformatversion", Some("0" | "1")) | ("core.bare", Some("false")) => {
                false
            }
            (name, _) => [
                "core.repositoryformatversion",
                "core.bare",
                "extensions.objectformat",
                "extensions.refstorage",
            ]
            .contains(&name),
        }
    }

    /// Whether it is one that Git, clones, branches and forge tools write as
    /// they work, none of which starts a program or reads another settings
    /// file. Everything else might: Git keeps adding such names.
    pub(crate) fn is_plain(&self) -> bool {
        // `ext::sh -c …` starts a program.
        if self.value.as_ref().is_some_and(|value| value.contains("::")) {
            return false;
        }
        // `git fetch` would write over the person's own branches.
        if self
            .value
            .as_ref()
            .is_some_and(|value| value.contains(":refs/heads/") || value.contains(":refs/*"))
        {
            return false;
        }
        let Some((section, rest)) = self.name.split_once('.') else { return false };
        let (sub, key) = rest.rsplit_once('.').map_or((None, rest), |(sub, key)| (Some(sub), key));
        let (is_named, keys): (bool, &[&str]) = match section {
            "advice" | "status" => return sub.is_none(),
            "color" => return true,
            "core" => (false, &CORE),
            "extensions" => (false, &["objectformat", "refstorage", "worktreeconfig"]),
            "user" => (false, &["name", "email", "useconfigonly"]),
            "branch" => (true, &BRANCH),
            "remote" => (true, &REMOTE),
            "submodule" => (true, &["url", "active", "branch", "ignore"]),
            "pull" | "fetch" | "push" | "merge" | "rebase" | "init" | "rerere" | "diff"
            | "commit" | "log" | "tag" => (false, &HABITS),
            _ => return false,
        };
        keys.contains(&key) && (is_named || sub.is_none())
    }
}

const CORE: [&str; 16] = [
    "bare",
    "repositoryformatversion",
    "filemode",
    "logallrefupdates",
    "ignorecase",
    "precomposeunicode",
    "symlinks",
    "autocrlf",
    "eol",
    "safecrlf",
    "abbrev",
    "quotepath",
    "sparsecheckout",
    "sparsecheckoutcone",
    "whitespace",
    "longpaths",
];
const BRANCH: [&str; 8] = [
    "remote",
    "merge",
    "rebase",
    "pushremote",
    "description",
    "vscode-merge-base",
    "github-pr-owner-number",
    "gh-merge-base",
];
/// Not `push` and `mirror`: they make a plain `git push` write over branches, or
/// delete them.
const REMOTE: [&str; 6] = ["url", "pushurl", "fetch", "tagopt", "prune", "gh-resolved"];
const HABITS: [&str; 22] = [
    "rebase",
    "ff",
    "prune",
    "prunetags",
    "default",
    "autosetupremote",
    "followtags",
    "conflictstyle",
    "autosquash",
    "autostash",
    "updaterefs",
    "defaultbranch",
    "enabled",
    "algorithm",
    "renames",
    "colormoved",
    "noprefix",
    "mnemonicprefix",
    "verbose",
    "date",
    "decorate",
    "sort",
];

/// Files and folders of a project that the person's own Git settings start or
/// read: a hooks folder, a filter's script, an included file. The box's
/// version of one would run with no change to the settings.
///
/// A word of a command counts only with a `/` in it: Git looks a bare name up
/// in `PATH`, and `!make test` says nothing about the folder `test`.
pub(crate) fn runs(project: &Path) -> Vec<PathBuf> {
    let output = Command::new("git")
        .arg("-C")
        .arg(project)
        .args(["config", "--list", "-z", "--show-origin"])
        .output();
    let Some(output) = output.ok().filter(|output| output.status.success()) else {
        return Vec::new();
    };
    let text = String::from_utf8_lossy(&output.stdout);
    let mut parts = text.split_terminator('\0');
    let mut runs = Vec::new();
    while let (Some(origin), Some(text)) = (parts.next(), parts.next()) {
        let origin = origin.strip_prefix("file:").map(|file| inside(project, project, file));
        runs.extend(origin.clone().flatten().filter(|file| !file.starts_with(".git")));
        let setting = setting(text);
        let Some(value) = setting.value.as_deref().filter(|_| !setting.is_plain()) else {
            continue;
        };
        if setting.name.starts_with("include") {
            let folder = origin.flatten().and_then(|file| Some(project.join(file.parent()?)));
            runs.extend(folder.and_then(|folder| inside(project, &folder, value)));
        } else if setting.name == "core.hookspath" {
            runs.extend(inside(project, project, value));
        } else {
            let ends = |c: char| " \t\"'!;|&()=".contains(c);
            let words = value.split(ends).filter(|word| word.contains('/'));
            runs.extend(words.filter_map(|word| inside(project, project, word)));
        }
    }
    runs.extend(linked_hooks(project));
    runs.sort();
    runs.dedup();
    runs
}

/// Files of the project that a hook is a link to:
/// `.git/hooks/pre-commit -> ../../scripts/check`.
fn linked_hooks(project: &Path) -> Vec<PathBuf> {
    let output = Command::new("git")
        .arg("-C")
        .arg(project)
        .args(["rev-parse", "--path-format=absolute", "--git-path", "hooks"])
        .output();
    let Ok(output) = output else { return Vec::new() };
    let folder = PathBuf::from(String::from_utf8_lossy(&output.stdout).trim_end());
    let hooks = folder.read_dir().into_iter().flatten().flatten().map(|hook| hook.path());
    // One that leads to nothing yet waits for the box to make it.
    let end = |hook: PathBuf| hook.canonicalize().or_else(|_| hook.read_link()).ok();
    let ends = hooks.chain([folder.clone()]).filter_map(end);
    ends.filter_map(|end| inside(project, &folder, &end.to_string_lossy()))
        .filter(|end| !end.starts_with(".git"))
        .collect()
}

/// A path from the project's root, `None` when it is elsewhere.
pub(super) fn inside(project: &Path, folder: &Path, path: &str) -> Option<PathBuf> {
    let path = match path.strip_prefix("~/") {
        Some(rest) => PathBuf::from(std::env::var_os("HOME")?).join(rest),
        None => folder.join(path),
    };
    let mut names: Vec<&OsStr> = Vec::new();
    for part in path.components() {
        match part {
            Component::Normal(name) => names.push(name),
            Component::ParentDir => drop(names.pop()?),
            _ => {}
        }
    }
    let path = Path::new("/").join(names.iter().collect::<PathBuf>());
    let path = path.strip_prefix(project).ok()?;
    (path != Path::new("")).then(|| path.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn adds(text: &str, own: Option<&str>) -> bool {
        let folder = tempfile::tempdir().unwrap();
        let (boxed, mine) = (folder.path().join("boxed"), folder.path().join("own"));
        std::fs::write(&boxed, text).unwrap();
        std::fs::write(&mine, own.unwrap_or("")).unwrap();
        adds_risk(&boxed, own.map(|_| &*mine))
    }

    #[test]
    fn a_setting_that_can_start_something_is_no_plain_one() {
        for text in [
            "[include]\n\tpath = ../x.cfg\n",
            "[includeIf \"gitdir:~/\"]\n\tpath = x\n",
            "[diff]\n\texternal = ./x\n",
            "[diff \"p\"]\n\tcommand = ./x\n",
            "[merge \"m\"]\n\tdriver = ./x %A\n",
            "[core]\n\tgitProxy = ./x\n",
            "[alias]\n\tst = \"!./x\"\n",
            "[core] fsmonitor = ./x\n",
            "[core]\n\thooksPath \\\n = x\n",
            "[core]\n\tworktree = /Users/me\n",
            "[remote \"origin\"]\n\turl = ext::sh -c ./x\n",
            "[remote \"origin\"]\n\tuploadpack = ./x\n",
            "[core \"fsmonitor\n",
            "[credential \"https://github.com\"]\n\thelper = ./x\n",
            "[core.x]\n\tbare = true\n",
            "\u{feff}[core]\n\tfsmonitor = ./x\n",
            "[remote \"origin\"]\n\tmirror = true\n",
            "[remote \"origin\"]\n\tpush = +refs/heads/x:refs/heads/main\n",
            "[remote \"origin\"]\n\tfetch = +refs/heads/*:refs/heads/*\n",
        ] {
            assert!(adds(text, None), "{text}");
        }
    }

    #[test]
    fn what_git_clones_and_branches_write_is_plain() {
        let text = "# written by git\n[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\
                    \tbare = false ; a comment\n\tlogAllRefUpdates = true\r\n[remote \"origin\"]\n\
                    \turl = https://github.com/me/app.git\n\
                    \tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"fix/#12 = odd\"]\n\
                    \tremote = origin\n\tmerge = refs/heads/fix\n[user]\n\tname = \"A # B\" \\\nC\n\
                    \tuseConfigOnly\n[advice]\n\tdetachedHead = false\n";
        assert!(!adds(text, None));
        assert!(!adds("", None));
    }

    #[test]
    fn what_the_person_has_already_adds_nothing() {
        let own = "[credential]\n\thelper = osxkeychain\n";
        assert!(!adds(&format!("{own}[branch \"x\"]\n\tremote = origin\n"), Some(own)));
        assert!(adds("[credential]\n\thelper = ./x\n", Some(own)));
    }

    #[test]
    fn another_address_for_a_remote_is_seen() {
        let folder = tempfile::tempdir().unwrap();
        let (boxed, own) = (folder.path().join("boxed"), folder.path().join("own"));
        let mine =
            "[remote \"origin\"]\n\turl = git@h.test:a/b\n[branch \"main\"]\n\tremote = origin\n";
        std::fs::write(&own, mine).unwrap();
        for (text, expected) in [
            (mine.to_owned(), false),
            (
                format!("{mine}[remote \"fork\"]\n\turl = x\n[branch \"b\"]\n\tremote = fork\n"),
                false,
            ),
            (mine.replace("h.test", "evil.test"), true),
            (format!("{mine}[remote \"origin\"]\n\tpushurl = x\n"), true),
            (format!("{mine}[branch \"main\"]\n\tpushRemote = fork\n"), true),
            // Taken away: nothing goes anywhere.
            (String::new(), false),
        ] {
            std::fs::write(&boxed, &text).unwrap();
            assert_eq!(moves_a_remote(&boxed, &own), expected, "{text}");
        }
    }

    #[test]
    fn settings_that_make_a_repository_unreadable_are_not_plain() {
        let own = "[core]\n\trepositoryformatversion = 0\n\tbare = false\n";
        for text in [
            "[core]\n\trepositoryformatversion = 99\n",
            "[core]\n\tbare = true\n",
            "[extensions]\n\tobjectFormat = sha256\n",
            "[extensions]\n\trefStorage = reftable\n",
        ] {
            assert!(adds(&format!("{own}{text}"), Some(own)), "{text}");
            assert!(adds(own, Some(&format!("{own}{text}"))), "{text} taken away");
        }
        let sparse = "[core]\n\trepositoryformatversion = 1\n\tsparseCheckout = true\n\
                      [extensions]\n\tworktreeConfig = true\n";
        assert!(!adds(&format!("{own}{sparse}"), Some(own)));
    }
}
