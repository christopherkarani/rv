//! The agent's home in a box: one for each project.
//!
//! A box's home outlives the box: the agent keeps its chats, its settings and
//! what it installed there. When all boxes of an agent shared one, a box in one
//! project could read the chats of every other, because every box calls its
//! project `/work`. So each project has a home of its own
//! (`~/.rv/box/homes/<agent>/<project>-<hash>/`), and two things are shared
//! beside them (`~/.rv/box/home-shared/<agent>/`):
//!
//! - The agent's sign-in, so that a person signs in once. rv never opens it:
//!   it gives the same file other names. When an agent swaps the file for a
//!   new one, as it does when it renews the sign-in, the newer one becomes the
//!   shared one. What a box writes there, every project's box uses. When an
//!   agent takes it away, as `/logout` does, it goes away in every project.
//! - The programs the agent installed, so that a new project does not get them
//!   again. They are copied into a new home, never shared: what a box changes
//!   in its programs stays in that project.
//!
//! Everything in a home was written by a box, so nothing in it is followed: a
//! link there is a link and no way out.
//!
//! The one home of earlier rv goes aside to `~/.rv/box/home-before/<agent>/` once
//! no box uses it, with its chats. rv cannot say which project a chat was
//! for, so no box sees them. Its programs and its sign-in come to the shared
//! place first.

use std::ffi::OsStr;
use std::fs::File;
use std::io::{self, ErrorKind};
use std::os::fd::OwnedFd;
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};

use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags, Stat};
use rv_core::{Error, Host, Paths, Result};
use sha2::{Digest as _, Sha256};

use crate::copy::private_folder;
use crate::run::{Run, turn};

/// What lies below a home that an agent's installer fills.
const PROGRAMS: [&str; 2] = [".local/bin", ".local/lib"];
/// How many files a copy of programs out of a home may hold.
const MOST_FILES: usize = 200_000;
/// How deep its folders may go.
const DEEPEST: usize = 64;

/// The home of one project's boxes, whether or not it is there.
#[must_use]
pub fn home_of(paths: &Paths, host: Host, project: &Path) -> PathBuf {
    paths.boxes().join("homes").join(host.word()).join(name(project))
}

/// The one home that earlier rv gave all boxes of an agent. A box that it
/// started may still use it.
#[must_use]
pub fn before(paths: &Paths, host: Host) -> PathBuf {
    paths.boxes().join("home").join(host.word())
}

/// Every home of an agent, the one from before too while it is there.
#[must_use]
pub fn all(paths: &Paths, host: Host) -> Vec<PathBuf> {
    let folder = paths.boxes().join("homes").join(host.word());
    let mut homes: Vec<PathBuf> = folder
        .read_dir()
        .into_iter()
        .flatten()
        .flatten()
        .filter(|entry| !entry.file_name().as_bytes().starts_with(b"."))
        .map(|entry| entry.path())
        .collect();
    homes.sort();
    let before = before(paths, host);
    if before.symlink_metadata().is_ok() {
        homes.push(before);
    }
    homes
}

/// `shop-1f2e3d4c5b6a`: a name of plain letters, which a mount can take, and
/// one for each path.
fn name(project: &Path) -> String {
    // `/a/shop/` is `/a/shop`.
    let whole: PathBuf = project.components().collect();
    let hash = Sha256::digest(whole.as_os_str().as_bytes());
    let hex: String = hash.iter().take(6).map(|byte| format!("{byte:02x}")).collect();
    let last = project.file_name().unwrap_or_default().to_string_lossy();
    let plain: String = last
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '-' })
        .take(24)
        .collect();
    let plain = plain.trim_matches('-');
    if plain.is_empty() { hex } else { format!("{plain}-{hex}") }
}

fn shared(paths: &Paths, host: Host) -> PathBuf {
    paths.boxes().join("home-shared").join(host.word())
}

fn programs(paths: &Paths, host: Host) -> PathBuf {
    shared(paths, host).join("programs")
}

fn sign_ins(paths: &Paths, host: Host) -> PathBuf {
    shared(paths, host).join("sign-in")
}

/// OpenCode's own sign-ins, below its home. It keeps them together with its
/// chats, so rv in the box puts them in this file of their own.
pub const OPENCODE_SIGN_INS: &str = ".local/share/opencode/sign-ins.db";

/// The files below a home that an agent keeps its sign-ins in. OpenCode has
/// Claude's too, which it runs through.
fn sign_in_files(host: Host) -> Vec<&'static str> {
    let mut files: Vec<&str> =
        crate::agent(host).and_then(|agent| agent.sign_in).into_iter().collect();
    if host == Host::Opencode {
        files.push(OPENCODE_SIGN_INS);
        files.extend(crate::agent(Host::Claude).and_then(|agent| agent.sign_in));
    }
    files
}

/// A project's home, as a start finds it.
#[derive(Debug)]
pub struct Made {
    /// Its own path.
    pub home: PathBuf,
    /// The agent's programs were not there yet, and the home is new: once
    /// the box can start the agent, they are the ones to share.
    pub fills_programs: bool,
    /// Where the home from before went, at this start.
    pub put_aside: Option<PathBuf>,
}

/// The home of a project's boxes. A new one gets the agent's programs.
///
/// # Errors
///
/// When it cannot be made.
pub fn home(paths: &Paths, host: Host, project: &Path) -> Result<Made> {
    let _turn = turn(paths, &format!("home-{}", host.word()))?;
    let put_aside = from_before(paths, host)?;
    let home = home_of(paths, host, project);
    let mut fills_programs = false;
    if home.symlink_metadata().is_err() {
        let parent = home.parent().unwrap_or(&home);
        private_folder(parent).map_err(Error::file("Making", parent))?;
        // Made whole before any box can put a link in it.
        let new = parent.join(format!(".new-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&new);
        private_folder(&new.join(".rv/bin")).map_err(Error::file("Making", &new))?;
        std::fs::write(new.join(".rv/bin/rv"), "").map_err(Error::file("Making", &new))?;
        let from = programs(paths, host);
        if has_program(&from, host) {
            for folder in PROGRAMS {
                let to = new.join(folder);
                if from.join(folder).is_dir() {
                    copy_ours(&from.join(folder), &to).map_err(Error::file("Copying", &to))?;
                }
            }
        } else {
            fills_programs = true;
        }
        std::fs::rename(&new, &home).map_err(Error::file("Making", &home))?;
    }
    let home = home.canonicalize().map_err(Error::file("Making", &home))?;
    Ok(Made { home, fills_programs, put_aside })
}

fn has_program(home: &Path, host: Host) -> bool {
    crate::agent(host)
        .is_some_and(|agent| home.join(".local/bin").join(agent.program).symlink_metadata().is_ok())
}

/// Keeps the programs that a box has just installed in a new home, for the
/// homes that come next. Only right after the installer, before the agent
/// runs: then nothing else has written there.
///
/// # Errors
///
/// When they cannot be copied.
pub fn keep_programs(paths: &Paths, host: Host, home: &Path) -> Result<()> {
    let to = programs(paths, host);
    if has_program(&to, host) {
        return Ok(());
    }
    let new = to.with_file_name(format!(".programs-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&new);
    let copied = copy_programs_out(home, &new);
    if copied.is_ok() && has_program(&new, host) {
        let _ = std::fs::remove_dir_all(&to);
        std::fs::rename(&new, &to).map_err(Error::file("Making", &to))?;
    } else {
        let _ = std::fs::remove_dir_all(&new);
    }
    copied.map_err(Error::file("Copying", home))
}

/// From a home, which a box wrote, into a new folder of rv's own.
fn copy_programs_out(home: &Path, to: &Path) -> io::Result<()> {
    let mut count = 0;
    for folder in PROGRAMS {
        // A link there leads out of the home, and is left out.
        let Ok(Some(from)) = open_below(home, folder, false) else { continue };
        let to = to.join(folder);
        private_folder(&to)?;
        copy_out(&from, &to, 0, &mut count)?;
    }
    Ok(())
}

/// Takes what the home from before has that every project shares, and puts
/// the rest aside once no box of an earlier rv uses it.
fn from_before(paths: &Paths, host: Host) -> Result<Option<PathBuf>> {
    let old = before(paths, host);
    if old.symlink_metadata().is_err() {
        return Ok(None);
    }
    if has_program(&old, host) {
        // Without them each project's box installs the agent itself.
        let _ = keep_programs(paths, host, &old);
    }
    share_from(paths, host, &old)?;
    let in_use = Run::others(paths)?
        .at_work
        .iter()
        .any(|other| other.record.host == host && other.record.home.is_none());
    if in_use {
        return Ok(None);
    }
    let aside_in = paths.boxes().join("home-before");
    private_folder(&aside_in).map_err(Error::file("Making", &aside_in))?;
    let is_free = |aside: &PathBuf| aside.symlink_metadata().is_err();
    let aside = asides(paths, host).find(is_free).unwrap_or_else(|| aside_in.join(host.word()));
    std::fs::rename(&old, &aside).map_err(Error::file("Moving", &old))?;
    // Its sign-in is the shared one now: no copy of it waits in there.
    for file in sign_in_files(host) {
        let (folder, name) = split(file);
        let store = open_below(&sign_ins(paths, host), folder, false);
        if let (Ok(Some(at)), Ok(Some(store))) = (open_below(&aside, folder, false), store) {
            let (here, there) = (look(&at, name), look(&store, name));
            if let (Some(here), Some(there)) = (here, there)
                && same(&here, &there)
            {
                let _ = rustix::fs::unlinkat(&at, name, AtFlags::empty());
            }
        }
    }
    Ok(Some(aside))
}

/// The names of homes that went aside, whether or not they are there.
fn asides(paths: &Paths, host: Host) -> impl Iterator<Item = PathBuf> {
    let folder = paths.boxes().join("home-before");
    (1..).map(move |number: usize| match number {
        1 => folder.join(host.word()),
        _ => folder.join(format!("{}-{number}", host.word())),
    })
}

/// The home from before whose own sign-ins of OpenCode reached no project yet,
/// see [`crate::before`]. Once any were shared, those are the newer ones, and
/// one that a person signed out of does not come back.
#[must_use]
pub fn opencode_aside(paths: &Paths) -> Option<PathBuf> {
    let shared = sign_ins(paths, Host::Opencode).join(OPENCODE_SIGN_INS);
    let is_there = |aside: &PathBuf| aside.symlink_metadata().is_ok();
    let last = || asides(paths, Host::Opencode).take_while(is_there).last();
    shared.symlink_metadata().is_err().then(last).flatten()
}

/// Brings the newest sign-in of all the agent's homes to the shared place,
/// and from there into this home. At a start, before the box.
///
/// # Errors
///
/// When rv's own folder cannot be written.
pub fn share_sign_ins(paths: &Paths, host: Host, home: &Path) -> Result<()> {
    for other in all(paths, host) {
        if other != home {
            share_from(paths, host, &other)?;
        }
    }
    for file in sign_in_files(host) {
        make_one(paths, host, home, file, true)?;
    }
    Ok(())
}

/// Only from a home to the shared place.
fn share_from(paths: &Paths, host: Host, home: &Path) -> Result<()> {
    for file in sign_in_files(host) {
        make_one(paths, host, home, file, false)?;
    }
    Ok(())
}

/// The sign-ins of one home while its box runs.
#[derive(Debug)]
pub struct SignIns<'a> {
    paths: &'a Paths,
    host: Host,
    home: &'a Path,
    seen: Vec<Seen>,
}

#[derive(Debug)]
struct Seen {
    file: &'static str,
    /// What this home and the shared place had in common at the last look.
    shared: Option<Stat>,
    /// It was gone from this home at the last look.
    is_gone: bool,
}

impl<'a> SignIns<'a> {
    /// Looks for the first time, before the agent starts.
    #[must_use]
    pub fn of(paths: &'a Paths, host: Host, home: &'a Path) -> Self {
        let seen = sign_in_files(host).into_iter();
        let seen = seen.map(|file| Seen { file, shared: None, is_gone: false }).collect();
        let mut all = Self { paths, host, home, seen };
        all.keep(false);
        all
    }

    /// Makes this home's sign-in and the shared one the same file, whichever
    /// is newer. Again and again while a box runs, and once when it `is_over`.
    ///
    /// One that the agent took away, as `/logout` does, goes away in every
    /// project. An agent that renews may take the old one away first, so it
    /// has to be gone twice.
    pub fn keep(&mut self, is_over: bool) {
        for seen in &mut self.seen {
            let is_gone = seen.shared.is_some_and(|was| {
                is_taken_away(self.paths, self.host, self.home, seen.file, &was)
            });
            if !is_gone {
                seen.is_gone = false;
                // It is tried again at the next look.
                seen.shared =
                    make_one(self.paths, self.host, self.home, seen.file, true).unwrap_or(None);
            } else if seen.is_gone || is_over {
                if let Some(was) = seen.shared.take() {
                    sign_out(self.paths, self.host, seen.file, &was);
                }
                seen.is_gone = false;
            } else {
                seen.is_gone = true;
            }
        }
    }
}

/// Whether a home lost the sign-in that it had in common with the shared
/// place, and nobody has a newer one.
fn is_taken_away(paths: &Paths, host: Host, home: &Path, file: &str, was: &Stat) -> bool {
    let (below, name) = split(file);
    let there = open_dir(&sign_ins(paths, host).join(below)).ok();
    let is_there = there.and_then(|store| look(&store, name)).is_some_and(|now| same(&now, was));
    let is_here = match open_below(home, below, false) {
        Ok(Some(at)) => rustix::fs::statat(&at, name, AtFlags::SYMLINK_NOFOLLOW).is_ok(),
        Ok(None) => false,
        // Something else is in its place.
        Err(_) => true,
    };
    is_there && !is_here
}

/// Takes a sign-in away everywhere: what is not newer than it is the same one
/// from before it was renewed.
fn sign_out(paths: &Paths, host: Host, file: &str, was: &Stat) {
    let (below, name) = split(file);
    let from = |folder: &Path| {
        if let Ok(Some(at)) = open_below(folder, below, false)
            && look(&at, name).is_some_and(|here| !is_newer(&here, was))
        {
            let _ = rustix::fs::unlinkat(&at, name, AtFlags::empty());
        }
    };
    let homes = all(paths, host);
    homes.iter().for_each(|home| from(home));
    from(&sign_ins(paths, host));
    // Another box may have been given it meanwhile.
    homes.iter().for_each(|home| from(home));
}

/// Gives a home and the shared place the newer of their two sign-ins, or with
/// `both_ways` off only the shared place. What they have in common then.
fn make_one(
    paths: &Paths,
    host: Host,
    home: &Path,
    file: &str,
    both_ways: bool,
) -> Result<Option<Stat>> {
    let (below, name) = split(file);
    let store = sign_ins(paths, host).join(below);
    if !store.is_dir() {
        private_folder(&store).map_err(Error::file("Making", &store))?;
    }
    let store = open_dir(&store).map_err(Error::file("Opening", &store))?;
    // A home whose folder is a link, or not there, has none to give.
    let Ok(Some(at)) = open_below(home, below, both_ways) else { return Ok(None) };
    let (here, there) = (look(&at, name), look(&store, name));
    let gives = match (&here, &there) {
        (Some(here), Some(there)) if same(here, there) => return Ok(Some(*here)),
        (Some(here), Some(there)) => is_newer(here, there),
        (Some(_), None) => true,
        (None, _) => false,
    };
    if gives {
        let _ = link(&at, &store, name);
    } else if both_ways && there.is_some() {
        let _ = link(&store, &at, name);
    }
    let (here, there) = (look(&at, name), look(&store, name));
    Ok(here.filter(|here| there.is_some_and(|there| same(here, &there))))
}

/// `(".claude", ".credentials.json")`
fn split(file: &str) -> (&str, &str) {
    file.rsplit_once('/').unwrap_or(("", file))
}

/// The file by that name, when it is a plain one and no link.
fn look(folder: &OwnedFd, name: &str) -> Option<Stat> {
    let stat = rustix::fs::statat(folder, name, AtFlags::SYMLINK_NOFOLLOW).ok()?;
    (FileType::from_raw_mode(stat.st_mode) == FileType::RegularFile).then_some(stat)
}

fn same(one: &Stat, other: &Stat) -> bool {
    one.st_dev == other.st_dev && one.st_ino == other.st_ino
}

fn is_newer(one: &Stat, other: &Stat) -> bool {
    (one.st_mtime, one.st_mtime_nsec) > (other.st_mtime, other.st_mtime_nsec)
}

/// Gives the file `from/name` the name `to/name` too, in place of what was
/// there. rv does not open it.
fn link(from: &OwnedFd, to: &OwnedFd, name: &str) -> io::Result<()> {
    let half = format!(".{name}.rv-{}", std::process::id());
    let _ = rustix::fs::unlinkat(to, &half, AtFlags::empty());
    rustix::fs::linkat(from, name, to, &half, AtFlags::empty())?;
    // It may have become a link meanwhile: then it is not taken.
    if look(to, &half).is_none() {
        let _ = rustix::fs::unlinkat(to, &half, AtFlags::empty());
        return Err(ErrorKind::InvalidData.into());
    }
    rustix::fs::renameat(to, &half, to, name).map_err(|why| {
        let _ = rustix::fs::unlinkat(to, &half, AtFlags::empty());
        why.into()
    })
}

fn open_dir(path: &Path) -> io::Result<OwnedFd> {
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    Ok(rustix::fs::open(path, flags, Mode::empty())?)
}

/// The folder `below` in `home`, by each name in the one before, so that none
/// of them can be a link. `None` when one is not there, unless `makes`.
fn open_below(home: &Path, below: &str, makes: bool) -> io::Result<Option<OwnedFd>> {
    let mut at = match open_dir(home) {
        Err(why) if why.kind() == ErrorKind::NotFound => return Ok(None),
        at => at?,
    };
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    for name in below.split('/').filter(|name| !name.is_empty()) {
        let next = match rustix::fs::openat(&at, name, flags, Mode::empty()) {
            Err(rustix::io::Errno::NOENT) if makes => {
                rustix::fs::mkdirat(&at, name, Mode::from_raw_mode(0o700))?;
                rustix::fs::openat(&at, name, flags, Mode::empty())?
            }
            Err(rustix::io::Errno::NOENT) => return Ok(None),
            next => next?,
        };
        at = next;
    }
    Ok(Some(at))
}

/// Copies a folder that a box wrote into a new one of rv's, following no
/// link. Links come as links.
fn copy_out(from: &OwnedFd, to: &Path, depth: usize, count: &mut usize) -> io::Result<()> {
    if depth > DEEPEST {
        return Err(ErrorKind::InvalidData.into());
    }
    let names: Vec<Vec<u8>> = Dir::read_from(from)?
        .filter_map(std::result::Result::ok)
        .map(|entry| entry.file_name().to_bytes().to_vec())
        .filter(|name| name != b"." && name != b"..")
        .collect();
    for name in names {
        *count += 1;
        if *count > MOST_FILES {
            return Err(ErrorKind::InvalidData.into());
        }
        let name = OsStr::from_bytes(&name);
        let Ok(stat) = rustix::fs::statat(from, name, AtFlags::SYMLINK_NOFOLLOW) else { continue };
        let path = to.join(name);
        match FileType::from_raw_mode(stat.st_mode) {
            FileType::Directory => {
                let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
                let inner = rustix::fs::openat(from, name, flags, Mode::empty())?;
                let mode = mode_of(&inner)?;
                std::fs::create_dir(&path)?;
                copy_out(&inner, &path, depth + 1, count)?;
                std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode | 0o700))?;
            }
            FileType::RegularFile => {
                // A pipe would keep rv waiting.
                let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
                let mut file = File::from(rustix::fs::openat(from, name, flags, Mode::empty())?);
                if !file.metadata()?.is_file() {
                    continue;
                }
                let mode = file.metadata()?.permissions().mode() & 0o777;
                let mut copy = File::create(&path)?;
                io::copy(&mut file, &mut copy)?;
                copy.set_permissions(std::fs::Permissions::from_mode(mode))?;
            }
            FileType::Symlink => {
                let target = rustix::fs::readlinkat(from, name, Vec::new())?;
                std::os::unix::fs::symlink(OsStr::from_bytes(target.as_bytes()), &path)?;
            }
            _ => {}
        }
    }
    Ok(())
}

/// Who may do what with a folder, without the bits that lend its owner's rights.
fn mode_of(folder: &OwnedFd) -> io::Result<u32> {
    let folder = File::from(folder.try_clone()?);
    Ok(folder.metadata()?.permissions().mode() & 0o777)
}

/// Copies rv's own programs into a new home. A Mac gives the copy the same
/// blocks until one of them changes.
fn copy_ours(from: &Path, to: &Path) -> io::Result<()> {
    std::fs::create_dir_all(to)?;
    for entry in from.read_dir()? {
        let entry = entry?;
        let (from, to) = (entry.path(), to.join(entry.file_name()));
        let kind = entry.file_type()?;
        if kind.is_symlink() {
            std::os::unix::fs::symlink(std::fs::read_link(&from)?, &to)?;
        } else if kind.is_dir() {
            copy_ours(&from, &to)?;
            std::fs::set_permissions(&to, std::fs::metadata(&from)?.permissions())?;
        } else if kind.is_file() {
            std::fs::copy(&from, &to)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests;
