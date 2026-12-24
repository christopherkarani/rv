//! Whether a name in a command means a protected place.

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::Run;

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
    /// Where it points: as typed, and with links followed. Each one split at
    /// `/`, in lower case, because a Mac's disk does not tell them apart.
    places: Vec<Vec<String>>,
    /// The end of a name whose start rv does not know: `.rv2/config.json`
    /// for `$X/.rv2/config.json`.
    loose: Vec<String>,
}

impl Name {
    /// A word of a command.
    pub(crate) fn of_word(text: &str, run: &Run, call: &ToolCall, around: &Around) -> Self {
        let text = known_variables(text, around);
        match places::of_word(&text, run, call, around) {
            Some(place) => Self::of_place(&place),
            None => {
                let parts: Vec<String> = split(Path::new(&text));
                let known = parts.iter().rposition(|p| p.contains(['$', '`', '…']));
                let from = known.map_or(0, |at| at + 1);
                Self { places: Vec::new(), loose: parts.get(from..).unwrap_or(&[]).to_vec() }
            }
        }
    }

    /// A full path.
    pub(crate) fn of_place(place: &Path) -> Self {
        let mut places = vec![split(place)];
        let real = split(&places::real(place));
        if !places.contains(&real) {
            places.push(real);
        }
        Self { places, loose: Vec::new() }
    }

    /// The parts of the name, in lower case, once for each way to read it.
    pub(crate) fn readings(&self) -> impl Iterator<Item = &[String]> {
        let loose = std::iter::once(&self.loose).filter(|parts| !parts.is_empty());
        self.places.iter().chain(loose).map(Vec::as_slice)
    }

    /// Against a place in the home folder, written `.claude/settings.json`.
    pub(crate) fn in_home(&self, spot: &str, around: &Around) -> Option<Fit> {
        let homes = [around.home.clone(), places::real(&around.home)];
        let homes = homes.map(|home| split(&home));
        let found = self.places.iter().find_map(|parts| {
            homes.iter().find_map(|home| from_start(parts.strip_prefix(home.as_slice())?, spot))
        });
        found.or_else(|| anywhere(&self.loose, spot))
    }

    /// What comes after a folder of the home folder, for each reading of the
    /// name that is in it.
    pub(crate) fn below_home(&self, folder: &str, around: &Around) -> Vec<&[String]> {
        let homes = [around.home.clone(), places::real(&around.home)].map(|home| split(&home));
        let length = folder.split('/').count();
        let inside = |parts: &[String]| from_start(parts, folder) == Some(Fit::Inside);
        let placed = self.places.iter().filter_map(|parts| {
            let below = homes.iter().find_map(|home| parts.strip_prefix(home.as_slice()))?;
            inside(below).then(|| below.get(length..).unwrap_or(&[]))
        });
        let loose = (0..self.loose.len()).find_map(|at| {
            let parts = self.loose.get(at..)?;
            inside(parts).then(|| parts.get(length..).unwrap_or(&[]))
        });
        placed.chain(loose).collect()
    }

    /// Against a folder given by its full path.
    pub(crate) fn in_folder(&self, folder: &Path) -> Option<Fit> {
        let wanted = split(folder);
        let real = split(&places::real(folder));
        self.places.iter().find_map(|parts| {
            [&wanted, &real].into_iter().find_map(|folder| {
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
        self.readings().find_map(|parts| anywhere(parts, spot))
    }

    /// Whether this is the same file as `place`, reached another way: a
    /// settings file that is a link into a folder of dotfiles.
    pub(crate) fn is_really(&self, place: &Path) -> bool {
        let real = places::real(place);
        real != place && self.places.contains(&split(&real))
    }
}

fn split(path: &Path) -> Vec<String> {
    path.components()
        .filter_map(|part| match part {
            std::path::Component::Normal(name) => Some(name.to_string_lossy().to_lowercase()),
            _ => None,
        })
        .collect()
}

fn from_start(parts: &[String], spot: &str) -> Option<Fit> {
    let mut parts = parts.iter();
    let mut matched = 0;
    for wanted in spot.split('/') {
        match parts.next() {
            Some(part) if glob_matches(part, wanted) => matched += 1,
            Some(_) => return None,
            None => return (matched > 0).then_some(Fit::Holds),
        }
    }
    Some(Fit::Inside)
}

/// `src/**/*.json` fits every name there is, so somewhere the word must spell
/// part of the name out, and not only how it ends.
fn anywhere(parts: &[String], spot: &str) -> Option<Fit> {
    let says = |part: &String| {
        let stem = part.rsplit_once('.').map_or("", |(stem, _)| stem);
        let said = if has_glob(part) && !stem.is_empty() { stem } else { part };
        said.chars().filter(char::is_ascii_alphanumeric).count() >= 2
    };
    let spelled = |at: usize| parts.iter().skip(at).take(spot.split('/').count()).any(says);
    (0..parts.len()).filter(|at| spelled(*at)).find_map(|at| from_start(parts.get(at..)?, spot))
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
