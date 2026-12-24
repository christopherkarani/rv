//! microsandbox itself: two files that rv gets from their maker's release
//! the first time, and never runs unless they are the ones it was tested
//! with.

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
            if !is_right(&half, part).unwrap_or(false)
                && !download(part, &half, &mut |bytes| tick(done + bytes, all))?
            {
                return Ok(false);
            }
            if !is_right(&half, part).map_err(Error::file("Reading", &half))? {
                let _ = std::fs::remove_file(&half);
                return Err(Error::Damaged {
                    path: half,
                    why: "it is not the file that rv was tested with, so rv removed it. Try \
                          again; if it happens twice, something changes your downloads"
                        .to_owned(),
                });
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

fn download(part: &Part, to: &Path, tick: &mut dyn FnMut(u64) -> bool) -> Result<bool> {
    let failed = |why: String| Error::Program { program: "curl".to_owned(), why };
    if to.metadata().is_ok_and(|meta| meta.len() >= part.size) {
        let _ = std::fs::remove_file(to);
    }
    let mut curl = Command::new("curl")
        .args(["--fail", "--silent", "--show-error", "--location", "--continue-at", "-"])
        .args(["--proto", "=https", "--proto-redir", "=https", "--retry", "3"])
        .args(["--connect-timeout", "20", "--speed-limit", "1", "--speed-time", "60", "--output"])
        .arg(to)
        .arg(format!("{RELEASES}/v{ENGINE_VERSION}/{}", part.name))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|why| failed(format!("could not be started: {why}")))?;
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
        let paths = Paths::at(home.path().join(".rv2"), home.path());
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
        for part in MAC.iter().chain(&LINUX_ARM).chain(&LINUX_INTEL) {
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
}
