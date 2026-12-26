//! Servers that are not in rv: those that only some app has, and those that
//! came with the project.

use std::path::PathBuf;

use rv_core::App;
use rv_hooks::wiring::servers as entries;
use rv_mcp::copied::{self, Draft};
use rv_mcp::{How, Server, known};

use super::{Desk, apps, names, title_of};
use crate::look::plain;

/// One of them.
#[derive(Clone)]
pub(super) struct Own {
    /// What it would be called in rv.
    pub(super) name: String,
    pub(super) draft: Draft,
    pub(super) from: From,
}

#[derive(Clone, PartialEq, Eq)]
pub(super) enum From {
    /// These have it in their own lists.
    Apps(Vec<App>),
    /// It stands in this file, which everybody who works there shares.
    Project(PathBuf),
}

impl Own {
    pub(super) fn title(&self) -> String {
        title_of(&self.name, &self.draft.how)
    }

    /// `Codex and Cursor`, or `.mcp.json`.
    pub(super) fn place(&self) -> String {
        match &self.from {
            From::Apps(apps) => names(apps),
            From::Project(_) => ".mcp.json".to_owned(),
        }
    }

    /// Whether every program can read a key of it.
    pub(super) const fn has_open_key(&self) -> bool {
        !self.draft.secrets.is_empty()
    }
}

/// Those that `all` does not have, the apps' first.
pub(super) fn outside(desk: &Desk<'_>, all: &[Server]) -> Vec<Own> {
    let mut found: Vec<Own> = Vec::new();
    let is_in_rv = |draft: &Draft| all.iter().any(|server| server.how == draft.how);
    for (app, one) in apps::own_lists(desk.paths) {
        let Some(draft) = copied::entry(Some(&one.name), &one.entry) else { continue };
        if is_in_rv(&draft) {
            continue;
        }
        // Two apps may write the same server a little differently: it is one.
        let same = found
            .iter_mut()
            .find_map(|own| own.draft.how.joined(&draft.how).map(|both| (own, both)));
        match same {
            Some((Own { from: From::Apps(apps), draft: ours, .. }, both)) => {
                ours.how = both;
                ours.off &= draft.off;
                if !apps.contains(&app) {
                    apps.push(app);
                }
            }
            _ => found.push(Own {
                name: name_of(&draft, &one.name),
                draft,
                from: From::Apps(vec![app]),
            }),
        }
    }
    // A file that cannot be read has none that rv could show.
    for one in entries::of_project(&desk.project).unwrap_or_default() {
        let Some(draft) = copied::entry(Some(&one.name), &one.entry) else { continue };
        if is_in_rv(&draft) || found.iter().any(|own| has_all_of(&own.draft.how, &draft.how)) {
            continue;
        }
        let name = name_of(&draft, &one.name);
        found.push(Own { name, draft, from: From::Project(one.file) });
    }
    found
}

/// Whether nothing is lost when one server takes the place of the other.
pub(super) fn has_all_of(ours: &How, theirs: &How) -> bool {
    ours.joined(theirs).as_ref() == Some(ours)
}

/// `Linear`, also where an app calls it `linear-server`.
fn name_of(draft: &Draft, name: &str) -> String {
    let known = known::same_as(&draft.how).map(|known| known.name.to_owned());
    known.or_else(|| draft.called()).unwrap_or_else(|| plain(name))
}
