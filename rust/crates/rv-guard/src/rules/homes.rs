//! Commands that take away or change a place nothing brings back: `/`, the
//! home folder and what holds it, settings files directly in it, the project
//! itself and its `.git`, system folders and disks.
//!
//! Everything else outside the project runs and is logged. The list is
//! point 3 of the stop-list decision.

use std::path::{Path, PathBuf};

use rv_core::{Hit, RuleId, Severity, ToolCall};
use rv_shell::Run;

use crate::touches::{Act, Landing, Touch, landings, touches};
use crate::{Around, judge::Found, places};

const SYSTEM: [&str; 10] = [
    "/etc",
    "/usr",
    "/bin",
    "/sbin",
    "/System",
    "/Library",
    "/private/etc",
    "/var/db",
    "/private/var/db",
    "/boot",
];

/// The rule for the home folder itself, a folder above it, or the system's.
pub(crate) const DELETES_HOME: &str = "rv.homes:delete-home-or-system";

/// Folders in the home folder that start or unlock things, next to
/// everything whose name starts with a dot.
const STARTS_THINGS: [&str; 4] = [
    "Library/LaunchAgents",
    "Library/LaunchDaemons",
    "Library/Keychains",
    "Library/Application Support/Claude",
];

/// Folders with a dot in front where programs, agents too, keep what they can
/// make again. What is in them is free.
const FREE: [&str; 6] = [
    ".cache",
    ".Trash",
    ".local/share/Trash",
    ".claude/projects",
    ".claude/plans",
    ".claude/todos",
];

/// Settings by the end of their path, for a start that rv does not know:
/// `$D/.zshrc`.
const SETTINGS: [&str; 33] = [
    ".zshrc",
    ".zshenv",
    ".zprofile",
    ".zlogin",
    ".zlogout",
    ".bashrc",
    ".bash_profile",
    ".bash_login",
    ".bash_logout",
    ".profile",
    ".inputrc",
    ".gitconfig",
    ".netrc",
    ".npmrc",
    ".pypirc",
    ".curlrc",
    ".ssh",
    ".gnupg",
    ".aws",
    ".kube",
    ".docker",
    ".local/bin",
    ".config/fish",
    ".config/git",
    ".config/gh",
    ".config/autostart",
    ".config/systemd",
    ".config/environment.d",
    ".claude.json",
    ".claude/settings.json",
    ".claude/settings.local.json",
    "library/launchagents",
    "library/keychains",
];

/// Devices that only take text in or throw it away.
const HARMLESS_DEVICES: [&str; 8] = ["null", "zero", "full", "std", "tty", "pts", "fd", "shm"];

/// A command that writes to, moves or deletes one of those places.
#[must_use]
pub fn on_run(run: &Run, call: &ToolCall, around: &Around) -> Vec<Found> {
    if run.is_elsewhere() {
        return Vec::new();
    }
    let why = touches(run).iter().find_map(|touch| kept(touch, run, call, around));
    why.map(|why| why.found(run.line())).into_iter().collect()
}

/// A write by the agent's own file tool, to the same places.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    let named = places::of_file(path, call, around);
    let landing = Landing { real: places::real(&named), named, sweeps: false, follows: true };
    let why = kept_place(&landing, Act::Write, call, around);
    why.map(|why| why.found(path.display().to_string())).into_iter().collect()
}

/// Why a place is kept.
pub(crate) enum Why {
    /// `/`, the home folder, or what holds it.
    Home(Act, String),
    /// The project, or the folder the command runs in.
    Project(PathBuf),
    /// The folder where Git keeps the project's history.
    Git(PathBuf),
    /// Every temporary file at once.
    Temporary(PathBuf),
    /// A system folder or a disk.
    System(Act, PathBuf),
    /// Settings in the home folder.
    Settings(PathBuf),
}

/// Why this touch must not happen, if it must not.
pub(crate) fn kept(touch: &Touch, run: &Run, call: &ToolCall, around: &Around) -> Option<Why> {
    if let Some(landings) = landings(touch, run, call, around) {
        return landings.iter().find_map(|landing| kept_place(landing, touch.act, call, around));
    }
    if touch.act == Act::Own {
        return None;
    }
    // Part of the path is unknown. Its start or its end may still say enough:
    // `~/.config/$APP/x`, `$D/.zshrc`.
    let text = touch.word.text.as_str();
    let start = text.find(['$', '`', '*', '?', '[']).and_then(|at| text.get(..at));
    let start = start.and_then(|start| start.rsplit_once('/')).filter(|(s, _)| !s.is_empty());
    let known = start.and_then(|(folder, _)| places::of_word(folder, run, call, around));
    if let Some(folder) = known {
        let landing =
            Landing { real: places::real(&folder), named: folder, sweeps: false, follows: true };
        if let Some(why) = kept_place(&landing, Act::Write, call, around) {
            return Some(why);
        }
    }
    let end = text.rfind(['$', '`', '*', '?', ']', '}', ')']).and_then(|at| text.get(at..))?;
    let end = end.split_once('/')?.1;
    is_settings(Path::new(end)).then(|| Why::Settings(PathBuf::from(text)))
}

pub(crate) fn kept_place(
    landing: &Landing,
    act: Act,
    call: &ToolCall,
    around: &Around,
) -> Option<Why> {
    let Landing { named, real, sweeps, .. } = landing;
    let one = |place: &Path| why(place, act, *sweeps, call, around);
    one(named).or_else(|| (real != named).then(|| one(real)).flatten())
}

fn why(place: &Path, act: Act, sweeps: bool, call: &ToolCall, around: &Around) -> Option<Why> {
    let is_in = places::is_in;
    let takes = matches!(act, Act::Delete | Act::Move);
    if act != Act::Write && is_in(&around.home, place) {
        let own = place == around.home;
        let named = if own { "your home folder".to_owned() } else { place.display().to_string() };
        return Some(Why::Home(act, named));
    }
    let project = around.project.as_deref();
    if takes && project.is_some_and(|project| is_in(project, place)) {
        return Some(Why::Project(place.to_owned()));
    }
    let inside = project.filter(|project| is_in(place, project));
    let temporary = places::depth_in_temp(place).filter(|_| !is_in(place, &around.home));
    if act != Act::Own && (inside.is_some() || temporary.is_none()) && in_git_folder(place, act) {
        return Some(Why::Git(place.to_owned()));
    }
    match temporary {
        Some(0) if takes => return Some(Why::Temporary(place.to_owned())),
        Some(_) => return None,
        None => {}
    }
    let cwd = call.cwd.as_deref().filter(|cwd| takes && !(sweeps && *cwd == place));
    if cwd.is_some_and(|cwd| is_in(cwd, place)) {
        return Some(Why::Project(place.to_owned()));
    }
    // A project may sit in `~/.dotfiles` or `/usr/src/app`; working on it is
    // the point. `~/.ssh` does not become one by `git init`.
    let own = |project: &Path| {
        below_a_home(project, around)
            .is_none_or(|rest| !rest.as_os_str().is_empty() && !is_settings(&rest))
    };
    if inside.is_some_and(own) {
        return None;
    }
    let device = |name: &str| !HARMLESS_DEVICES.iter().any(|harmless| name.starts_with(harmless));
    let disk = place.strip_prefix("/dev").ok().and_then(Path::to_str).is_some_and(device);
    if disk || SYSTEM.iter().any(|system| is_in(place, Path::new(system))) {
        return Some(Why::System(act, place.to_owned()));
    }
    let rest = below_a_home(place, around)?;
    if rest.as_os_str().is_empty() {
        return (act != Act::Write).then(|| Why::Home(act, place.display().to_string()));
    }
    let hidden = rest.to_str().is_some_and(|rest| rest.starts_with('.'));
    let free = FREE.iter().any(|free| rest != Path::new(free) && is_in(&rest, Path::new(free)));
    let starts = STARTS_THINGS.iter().any(|folder| is_in(&rest, Path::new(folder)));
    (act != Act::Own && (hidden && !free || starts)).then(|| Why::Settings(place.to_owned()))
}

/// The rest of a path in somebody's home folder, not only this person's.
fn below_a_home(place: &Path, around: &Around) -> Option<PathBuf> {
    let after = |count: usize| place.components().skip(count).collect::<PathBuf>();
    if places::is_in(place, &around.home) {
        return Some(after(around.home.components().count()));
    }
    let mut parts = place.components().skip(1).filter_map(|part| part.as_os_str().to_str());
    match (parts.next()?, parts.next()) {
        ("root", _) => Some(after(2)),
        (homes, Some(name)) if name != "Shared" => {
            ["Users", "home"].iter().any(|h| homes.eq_ignore_ascii_case(h)).then(|| after(3))
        }
        _ => None,
    }
}

/// Whether a path names a settings or startup place of a home folder.
fn is_settings(rest: &Path) -> bool {
    let may_be = |part: &str| part.starts_with('.') || part.eq_ignore_ascii_case("library");
    if !rest.iter().filter_map(|part| part.to_str()).any(may_be) {
        return false;
    }
    let rest = format!("/{}/", rest.display()).to_lowercase();
    SETTINGS.iter().any(|settings| rest.contains(&format!("/{settings}/")))
}

/// Whether a path is in a `.git` folder. Git itself asks people to delete a
/// lock it left behind, and `info/exclude` is there to be written.
fn in_git_folder(place: &Path, act: Act) -> bool {
    let mut rest = place.components().skip_while(|part| part.as_os_str() != ".git");
    if rest.next().is_none() {
        return false;
    }
    let rest: PathBuf = rest.collect();
    let lock = act == Act::Delete && rest.extension().is_some_and(|end| end == "lock");
    let own = ["info/exclude", "COMMIT_EDITMSG"].iter().any(|file| rest == Path::new(file));
    !(lock || own && act == Act::Write)
}

impl Why {
    fn found(self, part: String) -> Found {
        let verb = |act| match act {
            Act::Write => "changes",
            Act::Delete => "deletes",
            Act::Move => "moves away",
            Act::Own => "changes who may use everything in",
        };
        let name_it = "name the folder in the project you mean, like rm -rf ./build";
        let leave_it = "write to a file in the project, or ask the person to make this change";
        let (rule, severity, harm, instead) = match self {
            Self::Home(act, place) => {
                (DELETES_HOME, Severity::Critical, format!("{} {place}", verb(act)), name_it)
            }
            Self::Project(place) => (
                "rv.homes:delete-project",
                Severity::Critical,
                format!("deletes the whole project, {}", place.display()),
                name_it,
            ),
            Self::Git(place) => (
                "rv.homes:change-git-folder",
                Severity::Critical,
                format!("changes {}, where Git keeps this project's history", place.display()),
                "use a git command",
            ),
            Self::Temporary(place) => (
                "rv.homes:delete-temporary",
                Severity::High,
                format!("deletes everything in {}, also what other programs use", place.display()),
                "name the folder you made, like rm -rf /tmp/build",
            ),
            Self::System(act, place) => (
                "rv.homes:change-system",
                Severity::Critical,
                format!("{} {}, which belongs to the system", verb(act), place.display()),
                leave_it,
            ),
            Self::Settings(place) => (
                "rv.homes:change-settings",
                Severity::High,
                format!("changes {}, a settings file in the home folder", place.display()),
                leave_it,
            ),
        };
        Found {
            yours_to_run: severity != Severity::Critical,
            hit: Hit { rule: RuleId::fixed(rule), severity, part, let_go: None },
            harm,
            instead: Some(instead.to_owned()),
            instead_note: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use rv_core::{CallKind, Config, Host};

    use super::*;

    fn around() -> (Around, ToolCall) {
        let around = Around {
            config: Config::default(),
            home: "/Users/ann".into(),
            rv_root: "/Users/ann/.rv2".into(),
            project: Some("/Users/ann/work/app".into()),
        };
        let call = ToolCall {
            host: Host::Claude,
            session: None,
            cwd: Some("/Users/ann/work/app".into()),
            kind: CallKind::Shell(String::new()),
        };
        (around, call)
    }

    fn stops(command: &str) -> bool {
        let (around, call) = around();
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        reading.runs.iter().any(|run| !on_run(run, &call, &around).is_empty())
    }

    #[test]
    fn taking_away_a_kept_place_stops_however_it_is_spelled() {
        for command in [
            "rm -r ~",
            "rm -r $HOME/",
            "rm -r ../..",
            "cd ../.. && rm -r .",
            "cd ~ && rm -r *//..",
            "rm -r /Users",
            "rm -r /users/ANN",
            "rm -r /home/bob",
            "rm -r /*",
            "rm -r .",
            "rm -r *",
            "rm -r ../app",
            "rm -r .git",
            "rm -r /tmp/*",
            "mv ~ /tmp/x",
            "mv .git old",
            "sudo rm /etc/hosts",
            "sudo chown -R me /usr/local",
            "chmod -R 777 ~",
            "rsync -a --delete a/ ~",
        ] {
            assert!(stops(command), "{command}");
        }
    }

    #[test]
    fn writing_settings_and_system_files_stops() {
        for command in [
            "echo x >> ~/.zshrc",
            "echo x > $HOME/.config/fish/conf.d/x.fish",
            "echo x > $D/.zshrc",
            "echo x >> \"$(dirname ~/x)/.ssh/authorized_keys\"",
            "echo x > ~/.config/$APP/x",
            "echo x > /Users/bob/.bashrc",
            "cp .zshrc ~/",
            "cp a b ~/.local/bin/",
            "ln -sf /tmp/x ~/Library/LaunchAgents/x.plist",
            "sudo tee /etc/hosts < x",
            "cat x > /dev/disk4",
            "sed -i 's/a/b/' ~/.bashrc",
            "echo x > .git/hooks/pre-commit",
            "tar -xf x.tgz -C /usr/local",
        ] {
            assert!(stops(command), "{command}");
        }
    }

    #[test]
    fn everything_else_runs() {
        for command in [
            "rm -r build",
            "rm -r ~/old",
            "cd /tmp && rm -r x",
            "rm -r $DIR",
            "rm -f .git/index.lock",
            "echo .env >> .git/info/exclude",
            "mv x ~/.Trash/",
            "rm -r ~/.cache/pip",
            "cp report.pdf ~/",
            "cp -r docs ~/work/other",
            "make > ~/notes.txt 2>&1",
            "echo x > /dev/tty",
            "echo x > /dev/null",
            "cat ~/.zshrc > zshrc.txt",
            "chmod 600 ~/.ssh/config",
            "chmod -R u+w build",
            "ssh host 'echo x >> ~/.bashrc'",
            "mkdir -p ~/.config/app",
            "ls ~",
        ] {
            assert!(!stops(command), "{command}");
        }
    }

    #[test]
    fn a_file_tool_is_held_to_the_same() {
        let (around, call) = around();
        let stops = |path: &str| !on_write(Path::new(path), &call, &around).is_empty();
        assert!(stops("/Users/ann/.zshrc") && stops("~/.gitconfig") && stops("/etc/hosts"));
        assert!(stops(".git/config"));
        assert!(!stops("src/main.rs") && !stops("/Users/ann/.claude/plans/x.md"));
        assert!(!stops("/Users/ann/other/x") && !stops("/tmp/x"));
    }

    #[test]
    fn a_project_may_be_a_folder_of_settings() {
        let (mut around, mut call) = around();
        around.project = Some("/Users/ann/.dotfiles".into());
        call.cwd = around.project.clone();
        assert!(on_write(Path::new("zshrc"), &call, &around).is_empty());
        assert!(!on_write(Path::new("../.zshrc"), &call, &around).is_empty());
        around.project = Some("/Users/ann/.ssh".into());
        assert!(!on_write(Path::new("/Users/ann/.ssh/config"), &call, &around).is_empty());
    }
}
