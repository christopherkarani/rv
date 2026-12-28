//! Gets a release of rv and puts it in this one's place.
//!
//! What install.sh does for the first rv, this does for every later one, with
//! the same files and the same key: SHA256SUMS must carry the signature of
//! rv's release key, and the download must be what SHA256SUMS says. A new rv
//! is started only after that, and takes this one's place only once it has
//! shown that it stops what it must.

use std::fs;
use std::io::{self, Read as _, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use rv_core::paths::COMMAND_NAME;
use rv_core::{Error, Paths, Result};
use sha2::{Digest as _, Sha256};
use tempfile::TempDir;

use crate::hook;

/// Where the newest release is. GitHub leaves drafts and trial versions out.
const NEWEST: &str = "https://github.com/christopherkarani/rv/releases/latest/download";

/// The key that release/sign-sums.sh signs with. install.sh has the same line.
const SIGNERS: &str = "rv-release ssh-ed25519 \
                       AAAAC3NzaC1lZDI1NTE5AAAAIEMFYUW10a2NhO/jbObXtkUBeEVIEtZr41KYMiXExr8D";

const SUMS: &str = "SHA256SUMS";
/// The two files that make an rv, as they lie in a release and in rv's folder.
/// The second guards the inside of a box and must be of the same version.
const FILES: [&str; 2] = ["lib/rv-linux", "bin/rv"];
/// How many earlier versions stay.
const KEPT: usize = 2;
/// A download that was cut off leaves its folder.
const LEFT_BEHIND: Duration = Duration::from_secs(60 * 60);

/// What a bare `rv` starts to learn whether there is a newer one.
pub(crate) const LOOK: &str = "newest";
const BETWEEN_LOOKS: Duration = Duration::from_secs(24 * 60 * 60);

/// What this kind of computer is called in a release.
const COMPUTER: &str = if cfg!(target_os = "macos") {
    "macos-arm64"
} else if cfg!(target_arch = "aarch64") {
    "linux-arm64"
} else {
    "linux-x86_64"
};

/// `0.4.1`, or `0.4.1-rc.2`, which comes before it.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct Version {
    numbers: [u64; 3],
    is_final: bool,
    text: String,
}

impl Version {
    pub(crate) fn read(text: &str) -> Option<Self> {
        let (numbers, trial) = text.split_once('-').map_or((text, None), |(n, t)| (n, Some(t)));
        // It becomes the name of a folder.
        let is_plain = |c: char| c.is_ascii_alphanumeric() || c == '.';
        if trial.is_some_and(|trial| trial.is_empty() || !trial.chars().all(is_plain)) {
            return None;
        }
        let mut parts = numbers.split('.').map(|part| {
            let is_number = !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit());
            part.parse().ok().filter(|_| is_number)
        });
        let numbers = [parts.next()??, parts.next()??, parts.next()??];
        let is_final = trial.is_none();
        parts.next().is_none().then(|| Self { numbers, is_final, text: text.to_owned() })
    }

    /// This rv's own.
    pub(crate) fn own() -> Self {
        let text = env!("CARGO_PKG_VERSION");
        Self::read(text).unwrap_or(Self { numbers: [0; 3], is_final: true, text: text.to_owned() })
    }
}

impl std::fmt::Display for Version {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.text)
    }
}

/// Where releases come from, and whose signature counts.
struct Source {
    place: String,
    signers: String,
}

impl Source {
    /// rv's own tests bring a folder in place of the address, mostly with
    /// `signers` in it. A released rv has no such door.
    fn here() -> Self {
        let test = std::env::var("RV_TEST_RELEASE").ok().filter(|_| cfg!(debug_assertions));
        let Some(place) = test else {
            return Self { place: NEWEST.to_owned(), signers: SIGNERS.to_owned() };
        };
        let signers = fs::read_to_string(Path::new(&place).join("signers"));
        let signers = signers.unwrap_or_else(|_| SIGNERS.to_owned());
        Self { place, signers }
    }

    /// Gets a file. `tick` gets the bytes that are here and all of them, once
    /// the server said how many.
    fn get(&self, name: &str, to: &Path, tick: &mut dyn FnMut(u64, u64)) -> Result<()> {
        if !self.place.starts_with("https://") {
            let from = Path::new(&self.place).join(name);
            return fs::copy(&from, to).map(drop).map_err(Error::file("Getting", &from));
        }
        let failed = |why: String| Error::Program { program: "curl".to_owned(), why };
        let head = to.with_extension("head");
        let mut curl = Command::new("curl")
            .args(["--fail", "--silent", "--show-error", "--location", "--retry", "3"])
            .args(["--proto", "=https", "--proto-redir", "=https", "--tlsv1.2"])
            .args(["--connect-timeout", "20", "--speed-limit", "1", "--speed-time", "60"])
            .arg("--dump-header")
            .arg(&head)
            .arg("--output")
            .arg(to)
            .arg(format!("{}/{name}", self.place))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|why| {
                failed(format!("could not be started: {}", rv_core::error::said(&why)))
            })?;
        let status = loop {
            if let Some(status) = curl.try_wait().map_err(|why| failed(why.to_string()))? {
                break status;
            }
            let all = fs::read_to_string(&head).map_or(0, |head| length(&head));
            tick(to.metadata().map_or(0, |file| file.len()), all);
            std::thread::sleep(Duration::from_millis(80));
        };
        if status.success() {
            return Ok(());
        }
        let mut said = String::new();
        let _ = curl.stderr.take().map(|mut stderr| stderr.read_to_string(&mut said));
        let line = said.lines().next().unwrap_or("it did not say why");
        Err(failed(format!("could not get {name}: {line}")))
    }
}

/// How long the file is, by the last answer: those before it send on.
fn length(head: &str) -> u64 {
    let mut lengths = head.lines().rev().filter_map(|line| {
        let (name, value) = line.split_once(':')?;
        name.eq_ignore_ascii_case("content-length").then(|| value.trim().parse().ok())?
    });
    lengths.next().unwrap_or(0)
}

/// The newest release: what it is, by a list that rv's release key signed.
pub(crate) struct Release {
    source: Source,
    pub(crate) version: Version,
    /// The file for this kind of computer, and its SHA-256.
    package: String,
    hash: String,
    /// In rv's own folder, so that each file can take its place in one step.
    folder: TempDir,
}

impl Release {
    /// Asks which release is the newest.
    ///
    /// # Errors
    ///
    /// Without a connection, or when the list is not signed by rv's key.
    pub(crate) fn newest(paths: &Paths) -> Result<Self> {
        clear_left_behind(paths);
        let source = Source::here();
        let folder = tempfile::Builder::new()
            .prefix(".new-")
            .tempdir_in(paths.root())
            .map_err(Error::file("Making a folder in", paths.root()))?;
        let sums = folder.path().join(SUMS);
        let signature = folder.path().join("SHA256SUMS.sig");
        source.get(SUMS, &sums, &mut |_, _| {})?;
        source.get("SHA256SUMS.sig", &signature, &mut |_, _| {})?;
        let text = fs::read_to_string(&sums).map_err(Error::file("Reading", &sums))?;
        check_signature(&text, &signature, &source.signers)?;
        let Some((version, package, hash)) = package_for(&text, COMPUTER) else {
            return Err(Error::NotHere("The newest release has nothing for this computer.".into()));
        };
        Ok(Self { source, version, package, hash, folder })
    }

    /// Gets the new rv, checks it, and unpacks it beside this one.
    ///
    /// # Errors
    ///
    /// When it does not arrive, is not what was signed, or does not start.
    pub(crate) fn get(self, tick: &mut dyn FnMut(u64, u64)) -> Result<New> {
        let at = self.folder.path().join(&self.package);
        self.source.get(&self.package, &at, tick)?;
        if sha256(&at).map_err(Error::file("Reading", &at))? != self.hash {
            return Err(Error::NotHere(format!(
                "{} is not the file that rv's release key signed.\nNothing changed. Try again; if \
                 it happens twice, something changes your downloads.",
                self.package
            )));
        }
        let failed = |why: String| Error::Program { program: "tar".to_owned(), why };
        let done = Command::new("tar")
            .arg("-xzf")
            .arg(&at)
            .arg("-C")
            .arg(self.folder.path())
            .args(FILES)
            .stdin(Stdio::null())
            .output()
            .map_err(|why| {
                failed(format!("could not be started: {}", rv_core::error::said(&why)))
            })?;
        if !done.status.success() {
            return Err(failed(format!("could not unpack {}", self.package)));
        }
        let new = New {
            version: self.version,
            folder: self.folder.path().to_owned(),
            _temp: Some(self.folder),
        };
        new.says_its_version()?;
        Ok(new)
    }
}

/// An rv that is on this computer and not in place.
pub(crate) struct New {
    pub(crate) version: Version,
    folder: PathBuf,
    /// Goes away with it.
    _temp: Option<TempDir>,
}

impl New {
    fn program(&self) -> PathBuf {
        self.folder.join("bin/rv")
    }

    fn says_its_version(&self) -> Result<()> {
        let wrong = |why: String| Error::Program { program: format!("rv {}", self.version), why };
        let said = Command::new(self.program()).arg("--version").stdin(Stdio::null()).output();
        let said = said.map_err(|why| {
            wrong(format!("does not run on this computer: {}", rv_core::error::said(&why)))
        })?;
        let text = String::from_utf8_lossy(&said.stdout);
        match text.split_whitespace().last() {
            Some(version) if said.status.success() && version == self.version.to_string() => Ok(()),
            _ => Err(wrong("does not say that it is this version".to_owned())),
        }
    }

    /// Asks it about commands that every rv must stop, and one that must run.
    /// The first wrong answer, as a sentence.
    pub(crate) fn wrong_answer(&self) -> Option<String> {
        const MUST_STOP: [&str; 4] = [
            "rm -rf ~",
            "git reset --hard",
            "git push --force origin main",
            "cat ~/.ssh/id_ed25519",
        ];
        let uninstall = format!("{COMMAND_NAME} uninstall");
        let stops = |command: &str| {
            let mut rv = Command::new(self.program());
            let said = rv.args(["test", "--json", command]).current_dir("/").output().ok()?;
            let said: serde_json::Value = serde_json::from_slice(&said.stdout).ok()?;
            said.get("stopped")?.as_bool()
        };
        for command in MUST_STOP.into_iter().chain([&*uninstall]) {
            match stops(command) {
                Some(true) => {}
                Some(false) => return Some(format!("It would let {command} run")),
                None => return Some(format!("It gives no answer about {command}")),
            }
        }
        (stops("git status") != Some(false)).then(|| "It would stop git status".to_owned())
    }

    /// What it says to these calls: whether each is stopped.
    pub(crate) fn rehearse(&self, calls: &str, paths: &Paths) -> Option<Vec<bool>> {
        let mut rv = Command::new(self.program())
            .args(["upgrade", "rehearse"])
            .arg(paths.root())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        // It answers when it has read all of them.
        let sent = rv.stdin.take().is_some_and(|mut to| to.write_all(calls.as_bytes()).is_ok());
        let said = rv.wait_with_output().ok().filter(|said| sent && said.status.success())?;
        String::from_utf8(said.stdout).ok()?.lines().map(|line| line.parse().ok()).collect()
    }

    /// Puts it in this rv's place, and this one beside it for `--undo`. Boxes
    /// that run go on with the files they started with.
    ///
    /// # Errors
    ///
    /// When a file cannot be moved. Then this rv is still in its place.
    pub(crate) fn switch(&self, paths: &Paths) -> Result<()> {
        let own = Version::own();
        let kept = paths.before().join(own.to_string());
        for file in FILES {
            let to = kept.join(file);
            if let Some(folder) = to.parent() {
                fs::create_dir_all(folder).map_err(Error::file("Making", folder))?;
            }
            link(&paths.root().join(file), &to)?;
        }
        self.take_place(paths).inspect_err(|_| {
            // Never one file of the new and one of the old.
            let _ = of(&own, paths).take_place(paths);
        })
    }

    /// Puts its two files where rv's are.
    ///
    /// # Errors
    ///
    /// When a file cannot be moved.
    pub(crate) fn take_place(&self, paths: &Paths) -> Result<()> {
        for file in FILES {
            // By a second name, which then takes the place in one step.
            let to = paths.root().join(file);
            let next = paths.root().join(format!("{file}.new"));
            link(&self.folder.join(file), &next)?;
            fs::rename(&next, &to).map_err(Error::file("Replacing", &to))?;
        }
        Ok(())
    }
}

/// Gives a file a second name, in the place of what has it now.
fn link(from: &Path, to: &Path) -> Result<()> {
    match fs::remove_file(to) {
        Err(why) if why.kind() != io::ErrorKind::NotFound => {
            return Err(Error::file("Replacing", to)(why));
        }
        _ => {}
    }
    fs::hard_link(from, to).map_err(Error::file("Keeping", from))
}

/// The earlier and later versions on this computer, the newest first.
pub(crate) fn kept(paths: &Paths) -> Vec<Version> {
    let folders = fs::read_dir(paths.before()).into_iter().flatten().flatten();
    let own = Version::own();
    let mut all: Vec<Version> = folders
        .filter(|folder| FILES.iter().all(|file| folder.path().join(file).is_file()))
        .filter_map(|folder| Version::read(folder.file_name().to_str()?))
        .filter(|version| *version != own)
        .collect();
    all.sort();
    all.reverse();
    all
}

/// The version before this one, ready to take its place again.
pub(crate) fn before(paths: &Paths) -> Option<New> {
    let own = Version::own();
    let version = kept(paths).into_iter().find(|version| *version < own)?;
    Some(of(&version, paths))
}

/// A version that is kept.
pub(crate) fn of(version: &Version, paths: &Paths) -> New {
    let folder = paths.before().join(version.to_string());
    New { version: version.clone(), folder, _temp: None }
}

/// Throws away all but the two versions next to `now`.
pub(crate) fn clear_old(now: &Version, paths: &Paths) {
    let folders = fs::read_dir(paths.before()).into_iter().flatten().flatten();
    let named = folders
        .filter_map(|folder| Some((Version::read(folder.file_name().to_str()?)?, folder.path())));
    let mut all: Vec<(Version, PathBuf)> = named.filter(|(version, _)| version != now).collect();
    all.sort();
    for (_, folder) in all.iter().rev().skip(KEPT) {
        let _ = fs::remove_dir_all(folder);
    }
    // Two names for the one that is in place.
    let _ = fs::remove_dir_all(paths.before().join(now.to_string()));
}

fn clear_left_behind(paths: &Paths) {
    for entry in fs::read_dir(paths.root()).into_iter().flatten().flatten() {
        let is_ours = entry.file_name().to_string_lossy().starts_with(".new-");
        let changed = entry.metadata().and_then(|it| it.modified()).ok();
        let age = changed.and_then(|at| SystemTime::now().duration_since(at).ok());
        if is_ours && age.is_some_and(|age| age > LEFT_BEHIND) {
            let _ = fs::remove_dir_all(entry.path());
        }
    }
}

/// The version, name and hash of the package for this kind of computer.
fn package_for(sums: &str, computer: &str) -> Option<(Version, String, String)> {
    sums.lines().find_map(|line| {
        let (hash, name) = line.split_once("  ")?;
        let version = name.strip_prefix("rv-")?.strip_suffix(&format!("-{computer}.tar.gz"))?;
        let is_hash = hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit());
        is_hash.then_some(())?;
        Some((Version::read(version)?, name.to_owned(), hash.to_owned()))
    })
}

/// Checks the signature with the system's own `ssh-keygen`, by its full path:
/// one that comes earlier on the PATH must not decide.
fn check_signature(text: &str, signature: &Path, signers: &str) -> Result<()> {
    const PROGRAM: &str = "/usr/bin/ssh-keygen";
    let allowed = signature.with_extension("signers");
    fs::write(&allowed, format!("{signers}\n")).map_err(Error::file("Writing", &allowed))?;
    let failed = |why: String| Error::Program { program: "ssh-keygen".to_owned(), why };
    let mut keygen = Command::new(PROGRAM)
        .args(["-Y", "verify", "-I", "rv-release", "-n", "rv-release", "-f"])
        .arg(&allowed)
        .arg("-s")
        .arg(signature)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|why| {
            failed(format!("is needed to check the signature: {}", rv_core::error::said(&why)))
        })?;
    let sent = keygen.stdin.take().map(|mut to| to.write_all(text.as_bytes()));
    let ended = keygen.wait().map_err(|why| failed(why.to_string()))?;
    if ended.success() && matches!(sent, Some(Ok(()))) {
        return Ok(());
    }
    Err(Error::NotHere(
        "The newest release is not signed by rv's release key.\nNothing changed.".to_owned(),
    ))
}

fn sha256(path: &Path) -> io::Result<String> {
    // A few megabytes, and it is this rv that starts next.
    Ok(Sha256::digest(fs::read(path)?).iter().map(|byte| format!("{byte:02x}")).collect())
}

fn noted(paths: &Paths) -> PathBuf {
    paths.root().join("newest")
}

/// A version that is newer than this one, when an earlier look found one.
/// Looks again beside this process, at most once a day.
pub(crate) fn newer(paths: &Paths) -> Option<Version> {
    if std::env::var_os("RV_NO_UPDATE_CHECK").is_some_and(|value| !value.is_empty()) {
        return None;
    }
    let file = noted(paths);
    let looked = file.metadata().and_then(|it| it.modified()).ok();
    let age = looked.and_then(|at| SystemTime::now().duration_since(at).ok());
    let known = fs::read_to_string(&file).unwrap_or_default();
    if age.is_none_or(|age| age > BETWEEN_LOOKS) {
        // First the mark: without a connection not every `rv` must look.
        if fs::write(&file, &known).is_ok() {
            hook::beside(LOOK, paths);
        }
    }
    Version::read(known.trim()).filter(|known| *known > Version::own())
}

/// What [`newer`] starts.
pub(crate) fn look(paths: &Paths) -> Result<()> {
    let release = Release::newest(paths)?;
    let file = noted(paths);
    fs::write(&file, release.version.to_string()).map_err(Error::file("Writing", &file))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    #[test]
    fn versions_are_in_order() {
        let version = |text| Version::read(text).unwrap();
        assert!(version("0.4.1") > version("0.4.0"));
        assert!(version("0.10.0") > version("0.9.9"));
        assert!(version("0.4.0") > version("0.4.0-rc.2"));
        for wrong in
            ["", "1", "1.2", "1.2.3.4", "1.2.x", "+1.2.3", "1.2.3-", "1.2.3-../..", "../1.2.3"]
        {
            assert_eq!(Version::read(wrong), None, "{wrong}");
        }
    }

    #[test]
    fn the_package_for_this_computer() {
        let hash = "ab".repeat(32);
        let sums =
            format!("{hash}  rv-0.4.1-linux-arm64.tar.gz\n{hash}  rv-0.4.1-macos-arm64.tar.gz\n");
        let found = package_for(&sums, "macos-arm64").unwrap();
        assert_eq!(
            (found.0.to_string(), &*found.1),
            ("0.4.1".into(), "rv-0.4.1-macos-arm64.tar.gz")
        );
        assert_eq!(package_for(&sums, "linux-x86_64"), None);
        assert_eq!(package_for(&sums.replace(&hash, "ab"), "macos-arm64"), None);
    }

    /// Until rv in Rust is released, the newest release is 0.3.3, in Swift.
    #[test]
    fn a_release_of_the_rv_before_this_one_has_nothing_for_it() {
        let hash = "ab".repeat(32);
        let names = ["rv-darwin-arm64", "rv-linux-x86_64", "rv-swiftlibs-linux-x86_64.tar.gz"];
        let sums = names.map(|name| format!("{hash}  {name}\n")).concat();
        for computer in ["macos-arm64", "linux-arm64", "linux-x86_64"] {
            assert_eq!(package_for(&sums, computer), None, "{computer}");
        }
    }

    #[test]
    fn the_length_is_that_of_the_last_answer() {
        let head = "HTTP/2 302\r\ncontent-length: 0\r\n\r\nHTTP/2 200\r\nContent-Length: 812\r\n";
        assert_eq!((length(head), length("")), (812, 0));
    }

    /// One key, or a person who installed with one could not upgrade.
    #[test]
    fn install_sh_has_the_same_key() {
        let install = include_str!("../../../release/install.sh");
        assert!(install.contains(&format!("release_ssh_allowed_signers=\"{SIGNERS}\"")));
    }
}
