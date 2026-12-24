//! When a matched rule still lets the command run.
//!
//! Every case is one line of the stop-list decision and one [`Cut`]. The
//! rules match text; a cut looks at where the command really points, and
//! only lets go when rv knows every place it names.

use std::path::Path;

use rv_core::verdict::Cut;
use rv_core::{Hit, ToolCall};
use rv_shell::{RedirectKind, Run};

use crate::rules::{git, homes};
use crate::touches::{Act, Landing, Touch, landings, touches};
use crate::{Around, places};

/// Disk commands that change nothing a person would miss.
const HARMLESS_DISK: [&str; 11] = [
    "umount-force",
    "losetup-device",
    "mdadm-stop",
    "btrfs-balance",
    "btrfs-device-add",
    "btrfs-filesystem-resize",
    "dmsetup-create",
    "dmsetup-load",
    "dmsetup-clear",
    "nbd-client-connect",
    "nbd-client-disconnect",
];

/// Where a place is, as far as the cuts care.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Area {
    Project,
    Temporary,
    Home,
    /// The command's own terminal, or nowhere: `/dev/tty`, `/dev/null`.
    Terminal,
}

/// Why this hit does not stop, or `None` when it does.
///
/// `run` is the command that matched, one of `all`. It is `None` for a rule
/// that spans several commands and for text that did not parse: there only
/// the cuts that drop a rule altogether apply, because nothing says what the
/// command names.
pub(crate) fn cut(
    hit: &Hit,
    run: Option<&Run>,
    all: &[Run],
    call: &ToolCall,
    around: &Around,
) -> Option<Cut> {
    let rule = hit.rule.rule();
    match hit.rule.pack() {
        "system.disk" if HARMLESS_DISK.contains(&rule) => Some(Cut::HarmlessDisk),
        "core.filesystem" if rule == "redirect-truncate-dynamic-path" => Some(Cut::UnknownTarget),
        "core.git" => {
            let overwrites = rule.starts_with("checkout-") || rule.starts_with("restore-");
            let run = run.filter(|_| overwrites)?;
            git::names_its_files(run, call, around).then_some(Cut::CopiedFirst)
        }
        "core.filesystem" => {
            let run = run?;
            if run.is_elsewhere() {
                // Nothing is known of that computer but where temporary
                // files are.
                let temporary = cleans_up(rule, run, all, call, around)? == Cut::Temporary;
                let named = run.args().iter().all(|w| w.text.starts_with(['-', '/']));
                return (temporary && named).then_some(Cut::Temporary);
            }
            if rule.starts_with("redirect-") {
                return overwrites_at_home(run, call, around);
            }
            // Git moves and removes only files that it holds, all in its own
            // folder. The guard's own rules still see `git rm -rf .`.
            if git::Git::of(run).is_some_and(|git| matches!(git.command, "mv" | "rm")) {
                return Some(Cut::InsideProject);
            }
            if rule.starts_with("mv-") {
                return moves_at_home(run, all, call, around);
            }
            cleans_up(rule, run, all, call, around)
        }
        _ => None,
    }
}

/// `rm -rf build`, `truncate -s 0 app.log`, `rm -rf /tmp/work`: everything it
/// names is inside the project, where `rv undo` has a copy, or a temporary
/// folder.
fn cleans_up(rule: &str, run: &Run, all: &[Run], call: &ToolCall, around: &Around) -> Option<Cut> {
    const CLEANS: [&str; 7] =
        ["rm-", "find-delete-", "unlink-", "truncate-", "shred-", "tar-", "dd-"];
    if !CLEANS.iter().any(|start| rule.starts_with(start)) {
        return None;
    }
    // `ln -s ~ x; rm -rf x/`: the link is not on the disk yet.
    let links: Vec<_> = all
        .iter()
        .filter(|run| run.program() == "ln")
        .filter_map(|run| all_landings(run, call, around))
        .flatten()
        .collect();
    let through_link = |place: &Landing| {
        let deeper = |link: &Landing| place.named != link.named || place.follows;
        links.iter().any(|(_, link)| place.named.starts_with(&link.named) && deeper(link))
    };
    let mut cut = None;
    for (act, landing) in all_landings(run, call, around)? {
        if through_link(&landing) {
            return None;
        }
        // `cd build; rm -rf *` empties this folder when there is no `build`.
        let moved = run.dir.as_deref().is_some_and(|dir| !dir.as_os_str().is_empty());
        if landing.sweeps && moved && !landing.real.is_dir() {
            return None;
        }
        cut = match area(&landing, act, call, around)? {
            Area::Temporary | Area::Terminal => cut.or(Some(Cut::Temporary)),
            // A clone inside the project has a history of its own.
            Area::Project if !landing.real.join(".git").is_dir() => Some(Cut::InsideProject),
            Area::Project | Area::Home => return None,
        };
    }
    cut
}

/// `make > ~/work/build.log`.
fn overwrites_at_home(run: &Run, call: &ToolCall, around: &Around) -> Option<Cut> {
    let files = run.redirects.iter().filter(|r| r.kind != RedirectKind::Read).count();
    let landings = all_landings(run, call, around)?;
    let fine = |(act, landing): &(Act, Landing)| area(landing, *act, call, around).is_some();
    (files > 0 && landings.iter().take(files).all(fine)).then_some(Cut::ElsewhereInHome)
}

/// `mv ~/work/a ~/work/b`. Folders directly in the home folder stay where
/// they are, and so does anything the same command also deletes.
fn moves_at_home(run: &Run, all: &[Run], call: &ToolCall, around: &Around) -> Option<Cut> {
    let deletes = |run: &Run| touches(run).iter().any(|touch| touch.act == Act::Delete);
    let landings = all_landings(run, call, around)?;
    let areas: Vec<(Act, Area)> = landings
        .iter()
        .map(|(act, landing)| Some((*act, area(landing, *act, call, around)?)))
        .collect::<Option<_>>()?;
    let from_home = areas.contains(&(Act::Move, Area::Home));
    let shallow = landings.iter().any(|(act, landing)| {
        *act == Act::Move && landing.named.parent() == Some(around.home.as_path())
    });
    let into_temporary = areas.contains(&(Act::Write, Area::Temporary));
    let loses = from_home && (into_temporary || all.iter().any(deletes));
    (!areas.is_empty() && !shallow && !loses).then_some(Cut::ElsewhereInHome)
}

/// Every place the command changes, or `None` when one is not known or there
/// is none.
fn all_landings(run: &Run, call: &ToolCall, around: &Around) -> Option<Vec<(Act, Landing)>> {
    let mut found = Vec::new();
    for touch in touches(run) {
        for word in places::readings(&touch.word)? {
            let places = landings(&Touch { word, ..touch.clone() }, run, call, around)?;
            found.extend(places.into_iter().map(|place| (touch.act, place)));
        }
    }
    (!found.is_empty()).then_some(found)
}

/// Where both the name and the real place are; `None` for a kept place and
/// for anywhere else.
fn area(landing: &Landing, act: Act, call: &ToolCall, around: &Around) -> Option<Area> {
    if homes::kept_place(landing, act, call, around).is_some() {
        return None;
    }
    let of = |place: &Path| {
        if around.project.as_deref().is_some_and(|project| places::is_in(place, project)) {
            return Some(Area::Project);
        }
        if places::is_in(place, &around.home) {
            return Some(Area::Home);
        }
        if places::depth_in_temp(place).is_some() {
            return Some(Area::Temporary);
        }
        place.starts_with("/dev").then_some(Area::Terminal)
    };
    let area = of(&landing.named)?;
    // A link may lead out of the project; a project may itself be a link.
    let real = of(&landing.real).or_else(|| {
        let project = places::real(around.project.as_deref()?);
        places::is_in(&landing.real, &project).then_some(Area::Project)
    })?;
    (real == area || real == Area::Temporary).then_some(area)
}
