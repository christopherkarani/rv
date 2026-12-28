//! What rv gets from the internet the first time: microsandbox, two files of
//! its maker's release, and the browser for boxes. rv uses none of it unless
//! it is what rv was tested with.

use std::fs::{File, Permissions};
use std::io::{self, Read as _};
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use rv_core::{Error, Paths, Result};
use sha2::{Digest as _, Sha256};

/// The microsandbox release rv was tested with. Its command line may change
/// between releases, so an update is a change to this crate.
pub const ENGINE_VERSION: &str = "0.8.7";

const RELEASES: &str = "https://github.com/superradcompany/microsandbox/releases/download";

/// One file of the release for this computer.
#[derive(Debug)]
struct Part {
    /// What it is called in the release.
    name: &'static str,
    /// What it is called here. `msb` finds its library by this name.
    file: &'static str,
    sha256: &'static str,
    size: u64,
}

const MAC: [Part; 2] = [
    Part {
        name: "msb-darwin-aarch64",
        file: "msb",
        sha256: "5f2392c9ff838fb6df111d9c178592b5362c57eb29401ebdb0f04c6d58fed1ac",
        size: 49_154_432,
    },
    Part {
        name: "libkrunfw-darwin-aarch64.dylib",
        file: "libkrunfw.5.dylib",
        sha256: "ffce321daf9a1d17c4d6fe6d54104ccce45815630ae6daa81e281050d8055da7",
        size: 24_933_536,
    },
];
const LINUX_ARM: [Part; 2] = [
    Part {
        name: "msb-linux-aarch64",
        file: "msb",
        sha256: "56130a88978547d97e783e84ac5a95670d3a574d8d954c0c52fb52ba713185f9",
        size: 54_059_760,
    },
    Part {
        name: "libkrunfw-linux-aarch64.so",
        file: "libkrunfw.so.5.6.1",
        sha256: "652f4d827cd4c86457d56bd4530a16dd2304afd6f080e12e8f4137bb83637abd",
        size: 24_971_248,
    },
];
const LINUX_INTEL: [Part; 2] = [
    Part {
        name: "msb-linux-x86_64",
        file: "msb",
        sha256: "bb2eca72f33bd845c65c7f693d4e12a2e1c0bab3d6c931aef84af6173b15fc5e",
        size: 66_124_984,
    },
    Part {
        name: "libkrunfw-linux-x86_64.so",
        file: "libkrunfw.so.5.6.1",
        sha256: "2b7ac057570c7b83ea418ddb88e5b6f1767427c3bf341837cc47123fdc83e161",
        size: 21_628_880,
    },
];

/// Chromium for a box, with the libraries and fonts that the image lacks:
/// Debian's own build, as rv's image [`BROWSER_IMAGE`] has it. The size is that
/// of the packed file.
const BROWSER: Part = if cfg!(target_arch = "x86_64") {
    Part {
        name: "browser-amd64",
        file: "browser",
        sha256: "22133d7239a374097d3cffc3720d4111bde811e560209f7fe98ebb6e0408dd87",
        size: 157_377_622,
    }
} else {
    Part {
        name: "browser-arm64",
        file: "browser",
        sha256: "edc47715c5be137e5124c4b8b32acb6105f711389962012435faf47e1e43ceb3",
        size: 163_698_273,
    }
};
const BROWSER_IMAGE: &str = "christopherkarani/rv-agent-browser";

/// How large the browser's download is.
pub const BROWSER_SIZE: u64 = BROWSER.size;

/// The two files for this kind of computer, `msb` first.
const fn parts() -> &'static [Part; 2] {
    if cfg!(target_os = "macos") {
        &MAC
    } else if cfg!(target_arch = "aarch64") {
        &LINUX_ARM
    } else {
        &LINUX_INTEL
    }
}

/// What is there of microsandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Found {
    Whole,
    /// The first start gets it.
    Missing,
    /// This file is not the one rv was tested with.
    Changed(PathBuf),
}

pub(crate) fn program(paths: &Paths) -> PathBuf {
    paths.helpers().join(parts()[0].file)
}

pub(crate) fn library(paths: &Paths) -> PathBuf {
    paths.helpers().join(parts()[1].file)
}

/// Reads both files whole, on every start: nothing else tells whether they
/// are the right ones.
pub(crate) fn look(paths: &Paths) -> Found {
    if is_test_engine() {
        return Found::Whole;
    }
    let mut found = Found::Whole;
    for part in parts() {
        let path = paths.helpers().join(part.file);
        match is_right(&path, part) {
            Ok(true) => {}
            Err(why) if why.kind() == io::ErrorKind::NotFound => found = Found::Missing,
            Ok(false) | Err(_) => return Found::Changed(path),
        }
    }
    found
}

/// rv's own tests put an `msb` in place that boots nothing. A released rv
/// has no such door.
pub(crate) fn is_test_engine() -> bool {
    cfg!(debug_assertions) && std::env::var_os("RV_TEST_MSB").is_some()
}

fn is_right(path: &Path, part: &Part) -> io::Result<bool> {
    let mut file = File::open(path)?;
    if file.metadata()?.len() != part.size {
        return Ok(false);
    }
    let mut hash = Sha256::new();
    let mut buffer = vec![0; 1024 * 1024];
    loop {
        match file.read(&mut buffer)? {
            0 => break,
            read => hash.update(buffer.get(..read).unwrap_or(&[])),
        }
    }
    let hash: String = hash.finalize().iter().map(|byte| format!("{byte:02x}")).collect();
    Ok(hash == part.sha256)
}

/// Gets what is missing with the system's `curl`, and goes on where an
/// earlier start stopped. `tick` gets the bytes that are here and all of
/// them; `false` ends it.
///
/// # Errors
///
/// When there is no connection, the disk is full, or a file is not the
/// expected one, which is then removed.
pub fn fetch(paths: &Paths, tick: &mut dyn FnMut(u64, u64) -> bool) -> Result<bool> {
    let folder = paths.helpers();
    std::fs::create_dir_all(&folder).map_err(Error::file("Making", &folder))?;
    let all = parts().iter().map(|part| part.size).sum();
    let mut done = 0;
    for part in parts() {
        let path = folder.join(part.file);
        let half = folder.join(format!("{}.part", part.name));
        if !is_right(&path, part).unwrap_or(false) {
            let from = || Ok(vec![format!("{RELEASES}/v{ENGINE_VERSION}/{}", part.name)]);
            if !get(part, &half, from, &mut |bytes| tick(done + bytes, all))? {
                return Ok(false);
            }
            std::fs::set_permissions(&half, Permissions::from_mode(0o755))
                .and_then(|()| std::fs::rename(&half, &path))
                .map_err(Error::file("Writing", &path))?;
        }
        done += part.size;
        if !tick(done, all) {
            return Ok(false);
        }
    }
    Ok(true)
}

/// The browser's folder, for [`Boot::browser`](crate::engine::Boot::browser).
/// It has the hash of what is in it as its name: a newer rv gets a newer one.
#[must_use]
pub fn browser(paths: &Paths) -> PathBuf {
    let version = BROWSER.sha256.get(..12).unwrap_or_default();
    paths.helpers().join(BROWSER.file).join(version)
}

/// Whether [`fetch_browser`] got it. This is the last of it to come.
#[must_use]
pub fn has_browser(paths: &Paths) -> bool {
    browser(paths).join("bin/chromium").exists()
}

/// How much of the browser is here, whoever gets it.
#[must_use]
pub fn browser_arrived(paths: &Paths) -> u64 {
    if has_browser(paths) {
        return BROWSER_SIZE;
    }
    std::fs::metadata(packed_browser(paths)).map_or(0, |half| half.len().min(BROWSER_SIZE))
}

fn packed_browser(paths: &Paths) -> PathBuf {
    browser(paths).with_file_name(format!("{}.part", BROWSER.name))
}

/// Gets the browser. `tick` is as in [`fetch`]. A box that runs already may
/// have its folder, and finds it there from then on.
///
/// # Errors
///
/// As [`fetch`].
pub fn fetch_browser(paths: &Paths, tick: &mut dyn FnMut(u64, u64) -> bool) -> Result<bool> {
    let place = browser(paths);
    let all = place.parent().unwrap_or(&place).to_owned();
    std::fs::create_dir_all(&all).map_err(Error::file("Making", &all))?;
    let half = packed_browser(paths);
    if !get(&BROWSER, &half, from_registry, &mut |bytes| tick(bytes, BROWSER.size))? {
        return Ok(false);
    }
    let new = all.join("new");
    let _ = std::fs::remove_dir_all(&new);
    std::fs::create_dir_all(&new).map_err(Error::file("Making", &new))?;
    // Others than this user read it in the box, so the modes matter.
    let done = Command::new("tar").arg("-xpzf").arg(&half).arg("-C").arg(&new).output();
    let failed = |why: String| Error::Program { program: "tar".to_owned(), why };
    let done = done
        .map_err(|why| failed(format!("could not be started: {}", rv_core::error::said(&why))))?;
    if !done.status.success() {
        let _ = std::fs::remove_dir_all(&new);
        let said = String::from_utf8_lossy(&done.stderr).lines().next().unwrap_or("").to_owned();
        return Err(failed(format!("could not unpack the browser: {said}")));
    }
    move_in(&new, &place).map_err(Error::file("Making", &place))?;
    // What remains is what an earlier rv used, and the packed file.
    for entry in all.read_dir().into_iter().flatten().flatten().map(|entry| entry.path()) {
        if entry != place {
            let _ = std::fs::remove_dir_all(&entry).or_else(|_| std::fs::remove_file(&entry));
        }
    }
    Ok(true)
}

/// Moves what is in one folder into another, which stays the same folder.
/// The programs come last: with them it is whole.
fn move_in(from: &Path, to: &Path) -> io::Result<()> {
    std::fs::create_dir_all(to)?;
    std::fs::set_permissions(to, std::fs::metadata(from)?.permissions())?;
    // What another rv left halfway.
    for old in to.read_dir()? {
        let old = old?.path();
        if old.symlink_metadata()?.is_dir() {
            std::fs::remove_dir_all(old)?;
        } else {
            std::fs::remove_file(old)?;
        }
    }
    let mut names: Vec<_> =
        from.read_dir()?.map(|one| one.map(|one| one.file_name())).collect::<io::Result<_>>()?;
    names.sort_by_key(|name| name == "bin");
    names.iter().try_for_each(|name| std::fs::rename(from.join(name), to.join(name)))
}

/// The words for `curl` to get the browser's file out of its image. The
/// registry gives everybody a pass for what is public, and wants to see it.
fn from_registry() -> Result<Vec<String>> {
    #[derive(serde::Deserialize)]
    struct Pass {
        token: String,
    }
    let failed = |why: &str| Error::Program {
        program: "curl".to_owned(),
        why: format!("could not get the browser: {why}"),
    };
    let asks = format!("https://ghcr.io/token?scope=repository:{BROWSER_IMAGE}:pull");
    let answer = curl().arg(asks).output().map_err(|why| failed(&why.to_string()))?;
    if !answer.status.success() {
        let said = String::from_utf8_lossy(&answer.stderr).into_owned();
        return Err(failed(said.lines().next().unwrap_or("it did not say why")));
    }
    let pass: Pass = serde_json::from_slice(&answer.stdout)
        .map_err(|_| failed("ghcr.io gave an answer rv cannot read"))?;
    let hash = BROWSER.sha256;
    Ok(vec![
        "--header".to_owned(),
        format!("Authorization: Bearer {}", pass.token),
        format!("https://ghcr.io/v2/{BROWSER_IMAGE}/blobs/sha256:{hash}"),
    ])
}

/// Gets one file whole, or says `false` when `tick` ended it. `from` has the
/// last words for `curl`.
fn get(
    part: &Part,
    half: &Path,
    from: impl FnOnce() -> Result<Vec<String>>,
    tick: &mut dyn FnMut(u64) -> bool,
) -> Result<bool> {
    if is_right(half, part).unwrap_or(false) {
        return Ok(true);
    }
    if !download(part, &from()?, half, tick)? {
        return Ok(false);
    }
    if is_right(half, part).map_err(Error::file("Reading", half))? {
        return Ok(true);
    }
    let _ = std::fs::remove_file(half);
    Err(Error::Damaged {
        path: half.to_owned(),
        why: "it is not the file that rv was tested with, so rv removed it. Try again; if it \
              happens twice, something changes your downloads"
            .to_owned(),
    })
}

/// `curl`, over secure connections only.
fn curl() -> Command {
    let mut curl = Command::new("curl");
    curl.args(["--fail", "--silent", "--show-error", "--location", "--retry", "3"])
        .args(["--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "20"])
        .stdin(Stdio::null());
    curl
}

fn download(
    part: &Part,
    from: &[String],
    to: &Path,
    tick: &mut dyn FnMut(u64) -> bool,
) -> Result<bool> {
    let failed = |why: String| Error::Program { program: "curl".to_owned(), why };
    if to.metadata().is_ok_and(|meta| meta.len() >= part.size) {
        let _ = std::fs::remove_file(to);
    }
    let mut curl = curl()
        .args(["--continue-at", "-", "--speed-limit", "1", "--speed-time", "60", "--output"])
        .arg(to)
        .args(from)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|why| failed(format!("could not be started: {}", rv_core::error::said(&why))))?;
    loop {
        if let Some(status) = curl.try_wait().map_err(|why| failed(why.to_string()))? {
            if status.success() {
                return Ok(true);
            }
            let mut said = String::new();
            let _ = curl.stderr.take().map(|mut stderr| stderr.read_to_string(&mut said));
            let line = said.lines().next().unwrap_or("it did not say why").to_owned();
            return Err(failed(format!("could not get {}: {line}", part.name)));
        }
        if !tick(to.metadata().map_or(0, |meta| meta.len()).min(part.size)) {
            let _ = curl.kill();
            let _ = curl.wait();
            return Ok(false);
        }
        std::thread::sleep(Duration::from_millis(80));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn paths() -> (tempfile::TempDir, Paths) {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv"), home.path());
        std::fs::create_dir_all(paths.helpers()).unwrap();
        (home, paths)
    }

    #[test]
    fn a_file_that_is_not_the_pinned_one_is_refused() {
        let (_home, paths) = paths();
        assert_eq!(look(&paths), Found::Missing);
        // As large as the right one.
        let file = File::create(program(&paths)).unwrap();
        file.set_len(parts()[0].size).unwrap();
        assert_eq!(look(&paths), Found::Changed(program(&paths)));
    }

    #[test]
    fn every_pin_is_a_whole_hash() {
        for part in MAC.iter().chain(&LINUX_ARM).chain(&LINUX_INTEL).chain([&BROWSER]) {
            assert_eq!(part.sha256.len(), 64, "{}", part.name);
        }
    }

    #[test]
    #[ignore = "gets 90 MB from the internet"]
    fn the_release_is_the_pinned_one() {
        let (_home, paths) = paths();
        let mut calls = 0;
        // Stopped in the middle, and picked up again.
        let half = fetch(&paths, &mut |done, all| {
            calls += 1;
            done < all / 4
        });
        assert!(!half.unwrap());
        assert!(fetch(&paths, &mut |_, _| true).unwrap() && calls > 1);
        assert_eq!(look(&paths), Found::Whole);
        let version = Command::new(program(&paths)).arg("--version").output().unwrap();
        assert_eq!(
            String::from_utf8(version.stdout).unwrap().trim(),
            format!("msb {ENGINE_VERSION}")
        );
    }

    #[test]
    fn a_folder_that_a_box_has_gets_filled() {
        let (home, _) = paths();
        let (from, to) = (home.path().join("new"), home.path().join("place"));
        for file in ["new/bin/chromium", "new/lib/a", "new/fonts.conf", "place/lib/half"] {
            let file = home.path().join(file);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(file, "").unwrap();
        }
        let number = || std::os::unix::fs::MetadataExt::ino(&std::fs::metadata(&to).unwrap());
        let before = number();
        move_in(&from, &to).unwrap();
        assert_eq!(number(), before, "the same folder");
        assert!(to.join("bin/chromium").exists() && to.join("fonts.conf").exists());
        assert!(to.join("lib/a").exists() && !to.join("lib/half").exists());
    }

    #[test]
    #[ignore = "gets 160 MB from the internet"]
    fn the_browser_is_the_pinned_one() {
        let (_home, paths) = paths();
        std::fs::create_dir_all(paths.helpers().join("browser/older/bin")).unwrap();
        assert!(!fetch_browser(&paths, &mut |done, all| done < all / 4).unwrap());
        assert!(!has_browser(&paths) && browser_arrived(&paths) >= BROWSER_SIZE / 4);
        assert!(fetch_browser(&paths, &mut |_, _| true).unwrap() && has_browser(&paths));
        let left: Vec<_> = paths.helpers().join("browser").read_dir().unwrap().collect();
        assert_eq!(left.len(), 1);
        let shell = browser(&paths).join("chromium/headless-shell");
        assert_eq!(std::fs::metadata(shell).unwrap().permissions().mode() & 0o777, 0o755);
    }
}
