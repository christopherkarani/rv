//! Whether this computer can run a box, and how much of it a box may use.

use std::path::Path;
#[cfg(target_os = "macos")]
use std::process::Command;

use rv_core::{Paths, Result};

use crate::engine::Size;
use crate::fetch::{self, Found};

/// Whether this computer can run a box.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Readiness {
    /// It can.
    Ready {
        /// What it is: "Apple Silicon · macOS 26.1".
        computer: String,
        /// Whether microsandbox is here. The first start gets it.
        has_engine: bool,
    },
    /// It cannot, and this says why and what to do.
    No(String),
}

/// The longest name of a socket that `msb` makes below its folder:
/// `/run/sandboxes/<24 letters>/control.sock`.
const SOCKET: usize = 52;

/// How long the name of a socket may be, without the zero at its end.
const LONGEST_SOCKET: usize = if cfg!(target_vendor = "apple") { 103 } else { 107 };

const NEEDED_ROOM: u64 = 2 * 1024 * 1024 * 1024;

/// Looks for the hypervisor, for the files rv needs, and at whether they are
/// the ones it was tested with. microsandbox itself may be missing: the first
/// start gets it.
#[must_use]
pub fn readiness(paths: &Paths) -> Readiness {
    let computer = match computer() {
        Ok(computer) => computer,
        Err(why) => return Readiness::No(why),
    };
    let folder = paths.boxes();
    let folder = folder.canonicalize().unwrap_or(folder);
    if let Some(over) = too_long(&folder) {
        return Readiness::No(format!(
            "The path of your home folder is {over} letters too long for the sockets a box needs."
        ));
    }
    if folder.to_string_lossy().contains([':', ',']) {
        return Readiness::No(
            "The path of your home folder has a colon or a comma in it, which boxes cannot use."
                .to_owned(),
        );
    }
    if !paths.helpers().join("rv-linux").is_file() {
        return Readiness::No(
            "rv's own file for boxes is missing. Install rv again; it comes with it.".to_owned(),
        );
    }
    match fetch::look(paths) {
        Found::Whole => Readiness::Ready { computer, has_engine: true },
        Found::Missing => Readiness::Ready { computer, has_engine: false },
        Found::Changed(file) => Readiness::No(format!(
            "{} is not the file rv was tested with, so rv does not run it. Remove it, and the \
             next start gets the right one.",
            file.display()
        )),
    }
}

fn too_long(folder: &Path) -> Option<usize> {
    let length = folder.as_os_str().len() + SOCKET;
    length.checked_sub(LONGEST_SOCKET).filter(|over| *over > 0)
}

/// Values the system knows itself by.
#[cfg(target_os = "macos")]
fn system(names: &[&str]) -> Vec<String> {
    let output = Command::new("/usr/sbin/sysctl").arg("-n").args(names).output();
    let text = output.map(|output| output.stdout).unwrap_or_default();
    String::from_utf8_lossy(&text).lines().map(str::to_owned).collect()
}

#[cfg(target_os = "macos")]
fn computer() -> Result<String, String> {
    if cfg!(not(target_arch = "aarch64")) {
        return Err("Boxes need a Mac with Apple Silicon. rv guards your agents here.".to_owned());
    }
    let mut values = system(&["kern.osproductversion", "kern.hv_support"]).into_iter();
    let version = values.next().unwrap_or_default();
    let major: u32 = version.split('.').next().and_then(|v| v.parse().ok()).unwrap_or(0);
    if major < 14 {
        return Err(format!("Boxes need macOS 14 or later, and this is {version}."));
    }
    if values.next().as_deref() != Some("1") && !fetch::is_test_engine() {
        return Err("macOS does not let this Mac run virtual machines, which a box is. That is \
                    so when this Mac is a virtual machine itself."
            .to_owned());
    }
    Ok(format!("Apple Silicon · macOS {version}"))
}

#[cfg(not(target_os = "macos"))]
fn computer() -> Result<String, String> {
    if fetch::is_test_engine() {
        return Ok("Linux · no hypervisor asked".to_owned());
    }
    match std::fs::File::options().read(true).write(true).open("/dev/kvm") {
        Ok(_) => Ok(format!("Linux · KVM on {}", std::env::consts::ARCH)),
        Err(why) if why.kind() == std::io::ErrorKind::PermissionDenied => {
            Err("You may not use /dev/kvm, which boxes run on. Add yourself to its group: \
             sudo usermod -aG kvm $USER"
                .to_owned())
        }
        Err(_) => Err("This computer has no /dev/kvm, so it cannot run boxes.".to_owned()),
    }
}

/// What a box may use, when so many others run already.
///
/// # Errors
///
/// When the disk is nearly full.
pub fn size(paths: &Paths, others: usize) -> Result<Size> {
    let folder = paths.root();
    let disk = rustix::fs::statvfs(folder)
        .map_err(|why| rv_core::Error::file("Reading", folder)(why.into()))?;
    let free = disk.f_bavail.saturating_mul(disk.f_frsize);
    if free < NEEDED_ROOM {
        return Err(rv_core::Error::NotHere(format!(
            "The disk has {} MB free, and a box needs 2 GB. Make some room, then start again.",
            free / 1_000_000
        )));
    }
    let processors = std::thread::available_parallelism().map_or(2, std::num::NonZero::get);
    Ok(share(memory(), processors, free, others))
}

/// Half of the memory for all boxes together, all processors but two, and
/// half of what is free on the disk. A box takes memory only as it needs it,
/// and an agent with a browser and a dev server beside it needs some.
fn share(memory: u64, processors: usize, free: u64, others: usize) -> Size {
    const MB: u64 = 1024 * 1024;
    let least = (memory / MB / 4).clamp(2048, 4096);
    let memory = memory / MB / 2 / (others as u64 + 1);
    Size {
        processors: u8::try_from(processors.saturating_sub(2).clamp(1, 8)).unwrap_or(1),
        memory: u32::try_from(memory.clamp(least, 8192) / 256 * 256).unwrap_or(2048),
        disk: (free / MB / 2).clamp(1024, 65_536),
    }
}

/// All of the computer's memory, in bytes.
#[cfg(target_os = "macos")]
fn memory() -> u64 {
    system(&["hw.memsize"]).first().and_then(|size| size.parse().ok()).unwrap_or(0)
}

#[cfg(not(target_os = "macos"))]
fn memory() -> u64 {
    let text = std::fs::read_to_string("/proc/meminfo").unwrap_or_default();
    let line = text.lines().find_map(|line| line.strip_prefix("MemTotal:"));
    let size = line.and_then(|line| line.trim().trim_end_matches(" kB").parse::<u64>().ok());
    size.unwrap_or(0) * 1024
}

#[cfg(test)]
mod tests {
    use super::*;

    const GB: u64 = 1024 * 1024 * 1024;

    #[test]
    fn the_longest_home_folder_that_fits() {
        let boxes = |home: &str| Paths::at(Path::new(home).join(".rv2"), home).boxes();
        let user = |letters: usize| boxes(&format!("/Users/{}", "n".repeat(letters)));
        // A Mac's limit, wherever this test runs.
        let fits = |letters| user(letters).as_os_str().len() + SOCKET <= 103;
        assert!(fits(35) && !fits(36));
        let longest = LONGEST_SOCKET - SOCKET;
        assert_eq!(too_long(Path::new(&"/".repeat(longest))), None);
        assert_eq!(too_long(Path::new(&"/".repeat(longest + 2))), Some(2));
    }

    #[test]
    fn a_box_leaves_enough_for_the_rest() {
        let size = |memory, processors, free, others| {
            let size = share(memory * GB, processors, free * GB, others);
            (size.memory, size.processors, size.disk)
        };
        assert_eq!(size(16, 10, 500, 0), (8192, 8, 65_536));
        assert_eq!(size(16, 10, 500, 1), (4096, 8, 65_536));
        assert_eq!(size(16, 10, 500, 5), (4096, 8, 65_536));
        assert_eq!(size(8, 8, 20, 0), (4096, 6, 10_240));
        assert_eq!(size(8, 8, 20, 2), (2048, 6, 10_240));
        assert_eq!(size(4, 2, 3, 5), (2048, 1, 1536));
        assert_eq!(size(128, 24, 900, 0), (8192, 8, 65_536));
    }

    #[test]
    fn a_missing_file_is_said() {
        let home = tempfile::tempdir().unwrap();
        let paths = Paths::at(home.path().join(".rv2"), home.path());
        std::fs::create_dir_all(paths.helpers()).unwrap();
        let Readiness::No(why) = readiness(&paths) else { panic!("ready without its files") };
        assert!(why.ends_with('.') || why.ends_with("$USER"), "{why}");
    }
}
