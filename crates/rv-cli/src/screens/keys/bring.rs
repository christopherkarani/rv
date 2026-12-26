//! For `rv setup`: keys that agents can read today, in shell start files and
//! in the `.env` files of the projects that agents worked in.
//!
//! They are copied into the store first. A file changes only after a yes,
//! and only once each key reads back from the store.

use std::path::{Path, PathBuf};

use rv_core::{Error, Paths, Result};
use rv_keys::index::Looks;
use rv_keys::store::Store;
use rv_keys::{Key, KeyKind};

use super::add::{Named, ask_site, is_value};
use super::env::{self, Contents, InFile, LARGEST};
use super::{AtTheTerminal, Desk, hosts, in_store};
use crate::look::{self, Tick};

/// The files that shells read when they start. Whatever they export, every
/// program of the person has, and every agent.
const SHELL: [&str; 6] = [".zshrc", ".zshenv", ".zprofile", ".bashrc", ".bash_profile", ".profile"];

/// The keys that rv could keep, and where they are.
pub(in crate::screens) struct Offered {
    pub(in crate::screens) ticks: Vec<Tick>,
    pub(in crate::screens) places: Vec<(String, String)>,
    pub(in crate::screens) ids: Vec<String>,
    found: Vec<Found>,
}

impl Offered {
    /// Keeps only the rows whose id is new.
    pub(in crate::screens) fn only_new(&mut self, is_new: impl Fn(&str) -> bool) {
        let rows = std::mem::take(&mut self.ticks).into_iter();
        let all = rows.zip(std::mem::take(&mut self.ids)).zip(std::mem::take(&mut self.found));
        for ((tick, id), one) in all.filter(|((_, id), _)| is_new(id)) {
            self.ticks.push(tick);
            self.ids.push(id);
            self.found.push(one);
        }
    }
}

struct Found {
    key: InFile,
    /// The folder whose programs get it: the home folder for a shell's.
    folder: PathBuf,
    /// The file as it was read, so that a change meanwhile is seen.
    text: String,
}

/// What was kept.
#[derive(Default)]
pub(in crate::screens) struct Kept {
    pub(in crate::screens) count: usize,
    /// `in Keychain`
    pub(in crate::screens) there: String,
    found: Vec<Found>,
}

impl Kept {
    /// `~/.zshrc and ~/shop/.env`
    pub(in crate::screens) fn files(&self, paths: &Paths) -> String {
        let mut files: Vec<String> = Vec::new();
        for one in &self.found {
            let file = look::place(&one.key.path, paths.home());
            if !files.contains(&file) {
                files.push(file);
            }
        }
        match files.len() {
            0..=3 => look::and(&files),
            _ => {
                let shells = files.iter().filter(|file| !file.ends_with(".env")).count();
                let dotenv = files.len() - shells;
                let mut parts: Vec<String> = files.iter().take(shells).cloned().collect();
                parts.push(look::count(dotenv, ".env file", ".env files"));
                look::and(&parts)
            }
        }
    }
}

/// `in Keychain`: where kept keys are. Opening the store may ask for its
/// password.
pub(in crate::screens) fn there(store: &dyn Store) -> String {
    in_store(store)
}

/// The keys in shell start files and in these projects that rv does not keep
/// yet. Those that rv cannot tell the site of are not picked.
pub(in crate::screens) fn offers(paths: &Paths, projects: &[PathBuf]) -> Result<Offered> {
    let home = paths.home().to_path_buf();
    let mut found: Vec<Found> = Vec::new();
    for name in SHELL {
        let path = home.join(name);
        let Some(text) = read(&path) else { continue };
        let Contents { text, keys, .. } = env::contents(&path, text);
        for key in keys {
            found.push(Found { key, folder: home.clone(), text: text.clone() });
        }
    }
    for project in projects {
        for key in env::in_folder(project) {
            let Some(text) = read(&key.path) else { continue };
            found.push(Found { key, folder: project.clone(), text });
        }
    }
    let mut new = Vec::new();
    for one in found {
        let desk = Desk::new(paths, &AtTheTerminal, one.folder.clone());
        let named = Named::read(&desk, &one.key.name)?;
        let has = named.mine.is_some_and(|mine| mine.looks == Looks::of(&one.key.value));
        // The same key in two shell files is one key.
        let twice = new.iter().any(|other: &Found| {
            other.folder == one.folder
                && other.key.name == one.key.name
                && other.key.value.expose() == one.key.value.expose()
        });
        if !has && !twice {
            new.push(one);
        }
    }
    let projects = new.iter().filter(|one| one.folder != home).map(|one| &one.folder);
    let mut many: Vec<&PathBuf> = projects.collect();
    many.sort();
    many.dedup();
    let dotenv = format!(".env in {}", look::count(many.len(), "project", "projects"));
    let mut ticks = Vec::new();
    let mut ids = Vec::new();
    for one in &new {
        let file = look::place(&one.key.path, paths.home());
        let ending = one.key.ending().map(|end| format!(" · ends in {}", look::plain(&end)));
        let (note, on) = match one.key.service {
            Some(_) => (format!("{file}{}", ending.unwrap_or_default()), true),
            None => (format!("{file} · rv can't tell which site it is for"), false),
        };
        let place = if one.folder == home { file.clone() } else { dotenv.clone() };
        let place =
            if one.key.service.is_none() { "rv can't tell whose".to_owned() } else { place };
        ids.push(format!("{}@{file}", one.key.name));
        ticks.push(Tick { name: one.key.name.clone(), note, on, place });
    }
    let shared = names_in_many(&new, &home);
    let places = if shared > 0 {
        vec![(dotenv, format!("{shared} are in more than one"))]
    } else {
        Vec::new()
    };
    Ok(Offered { ticks, places, ids, found: new })
}

/// How many names stand in more than one project.
fn names_in_many(found: &[Found], home: &Path) -> usize {
    let mut names: Vec<(&str, usize)> = Vec::new();
    for one in found.iter().filter(|one| one.folder != home) {
        match names.iter_mut().find(|(name, _)| *name == one.key.name) {
            Some((_, count)) => *count += 1,
            None => names.push((&one.key.name, 1)),
        }
    }
    names.iter().filter(|(_, count)| *count > 1).count()
}

/// Whether some key is in more than one project, and how many.
pub(in crate::screens) fn in_many(kept: &Kept, paths: &Paths) -> usize {
    names_in_many(&kept.found, paths.home())
}

fn read(path: &Path) -> Option<String> {
    let about = std::fs::metadata(path).ok()?;
    if !about.is_file() || about.len() > LARGEST {
        return None;
    }
    std::fs::read_to_string(path).ok()
}

/// Copies the ticked keys into the store. A key whose site rv cannot tell is
/// asked for.
pub(in crate::screens) fn keep(paths: &Paths, offered: Offered, store: &dyn Store) -> Result<Kept> {
    let picked = offered.found.into_iter().zip(offered.ticks).filter(|(_, tick)| tick.on);
    let picked: Vec<Found> = picked.map(|(one, _)| one).collect();
    let mut kept = Kept::default();
    if picked.is_empty() {
        return Ok(kept);
    }
    kept.there = in_store(store);
    for one in picked {
        let desk = Desk::new(paths, &AtTheTerminal, one.folder.clone());
        let sites = match one.key.service {
            Some(service) => hosts(service),
            None => {
                let ask = format!("Which site is {} for?", one.key.name);
                match ask_site(&desk, &ask, "such as api.acme.com", KeyKind::Sent) {
                    Some(sites) => sites,
                    None => continue,
                }
            }
        };
        let key = Key::new(&one.key.name, sites, KeyKind::Sent);
        env::keep(&desk, store, &key, &one.key.value)?;
        kept.count += 1;
        kept.found.push(one);
    }
    Ok(kept)
}

/// Takes the kept keys out of their files, once each one reads back from the
/// store. A file that changed meanwhile stays as it is.
pub(in crate::screens) fn take_out(paths: &Paths, kept: &Kept, store: &dyn Store) -> Result<()> {
    // A file may have the only copy.
    store.again()?;
    for one in &kept.found {
        let desk = Desk::new(paths, &AtTheTerminal, one.folder.clone());
        let mine = Named::read(&desk, &one.key.name)?.mine;
        if !mine.is_some_and(|mine| is_value(store, &mine, &one.key.value)) {
            return Err(Error::NotHere(format!(
                "rv could not read {} back {}, so it left the files as they are.",
                one.key.name, kept.there
            )));
        }
    }
    let mut files: Vec<&Path> = kept.found.iter().map(|one| one.key.path.as_path()).collect();
    files.sort();
    files.dedup();
    for file in files {
        let all: Vec<&Found> = kept.found.iter().filter(|one| one.key.path == file).collect();
        let Some(text) = all.first().map(|one| one.text.as_str()) else { continue };
        let keys: Vec<&InFile> = all.iter().map(|one| &one.key).collect();
        env::take_out(file, text, &keys)?;
    }
    Ok(())
}
