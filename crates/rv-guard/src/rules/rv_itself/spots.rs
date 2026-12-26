//! Whether a name in a command means a protected place.

use std::path::{Path, PathBuf};

use rv_core::ToolCall;
use rv_shell::Run;

use super::disk::{self, Id, Names, split};
use super::words::{glob_matches, has_glob};
use crate::{Around, places};

/// How a name and a protected place lie to each other.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Fit {
    /// The name is the place, or something in it.
    Inside,
    /// The name is a folder that holds the place.
    Holds,
}

/// One name, with every way to read it.
#[derive(Debug, Clone)]
pub(crate) struct Name {
    /// Where it points: as typed, and with links followed.
    places: Names,
    /// For each of those that is in the home folder, what comes after it.
    at_home: Vec<Vec<String>>,
    /// The end of a name whose start rv does not know: `.rv2/config.json`
    /// for `$X/.rv2/config.json`.
    loose: Vec<String>,
    /// Which file that is, when it is there.
    id: Option<Id>,
    /// Whether a part of it is a pattern.
    has_glob: bool,
    /// Whether a part of it can stand for a name that starts with a dot. Most
    /// protected places have one, and most names do not.
    has_dot: bool,
}

impl Name {
    /// A word of a command, and whether that takes the file away.
    pub(super) fn of_word(
        text: &str,
        goes: bool,
        run: &Run,
        call: &ToolCall,
        around: &Around,
    ) -> Self {
        // `rm link/` goes for what the link leads to, `rm link` does not.
        let goes = goes && !text.ends_with('/');
        let text = known_variables(text, around);
        if let Some(place) = places::of_word(&text, run, call, around) {
            let looked_up = if goes { disk::itself(&place) } else { disk::file(&place) };
            return Self::new(looked_up, around);
        }
        let parts: Vec<String> = split(Path::new(&text));
        let known = parts.iter().rposition(|p| p.contains(['$', '`', '…']));
        let from = known.map_or(0, |at| at + 1);
        let loose = parts.get(from..).unwrap_or(&[]).to_vec();
        Self { loose, ..Self::empty() }.marked()
    }

    /// A full path.
    pub(crate) fn of_place(place: &Path, around: &Around) -> Self {
        Self::new(disk::file(place), around)
    }

    fn new((places, id): (Names, Option<Id>), around: &Around) -> Self {
        let homes = disk::folder(&around.home);
        let below = |parts: &Vec<String>| {
            homes.iter().find_map(|home| parts.strip_prefix(home.as_slice())).map(<[_]>::to_vec)
        };
        let at_home = places.iter().filter_map(below).collect();
        Self { places, at_home, id, ..Self::empty() }.marked()
    }

    fn empty() -> Self {
        Self {
            places: [].into(),
            at_home: Vec::new(),
            loose: Vec::new(),
            id: None,
            has_glob: false,
            has_dot: false,
        }
    }

    fn marked(mut self) -> Self {
        let mut parts = self.places.iter().flatten().chain(&self.loose);
        self.has_glob = parts.clone().any(|part| has_glob(part));
        self.has_dot = self.has_glob || parts.any(|part| part.starts_with('.'));
        self
    }

    /// Whether rv knows the place and nothing is there.
    pub(crate) fn is_nowhere(&self) -> bool {
        !self.places.is_empty() && self.id.is_none()
    }

    fn cannot_be(&self, spot: &str) -> bool {
        !self.has_dot && spot.starts_with('.')
    }

    /// The parts of the name, in lower case, once for each way to read it.
    pub(crate) fn readings(&self) -> impl Iterator<Item = &[String]> {
        let loose = std::iter::once(&self.loose).filter(|parts| !parts.is_empty());
        self.places.iter().chain(loose).map(Vec::as_slice)
    }

    /// Against a place in the home folder, written `.claude/settings.json`.
    pub(crate) fn in_home(&self, spot: &str) -> Option<Fit> {
        if self.cannot_be(spot) {
            return None;
        }
        let found = self.at_home.iter().find_map(|parts| self.starts(parts, spot));
        found.or_else(|| self.anywhere(&self.loose, spot))
    }

    /// What comes after a folder of the home folder, for each reading of the
    /// name that is in it.
    pub(crate) fn below_home(&self, folder: &str) -> Vec<&[String]> {
        let length = folder.split('/').count();
        let below = |parts| {
            let inside = self.starts(parts, folder) == Some(Fit::Inside);
            inside.then(|| parts.get(length..).unwrap_or(&[]))
        };
        let loose = (0..self.loose.len()).find_map(|at| below(self.loose.get(at..)?));
        self.at_home.iter().filter_map(|parts| below(parts)).chain(loose).collect()
    }

    /// Against a folder given by its full path.
    pub(crate) fn in_folder(&self, folder: &Path) -> Option<Fit> {
        let names = disk::folder(folder);
        self.places.iter().find_map(|parts| {
            names.iter().find_map(|folder| {
                let pairs = || folder.iter().zip(parts);
                // `/*/*` is every folder there is, not this one.
                let on_the_way = pairs().all(|(part, given)| glob_matches(given, part))
                    && pairs().any(|(part, given)| part == given);
                let inside = parts.len() >= folder.len();
                on_the_way.then_some(if inside { Fit::Inside } else { Fit::Holds })
            })
        })
    }

    /// Against a name that counts in every folder: `.mcp.json`,
    /// `.cursor/mcp.json`.
    pub(crate) fn in_any(&self, spot: &str) -> Option<Fit> {
        if self.cannot_be(spot) {
            return None;
        }
        self.readings().find_map(|parts| self.anywhere(parts, spot))
    }

    /// Which of these is the same file, reached another way: a settings file
    /// that is a link into a folder of dotfiles.
    pub(crate) fn is_really(&self, places: impl Iterator<Item = PathBuf>) -> bool {
        let Some(own) = self.id else { return false };
        // Most names that exist are folders, and few of the places are.
        let mut may_be = places.filter(|place| !own.2 || place.extension().is_none());
        may_be.any(|place| disk::id(place) == Some(own))
    }

    fn starts(&self, parts: &[String], spot: &str) -> Option<Fit> {
        let same = |part: &str, wanted: &str| {
            part == wanted || self.has_glob && glob_matches(part, wanted)
        };
        let mut parts = parts.iter();
        let mut matched = 0;
        for wanted in spot.split('/') {
            match parts.next() {
                Some(part) if same(part, wanted) => matched += 1,
                Some(_) => return None,
                None => return (matched > 0).then_some(Fit::Holds),
            }
        }
        Some(Fit::Inside)
    }

    /// `src/**/*.json` fits every name there is, so somewhere the word must
    /// spell part of the name out, and not only how it ends.
    fn anywhere(&self, parts: &[String], spot: &str) -> Option<Fit> {
        let says = |part: &String| {
            let stem = part.rsplit_once('.').map_or("", |(stem, _)| stem);
            let said = if has_glob(part) && !stem.is_empty() { stem } else { part };
            said.chars().filter(char::is_ascii_alphanumeric).count() >= 2
        };
        let spelled = |at: usize| parts.iter().skip(at).take(spot.split('/').count()).any(says);
        (0..parts.len()).find_map(|at| self.starts(parts.get(at..)?, spot).filter(|_| spelled(at)))
    }
}

/// `$PWD`, `$USER` and the variables that name an agent's folder, filled in
/// with what they hold unless someone moved it.
fn known_variables(text: &str, around: &Around) -> String {
    const KNOWN: [(&str, &str); 6] = [
        ("$XDG_CONFIG_HOME", "~/.config"),
        ("$XDG_DATA_HOME", "~/.local/share"),
        ("$CLAUDE_CONFIG_DIR", "~/.claude"),
        ("$CODEX_HOME", "~/.codex"),
        ("$PI_CODING_AGENT_DIR", "~/.pi/agent"),
        ("$PWD", "."),
    ];
    let user = around.home.file_name().map(|name| name.to_string_lossy().into_owned());
    let user = user.unwrap_or_default();
    if let Some(rest) = text.strip_prefix('~').and_then(|rest| rest.strip_prefix(user.as_str()))
        && !user.is_empty()
        && (rest.is_empty() || rest.starts_with('/'))
    {
        return format!("~{rest}");
    }
    if !text.contains('$') {
        return text.to_owned();
    }
    let text = text.replace("$USER", &user).replace("$LOGNAME", &user);
    for (name, value) in KNOWN {
        if let Some(rest) = text.strip_prefix(name)
            && (rest.is_empty() || rest.starts_with('/'))
        {
            return format!("{value}{rest}");
        }
    }
    text
}
