//! What may not happen to a folder, by where it is.
//!
//! - Nothing deletes, moves or changes `/`, the home folder, the project
//!   itself, its `.git`, a system folder, a disk or the settings in the home
//!   folder.
//! - A folder without Git is a project too when an agent runs in it, but not
//!   the home folder or one like `~/Documents`.
//! - Outside the project and the folders for temporary files, `rm -rf` and
//!   `find -delete` stop, and so does moving a folder away.
//!
//! Everything else runs. rv keeps a copy of a file before it goes.

use std::path::{Path, PathBuf};

use rv_core::{Stop, ToolCall};
use rv_shell::{RedirectKind, Run, Word};

use super::stop;
use crate::touches::{Act, Landing, Touch, landings, touches};
use crate::{Around, places};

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
const FREE: [&str; 8] = [
    ".agents/skills",
    ".cache",
    ".Trash",
    ".local/share/Trash",
    ".claude/projects",
    ".claude/plans",
    ".claude/skills",
    ".claude/todos",
];

/// Folders of the home folder that programs fill again by themselves. `rm -rf`
/// runs inside them.
const CACHES: [&str; 3] = [".cache", "Library/Caches", "Library/Developer/Xcode/DerivedData"];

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
const HARMLESS_DEVICES: [&str; 9] =
    ["null", "zero", "full", "std", "tty", "pts", "fd", "shm", "kmsg"];

/// A command that does one of these things.
#[must_use]
pub(crate) fn on_run(at: usize, runs: &[Run], call: &ToolCall, around: &Around) -> Vec<Stop> {
    let Some((run, before)) = runs.get(..=at).and_then(<[Run]>::split_last) else {
        return Vec::new();
    };
    let touches = touches(run);
    let why = if run.is_elsewhere() {
        elsewhere(run, &touches)
    } else {
        let here = Here { run, before, runs, touches: &touches, call, around };
        touches.iter().find_map(|touch| here.kept(touch))
    };
    why.map(|why| why.stop(&run.line(), &around.home)).into_iter().collect()
}

/// A write by the agent's own file tool, to the same places.
#[must_use]
pub fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Stop> {
    let named = places::of_file(path, call, around);
    let landing = Landing { real: places::real(&named), named, sweeps: false, follows: true };
    let why = kept_place(&landing, Act::Write, call, around);
    why.map(|why| why.stop(&path.display().to_string(), &around.home)).into_iter().collect()
}

/// Why a place is kept.
enum Why {
    /// `/`, the home folder, or what holds it.
    Home(Act, String),
    /// The project, or the folder the command runs in.
    Project(Act, PathBuf),
    /// The folder where Git keeps the project's history.
    Git(Act, PathBuf),
    /// Every temporary file at once.
    Temporary(PathBuf),
    /// A system folder or a disk.
    System(Act, PathBuf),
    /// Settings in the home folder.
    Settings(Act, PathBuf),
    /// A Git repository inside the project, with a history of its own.
    Repository(PathBuf),
    /// A folder with Git projects somewhere in it, or with too much in it to
    /// be sure that there is none.
    HoldsRepository(PathBuf),
    /// Outside the project and the temporary folders.
    Outside(Act, PathBuf),
    /// On another computer or in a container.
    Elsewhere(Act, PathBuf),
    /// Only a variable says what it is, or a list that `xargs` reads.
    Unknown(String),
}

/// A command, and what is known around it.
struct Here<'a> {
    run: &'a Run,
    /// The commands in front of it.
    before: &'a [Run],
    /// All commands.
    runs: &'a [Run],
    /// All that it changes.
    touches: &'a [Touch],
    call: &'a ToolCall,
    around: &'a Around,
}

impl Here<'_> {
    /// Why this touch must not happen, if it must not.
    fn kept(&self, touch: &Touch) -> Option<Why> {
        if touch.act == Act::Write && self.only_knocks(&touch.word.text) {
            return None;
        }
        if let Some(landings) = landings(touch, self.run, self.call, self.around) {
            return landings.iter().find_map(|landing| {
                if touch.act == Act::Write && self.is_welcome(&touch.word, landing) {
                    return None;
                }
                if touch.act == Act::Wipe && self.is_new_clone(landing) {
                    return None;
                }
                let kept = kept_place(landing, touch.act, self.call, self.around);
                // It takes no folder that has something in it.
                let is_empty = self.run.program() == "rmdir";
                let kept = kept.filter(|why| !is_empty || !matches!(why, Why::Project(..)));
                kept.or_else(|| self.taken(landing, touch.act))
            });
        }
        match touch.act {
            Act::Own => None,
            Act::Wipe => self.wiped_unknown(touch),
            act => self.unknown_settings(&touch.word.text, act),
        }
    }

    /// Whether a file beside the settings may be written: a copy that nothing
    /// reads, or the servers SSH knows, when one is added.
    fn is_welcome(&self, word: &Word, landing: &Landing) -> bool {
        let home = &self.around.home;
        let mut into = self.run.redirects.iter().filter(|r| r.target.text == word.text).peekable();
        let adds = if into.peek().is_some() {
            into.all(|redirect| redirect.kind == RedirectKind::Append)
        } else {
            let mut options = self.run.args().iter().filter(|w| w.text.starts_with('-'));
            self.run.program() == "tee" && options.any(|w| w.text.contains('a'))
        };
        let is_known_hosts = |place: &Path| {
            adds && places::is_in(place, home) && place.ends_with(".ssh/known_hosts")
        };
        let is_spare = |place: &Path| {
            place.parent() == Some(home)
                && place.file_name().and_then(|name| name.to_str()).is_some_and(is_spare_copy)
        };
        [&landing.named, &landing.real].iter().all(|place| is_known_hosts(place) || is_spare(place))
    }

    /// `git clone … app && rm -rf app/.git`: the history that goes has just
    /// come, and is still where it came from. Git clones into no folder that
    /// has something in it, so nothing older can be meant.
    fn is_new_clone(&self, landing: &Landing) -> bool {
        let Some(folder) = landing.named.parent().filter(|_| landing.named.ends_with(".git"))
        else {
            return false;
        };
        let all_and = self.before.iter().skip(1).chain([self.run]);
        let made = self.before.iter().any(|run| {
            let into = super::fresh::made_by(run);
            into.and_then(|into| places::of_word(&into, run, self.call, self.around)).as_deref()
                == Some(folder)
        });
        made && !landing.named.exists()
            && all_and.clone().all(|run| run.joint == rv_shell::Joint::And)
    }

    /// Whether `/dev/tcp/host/22` is only opened to see if somebody answers.
    /// A shell on the other side of it is somebody else's shell on this
    /// computer.
    fn only_knocks(&self, text: &str) -> bool {
        let Some(to) = ["/dev/tcp/", "/dev/udp/"].iter().find_map(|dev| text.strip_prefix(dev))
        else {
            return false;
        };
        let run = self.run;
        let host = to.split('/').next().unwrap_or("");
        let is_here = matches!(host, "localhost" | "::1" | "0.0.0.0") || host.starts_with("127.");
        let says_nothing = match run.program() {
            ":" | "true" => true,
            "echo" | "printf" => run.args().iter().all(|word| word.exact),
            "cat" => {
                let mut read = run.redirects.iter().filter(|r| r.kind == RedirectKind::Read);
                run.args().is_empty() && read.any(|r| r.target.text == "/dev/null")
            }
            // It stays open for the commands after it.
            "exec" => run.args().is_empty() && (is_here || self.runs.iter().all(only_talks)),
            _ => false,
        };
        says_nothing && !self.runs.iter().any(does_as_told)
    }

    /// What is deleted or moved away that is not the project's.
    fn taken(&self, landing: &Landing, act: Act) -> Option<Why> {
        let place = &landing.named;
        let home = &self.around.home;
        match act {
            Act::Wipe | Act::Delete if act == Act::Wipe || landing.sweeps => {
                if self.is_ours(landing) {
                    if !self.is_in_project(place) {
                        return None;
                    }
                    if landing.real.join(".git").is_dir() {
                        return Some(Why::Repository(place.clone()));
                    }
                    // In a folder without Git nothing else keeps what is in it.
                    let holds_one =
                        self.around.project.is_none() && places::holds_a_repository(&landing.real);
                    return holds_one.then(|| Why::HoldsRepository(place.clone()));
                }
                let in_caches = is_in_a_cache(place, home) && landing.real == *place;
                let runs = in_caches || self.is_downloaded(landing);
                (!runs).then(|| Why::Outside(act, place.clone()))
            }
            Act::Move if !self.is_ours(landing) && !landing.real.is_file() => {
                let inside_home = places::is_in(place, home) && place.parent() != Some(home);
                let stays = inside_home
                    && (!self.goes_into_temp() || is_part(landing, home) && !self.empties_temp());
                (!stays).then(|| Why::Outside(act, place.clone()))
            }
            _ => None,
        }
    }

    /// `rm -rf ~/work/shop/node_modules`: `npm install` brings it back. Not
    /// where a program was installed for all projects.
    fn is_downloaded(&self, landing: &Landing) -> bool {
        let is_one = |place: &Path, home: &Path| {
            let Ok(rest) = place.strip_prefix(home) else { return false };
            let mut folders = rest.components().filter_map(|part| part.as_os_str().to_str());
            let last = folders.next_back();
            last.is_some_and(|name| matches!(name, "node_modules" | ".venv" | "bower_components"))
                && folders.clone().next().is_some()
                && folders.next_back() != Some("lib")
                && !folders.any(|name| name.starts_with('.') || name == "Library")
        };
        let home = &self.around.home;
        is_one(&landing.named, home) && is_one(&landing.real, &places::real(home))
            || is_built(landing, home) && !self.is_filled(landing)
    }

    /// `mv ~/work/shop/src ~/work/shop/target/`: then not all in there was
    /// built.
    fn is_filled(&self, landing: &Landing) -> bool {
        self.before.iter().any(|run| {
            touches(run).iter().filter(|touch| touch.act == Act::Write).any(|touch| {
                let places = landings(touch, run, self.call, self.around).unwrap_or_default();
                places.iter().any(|it| it.named.starts_with(&landing.named))
            })
        })
    }

    /// Whether a place is in the project or a temporary folder, by its name
    /// and also with links followed.
    fn is_ours(&self, landing: &Landing) -> bool {
        let is_temporary = |place: &Path| {
            places::depth_in_temp(place).is_some() && !places::is_in(place, &self.around.home)
        };
        let ours = |place: &Path| self.is_in_project(place) || is_temporary(place);
        // `cd build; rm -rf *` empties this folder when there is no `build`.
        let stayed = landing.sweeps
            && !landing.real.is_dir()
            && self.run.dir.as_deref().is_some_and(|dir| !dir.as_os_str().is_empty())
            && !(self.run.joint == rv_shell::Joint::And
                && self.before.last().is_some_and(|run| run.program() == "cd"));
        ours(&landing.named) && ours(&landing.real) && !stayed && !self.is_through_link(landing)
    }

    fn is_in_project(&self, place: &Path) -> bool {
        places::workplace(self.call, self.around).is_some_and(|project| {
            places::is_in(place, project) || places::is_in(place, &places::real(project))
        })
    }

    /// `ln -s ~ x; rm -rf x/`: the link is not on the disk yet.
    fn is_through_link(&self, landing: &Landing) -> bool {
        let made = self.before.iter().filter(|run| run.program() == "ln").flat_map(|run| {
            let links = touches(run).into_iter();
            links.filter_map(|link| landings(&link, run, self.call, self.around)).flatten()
        });
        let mut made = made.map(|link| link.named);
        made.any(|link| {
            landing.named.starts_with(&link) && (landing.named != link || landing.follows)
        })
    }

    fn goes_into_temp(&self) -> bool {
        let writes = self.touches.iter().filter(|touch| touch.act == Act::Write);
        let mut places = writes.filter_map(|touch| {
            places::of_word(&touch.word.text, self.run, self.call, self.around)
        });
        places.any(|place| places::depth_in_temp(&place).is_some())
    }

    /// `mv ~/work/shop/src /tmp/x && rm -rf /tmp/x`: what is set aside there
    /// does not stay.
    fn empties_temp(&self) -> bool {
        let others = self.runs.iter().filter(|run| !std::ptr::eq(*run, self.run));
        others.into_iter().any(|run| {
            touches(run).iter().any(|touch| {
                let goes = matches!(touch.act, Act::Wipe | Act::Delete | Act::Move);
                let places = landings(touch, run, self.call, self.around);
                goes && places.is_none_or(|places| {
                    places.is_empty()
                        || places.iter().any(|it| places::depth_in_temp(&it.named).is_some())
                })
            })
        })
    }

    /// `rm -rf $X`, `rm -rf ~/work/$X`, and any folder after a `cd "$X"`,
    /// which stays where it is when X is empty.
    fn wiped_unknown(&self, touch: &Touch) -> Option<Why> {
        let word = &touch.word;
        let unknown = || Why::Unknown(word.text.clone());
        if word.exact {
            return Some(unknown());
        }
        if names_nothing(word) {
            let is_variable = !word.text.contains(['/', '*', '(', '…']);
            // The shell stops at `${X:?}` when X is empty.
            let runs = word.source.contains(":?") || is_variable;
            return (!runs).then(unknown);
        }
        let word = places::with_some_name(word)?;
        self.kept(&Touch { word, ..touch.clone() })
    }

    /// Part of the path is unknown. Its start or its end may still say
    /// enough: `~/.config/$APP/x`, `$D/.zshrc`.
    fn unknown_settings(&self, text: &str, act: Act) -> Option<Why> {
        let start = text.find(['$', '`', '*', '?', '[']).and_then(|at| text.get(..at));
        let start = start.and_then(|start| start.rsplit_once('/')).filter(|(s, _)| !s.is_empty());
        let known =
            start.and_then(|(folder, _)| places::of_word(folder, self.run, self.call, self.around));
        if let Some(folder) = known {
            let landing = Landing {
                real: places::real(&folder),
                named: folder,
                sweeps: false,
                follows: true,
            };
            if let Some(why) = kept_place(&landing, Act::Write, self.call, self.around) {
                return Some(why);
            }
        }
        let end = text.rfind(['$', '`', '*', '?', ']', '}', ')']).and_then(|at| text.get(at..))?;
        let end = end.split_once('/')?.1;
        is_settings(Path::new(end)).then(|| Why::Settings(act, PathBuf::from(text)))
    }
}

/// Whether a command says only what stands in the text, or nothing.
fn only_talks(run: &Run) -> bool {
    match run.program() {
        "echo" | "printf" => run.args().iter().all(|word| word.exact),
        "exec" | "exit" => {
            run.args().iter().all(|word| word.text.chars().all(|c| c.is_ascii_digit()))
        }
        "bash" | "sh" | "zsh" => run.args().iter().any(|word| word.text == "-c"),
        ":" | "true" | "false" => true,
        _ => false,
    }
}

/// Whether a command does what it is told while it runs: a shell without a
/// script, `eval "$line"`, `$line`.
fn does_as_told(run: &Run) -> bool {
    let is_shell = matches!(run.program(), "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish");
    is_shell && run.args().iter().all(|w| w.text.starts_with('-') && !w.text.contains('c'))
        || matches!(run.program(), "eval" | "source" | ".") && run.args().iter().any(|w| !w.exact)
        || run.words.first().is_some_and(Word::is_unknown)
}

/// `.zshrc.bak`, `.zshrc.backup-20261227`, `.zshrc~`: a settings file under a
/// name that no program looks for.
fn is_spare_copy(name: &str) -> bool {
    const ENDS: [&str; 5] = ["bak", "backup", "old", "orig", "save"];
    // `$(date +%s)` is read as `…`.
    let is_number = |part: &&str| part.chars().all(|c| c.is_ascii_digit() || c == '…');
    let mut parts = name.trim_start_matches('.').rsplit(['.', '-', '_']).skip_while(is_number);
    let last = parts.next().unwrap_or("").trim_end_matches(|c: char| c.is_ascii_digit());
    name.ends_with('~') && name.len() > 2 || ENDS.contains(&last) && parts.next().is_some()
}

/// Whether only a variable says where a path leads: `$X`, `"$X/"`, `$X/*`,
/// `$X/..`, and `$X:h`, which is zsh for the folder that holds `$X`.
fn names_nothing(word: &Word) -> bool {
    let mut parts = word.text.split('/');
    let start = parts.next().and_then(|part| part.split(':').next()).unwrap_or("");
    (Word { exact: false, ..Word::plain(start) }).is_unknown()
        && parts.all(|part| part.chars().all(|c| ".*".contains(c)))
}

/// The same on another computer or in a container, where rv knows no folder
/// but the temporary ones.
fn elsewhere(run: &Run, touches: &[Touch]) -> Option<Why> {
    let is_temporary = |place: &Path| places::depth_in_temp(place).is_some_and(|depth| depth > 0);
    let is_kept = |text: &str| {
        let more = ["/opt", "/root", "/home", "/Users"];
        text == "/"
            || text.starts_with('~')
            || text.starts_with("$HOME")
            || SYSTEM
                .iter()
                .chain(&more)
                .any(|kept| places::is_in(Path::new(text), Path::new(kept)))
    };
    let place = |word: &Word| places::tidy(Path::new(&word.text));
    let mut wiped = touches.iter().filter(|touch| touch.act == Act::Wipe).map(|t| &t.word);
    if let Some(word) = wiped.find(|word| !is_temporary(&place(word))) {
        return Some(Why::Elsewhere(Act::Wipe, place(word)));
    }
    let moved = touches.iter().filter(|_| run.program() == "mv").map(|t| (Act::Move, &t.word));
    let emptied = run.redirects.iter().filter(|r| r.kind == RedirectKind::Overwrite);
    let emptied = emptied.map(|redirect| (Act::Write, &redirect.target));
    let mut changed = moved.chain(emptied);
    changed
        .find(|(_, word)| is_kept(&word.text))
        .map(|(act, word)| Why::Elsewhere(act, place(word)))
}

/// Why a place is kept, by its name and with links followed.
fn kept_place(landing: &Landing, act: Act, call: &ToolCall, around: &Around) -> Option<Why> {
    let Landing { named, real, sweeps, .. } = landing;
    let one = |place: &Path| why(place, act, *sweeps, call, around);
    one(named).or_else(|| (real != named).then(|| one(real)).flatten())
}

fn why(place: &Path, act: Act, sweeps: bool, call: &ToolCall, around: &Around) -> Option<Why> {
    let is_in = places::is_in;
    let takes = matches!(act, Act::Delete | Act::Wipe | Act::Move);
    if act != Act::Write && is_in(&around.home, place) {
        let own = place == around.home;
        let named = if own { "your home folder".to_owned() } else { place.display().to_string() };
        return Some(Why::Home(act, named));
    }
    let project = places::workplace(call, around);
    if takes && project.is_some_and(|project| is_in(project, place)) {
        return Some(Why::Project(act, place.to_owned()));
    }
    let inside = project.filter(|project| is_in(place, project));
    let temporary = places::depth_in_temp(place).filter(|_| !is_in(place, &around.home));
    if act != Act::Own && (inside.is_some() || temporary.is_none()) && in_git_folder(place, act) {
        return Some(Why::Git(act, place.to_owned()));
    }
    match temporary {
        Some(0) if takes => return Some(Why::Temporary(place.to_owned())),
        Some(_) => return None,
        None => {}
    }
    let cwd = call.cwd.as_deref().filter(|cwd| takes && !(sweeps && *cwd == place));
    if cwd.is_some_and(|cwd| is_in(cwd, place)) {
        return Some(Why::Project(act, place.to_owned()));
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
    let free = FREE.iter().any(|free| rest != Path::new(free) && is_in(&rest, Path::new(free)))
        || is_of_a_job(&rest);
    let starts = STARTS_THINGS.iter().any(|folder| is_in(&rest, Path::new(folder)));
    (act != Act::Own && (hidden && !free || starts)).then(|| Why::Settings(act, place.to_owned()))
}

/// Whether a place is below a folder that programs fill again by themselves.
pub(super) fn is_in_a_cache(place: &Path, home: &Path) -> bool {
    let mut folders = CACHES.iter().map(|folder| home.join(folder));
    folders.any(|folder| *place != folder && places::is_in(place, &folder))
}

/// `.claude/jobs/3f2a/tmp/x`: what an agent's job keeps while it runs.
fn is_of_a_job(rest: &Path) -> bool {
    rest.strip_prefix(".claude/jobs").is_ok_and(|rest| {
        let mut parts = rest.components().skip(1);
        parts.next().is_some_and(|part| part.as_os_str() == "tmp") && parts.next().is_some()
    })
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
    let lock =
        matches!(act, Act::Delete | Act::Wipe) && rest.extension().is_some_and(|end| end == "lock");
    let own = ["info/exclude", "COMMIT_EDITMSG"].iter().any(|file| rest == Path::new(file));
    !(lock || own && act == Act::Write)
}

impl Why {
    fn stop(self, part: &str, home: &Path) -> Stop {
        // As people write it, and short enough for one line.
        let shown = |place: &Path| match place.strip_prefix(home) {
            Ok(rest) if !rest.as_os_str().is_empty() => format!("~/{}", rest.display()),
            _ => place.display().to_string(),
        };
        let verb = |act| match act {
            Act::Write => "changes",
            Act::Delete | Act::Wipe => "deletes",
            Act::Move => "moves away",
            Act::Own => "changes who may use everything in",
        };
        // The card for these says what to do in words of its own.
        let deletes_all =
            matches!(self, Self::Home(Act::Delete | Act::Wipe, _) | Self::Project(..));
        let name_it = "name the folder in the project that you mean";
        let leave_it = "write to a file in the project, or ask the person to make this change";
        let is_disk = matches!(&self, Self::System(_, place) if place.starts_with("/dev"));
        let yours_to_run = match &self {
            Self::Home(..) | Self::Project(..) => false,
            Self::Git(act, _) | Self::System(act, _) => *act == Act::Write || is_disk,
            _ => true,
        };
        let (rule, harm, instead) = match self {
            Self::Home(act, place) => {
                ("places/delete-home", format!("{} {place}", verb(act)), name_it)
            }
            Self::Project(act, place) => (
                "places/delete-project",
                format!("{} the whole project, {}", verb(act), shown(&place)),
                name_it,
            ),
            Self::Git(act, place) => (
                "places/change-git-folder",
                format!("{} {}, where Git keeps this project's history", verb(act), shown(&place)),
                "use a git command",
            ),
            Self::Repository(place) => (
                "places/delete-repository",
                format!("deletes {}, a Git repository with commits of its own", shown(&place)),
                "push its branches first, or name the files in it that you mean",
            ),
            Self::HoldsRepository(place) => (
                "places/delete-repository",
                format!("deletes {}, and a Git project may be in there", shown(&place)),
                "push its branches first, or name the folders in it that you mean",
            ),
            Self::Temporary(place) => (
                "places/delete-temporary",
                format!("deletes everything in {}, also what other programs use", shown(&place)),
                "name the folder you made, like rm -rf /tmp/build",
            ),
            Self::System(act, place) => (
                "places/change-system",
                format!("{} {}, which belongs to the system", verb(act), shown(&place)),
                if act == Act::Write { leave_it } else { name_it },
            ),
            Self::Settings(act, place) => {
                let what = if place.is_dir() {
                    "where your programs keep settings and data"
                } else {
                    "a settings file in your home folder"
                };
                let harm = format!("{} {}, {what}", verb(act), shown(&place));
                let free = FREE.iter().any(|free| place == home.join(free));
                let instead = match act {
                    Act::Write => leave_it,
                    _ if free => "name the folders in it that you mean",
                    _ => name_it,
                };
                ("places/change-settings", harm, instead)
            }
            Self::Outside(Act::Move, place) => (
                "places/move-outside",
                format!("moves away {}, which is outside this project", shown(&place)),
                "copy it instead, with cp -R",
            ),
            Self::Outside(_, place) => (
                "places/delete-outside",
                format!("deletes {}, which is outside this project", shown(&place)),
                name_it,
            ),
            Self::Elsewhere(act, place) => (
                "places/change-elsewhere",
                format!("{} {} on another computer or in a container", verb(act), shown(&place)),
                "use a folder in /tmp there, or ask the person to run it",
            ),
            Self::Unknown(word) => {
                let harm = if !word.starts_with('$') {
                    "deletes a folder, and only a variable knows where it is"
                } else if word.contains('…') {
                    "deletes folders that the command doesn't name"
                } else {
                    "deletes a folder that only a variable knows, or / if it is empty"
                };
                let write_it = "write the folder's name out, like rm -rf ./build";
                ("places/delete-unknown", harm.to_owned(), write_it)
            }
        };
        let instead = (!deletes_all).then(|| instead.to_owned());
        Stop { instead, yours_to_run, ..stop(rule, &harm, part) }
    }
}

/// `~/work/other/.build` with `Package.swift` beside it: the build makes it
/// again. `build` and `dist` can be somebody's own.
fn is_built(landing: &Landing, home: &Path) -> bool {
    const BUILT: [(&str, &str); 3] =
        [(".build", "Package.swift"), ("target", "Cargo.toml"), (".next", "package.json")];
    let place = &landing.named;
    let folder = place.parent().filter(|_| places::is_in(place, home) && !landing.sweeps);
    let real = places::real(home);
    // By way of a link it may be another folder.
    let is_itself = place.strip_prefix(home).ok() == landing.real.strip_prefix(&real).ok();
    is_itself
        && folder.is_some_and(|folder| {
            BUILT.iter().any(|(name, file)| {
                place.file_name().is_some_and(|it| it == *name) && folder.join(file).is_file()
            })
        })
}

/// A part of a Git project in the home folder, and no project itself. It may
/// be set aside in a temporary folder.
fn is_part(landing: &Landing, home: &Path) -> bool {
    let place = &landing.real;
    let home = places::real(home);
    let above = place.ancestors().skip(1).take_while(|above| **above != *home);
    let is_in_one =
        places::is_in(place, &home) && above.into_iter().any(|above| above.join(".git").exists());
    is_in_one
        && !landing.sweeps
        && !place.iter().any(|part| part == ".git")
        && place.exists()
        && !places::holds_a_repository(place)
}

#[cfg(test)]
mod tests {
    use rv_core::{CallKind, Config, Host};

    use super::*;

    fn around() -> (Around, ToolCall) {
        let around = Around {
            config: Config::default(),
            home: "/Users/ann".into(),
            rv_root: "/Users/ann/.rv".into(),
            project: Some("/Users/ann/work/app".into()),
            far_databases: Vec::new(),
        };
        let call = ToolCall {
            host: Host::Claude,
            session: None,
            cwd: Some("/Users/ann/work/app".into()),
            kind: CallKind::Shell(String::new()),
            takes: rv_core::Takes::default(),
        };
        (around, call)
    }

    fn stops(command: &str) -> bool {
        let (around, call) = around();
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        let runs = &reading.runs;
        (0..runs.len()).any(|at| !on_run(at, runs, &call, &around).is_empty())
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
    fn a_stop_says_what_happens_to_which_place() {
        let home = tempfile::tempdir().unwrap();
        std::fs::create_dir(home.path().join(".cache")).unwrap();
        let (mut around, mut call) = around();
        around.home = home.path().to_owned();
        around.rv_root = home.path().join(".rv");
        let mut says = |command: &str| {
            call.kind = CallKind::Shell(command.to_owned());
            match crate::judge(&call, &around).verdict {
                rv_core::Verdict::Stop(stop) => stop.reason,
                rv_core::Verdict::Run => "runs".to_owned(),
            }
        };
        for (command, words) in [
            ("rm -rf ~/work/old", "deletes ~/work/old, which is outside this project"),
            ("rm -rf ~/.cache/*", "deletes ~/.cache, where your programs keep settings and data"),
            ("echo x > ~/.zshrc", "changes ~/.zshrc, a settings file in your home folder"),
            ("rm ~/.zshrc", "deletes ~/.zshrc, a settings file in your home folder"),
            ("ssh host 'rm -rf ~'", "deletes ~ on another computer or in a container"),
            ("rm -rf ~", "deletes your home folder"),
        ] {
            assert_eq!(says(command), words, "{command}");
        }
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
