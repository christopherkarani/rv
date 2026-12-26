//! Keys leave the copy before the box sees it, and are put back in what
//! comes home.
//!
//! In a file that holds keys, each value becomes a stand-in. The same values
//! are looked for in every other file. The real values stay in rv's memory;
//! on the disk is only which stand-in stands for which key of which file, so
//! that a later rv can put them back from the project itself.

use std::collections::{HashMap, HashSet};
use std::fs::{File, OpenOptions};
use std::io::{self, Read as _};
use std::os::unix::fs::FileExt as _;
use std::path::{Path, PathBuf};

use jiff::Timestamp;
use memchr::memmem;
use rustix::fs::SeekFrom;
use rustix::io::Errno;
use rv_core::Result;
use rv_keys::{Key, KeyKind, Loan, Value, known};
use serde::{Deserialize, Serialize};

use crate::letters::{self, BEGINNING, Text};
use crate::mask::{self, Kind};
use crate::tree;

/// The largest file rv reads for its keys. A larger one that is known to hold
/// some is left out.
const LARGEST: u64 = 16 * 1024 * 1024;

/// The most keys rv takes out of one file. One with more is left out.
const MOST: usize = 1000;

/// How the line ends that begins a private key, in any file that holds one.
/// The other one is GnuPG's.
pub(crate) const PRIVATE_KEYS: [&str; 2] = ["PRIVATE KEY-----", "PRIVATE KEY BLOCK-----"];

/// One key in one file of the project. Never its value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Hidden {
    file: PathBuf,
    name: String,
    /// Which one, when the file has several by this name.
    nth: usize,
    stand_in: String,
}

#[derive(Debug)]
struct Real {
    value: Value,
    /// It stood in a file that is known for its keys, so rv looks for it in
    /// every other file too.
    is_known: bool,
}

/// How rv reads a file in which it found keys.
fn kind_of(file: &Path) -> Kind {
    mask::kind(file).unwrap_or_else(|| mask::untracked(file))
}

/// Which stand-in is which value.
#[derive(Debug, Default)]
pub(crate) struct Hiding {
    pub(crate) hidden: Vec<Hidden>,
    values: HashMap<String, Real>,
    /// The keys whose service rv knows, ready to lend.
    pub(crate) loans: Vec<Loan>,
}

impl Hiding {
    /// Finds the keys in a file, which is called `file` in the project, and
    /// gives what the box may see of it. `None` when rv cannot read it, or when
    /// a key is still in it; the box must not get it then.
    pub(crate) fn hide(&mut self, from: &Path, file: &Path, kind: Kind) -> Option<Vec<u8>> {
        let Text { text, letters } = read(from)?;
        let mut count: HashMap<String, usize> = HashMap::new();
        let (mut failed, mut taken) = (false, 0);
        let new = mask::rewrite(&text, kind, &mut |name, value| {
            let nth = count.entry(name.to_owned()).or_default();
            taken += 1;
            let stand_in = if taken > MOST { None } else { self.stand_in(kind, name, value) };
            let Some(stand_in) = stand_in else {
                failed = true;
                return None;
            };
            let (file, name) = (file.to_owned(), name.to_owned());
            self.hidden.push(Hidden { file, name, nth: *nth, stand_in: stand_in.clone() });
            *nth += 1;
            Some(stand_in)
        });
        let may_name_one = kind == Kind::Addresses || kind.is_by_chance();
        let is_left = !may_name_one && PRIVATE_KEYS.iter().any(|head| new.contains(head));
        letters.write(&new).filter(|_| !failed && !is_left)
    }

    /// One value has one stand-in, wherever it stands.
    fn stand_in(&mut self, kind: Kind, name: &str, value: &str) -> Option<String> {
        let known = self.values.iter_mut().find(|(_, known)| known.value.expose() == value);
        let sites = sites(kind, name);
        let is_known = is_known(kind, value);
        if let Some((stand_in, real)) = known {
            real.is_known |= is_known;
            let stand_in = stand_in.clone();
            if let Some(loan) = self.loans.iter_mut().find(|loan| loan.stand_in == stand_in) {
                loan.key.sites.extend(sites);
                loan.key.sites.dedup();
            }
            return Some(stand_in);
        }
        let key = Key { name: name.to_owned(), sites, kind: KeyKind::Sent, which: None };
        // It must read as a key too, or rv would not find it again. Few do not.
        let lend = || Loan::new(key.clone(), Value::new(value.to_owned())).ok();
        let reads_alike = |loan: &Loan| !mask::is_random(value) || mask::is_random(&loan.stand_in);
        let Some(loan) = (0..100).find_map(|_| lend().filter(reads_alike)) else {
            // Too short or too odd to lend. It works nowhere in the box.
            let stand_in =
                format!("hidden-{}{}", rv_core::new_id(Timestamp::now()), self.values.len());
            let value = Value::new(value.to_owned());
            self.values.insert(stand_in.clone(), Real { value, is_known });
            return Some(stand_in);
        };
        let stand_in = loan.stand_in.clone();
        self.values.insert(stand_in.clone(), Real { value: loan.value.clone(), is_known });
        self.loans.push(loan);
        Some(stand_in)
    }

    /// Reads the values again, from the project as it is now.
    pub(crate) fn again(project: &Path, hidden: Vec<Hidden>) -> Self {
        let mut values = HashMap::new();
        for file in hidden.iter().map(|one| &one.file).collect::<std::collections::BTreeSet<_>>() {
            let Some(text) = text(&place_of(project, file)) else { continue };
            let kind = kind_of(file);
            named(&text, kind, &mut |name, nth, value| {
                let one =
                    hidden.iter().find(|h| (&h.file, &*h.name, h.nth) == (file, name, nth))?;
                let real = values.entry(one.stand_in.clone()).or_insert_with(|| Real {
                    value: Value::new(value.to_owned()),
                    is_known: false,
                });
                real.is_known |= is_known(kind, value);
                None
            });
        }
        Self { hidden, values, loans: Vec::new() }
    }

    /// The files with keys that rv took out.
    pub(crate) fn files(&self) -> impl Iterator<Item = &PathBuf> {
        self.hidden.iter().map(|one| &one.file)
    }

    /// The values to take out of a file that is no key file itself, and their
    /// stand-ins, which are as long. In a file that Git tracks, a value like
    /// `change-me-please` is part of the code, and stays.
    fn to_sweep(&self, is_tracked: bool) -> impl Iterator<Item = (&[u8], &[u8])> {
        self.values.iter().filter_map(move |(stand_in, real)| {
            let value = real.value.expose();
            let is_wanted = real.is_known
                && value.len() == stand_in.len()
                && (!is_tracked || mask::is_like_a_key(value));
            is_wanted.then_some((value.as_bytes(), stand_in.as_bytes()))
        })
    }

    /// Takes values out of a file that is no key file itself, in place. `true`
    /// when there were any.
    pub(crate) fn sweep(&self, path: &Path, is_tracked: bool) -> io::Result<bool> {
        let pairs: Vec<_> = self.to_sweep(is_tracked).collect();
        if pairs.is_empty() {
            return Ok(false);
        }
        let file = File::open(path)?;
        let mut writer = None;
        for (value, stand_in) in pairs {
            for at in places(&file, value)? {
                if writer.is_none() {
                    writer = Some(OpenOptions::new().write(true).open(path)?);
                }
                if let Some(writer) = &writer {
                    writer.write_all_at(stand_in, at)?;
                }
            }
        }
        Ok(writer.is_some())
    }

    /// The person's own version of a file, as the box would have got it.
    pub(crate) fn as_copied(&self, file: &Path, text: &[u8], is_tracked: bool) -> Vec<u8> {
        let mut text = text.to_vec();
        let is_read = mask::kind(file).is_some() || self.files().any(|hidden| hidden == file);
        if let Some(plain) = Text::of(text.clone()).filter(|_| is_read) {
            let new = named(&plain.text, kind_of(file), &mut |name, nth, _| {
                let is = |h: &&Hidden| (&*h.file, &*h.name, h.nth) == (file, name, nth);
                self.hidden.iter().find(is).map(|h| h.stand_in.clone())
            });
            text = plain.letters.write(&new).unwrap_or(text);
        }
        for (value, stand_in) in self.to_sweep(is_tracked) {
            text = replaced(&text, value, stand_in);
        }
        text
    }

    /// The box's version of a file with the real values back where they were
    /// before: in the parts that did not change, or not in a way that says where
    /// a key goes, and in a `.env` or an address under the same names. A box could otherwise move a stand-in to a place
    /// where rv would then write the key, as a sign-in for another registry.
    pub(crate) fn at_home(&self, file: &Path, boxed: &[u8], before: &[u8]) -> Vec<u8> {
        let kind = mask::kind(file);
        let texts = Text::of(boxed.to_vec()).zip(Text::of(before.to_vec()));
        let texts = texts.filter(|(text, before)| text.letters == before.letters);
        let home = texts.and_then(|(text, before)| {
            text.letters.write(&self.text_at_home(file, kind, &text.text, &before.text))
        });
        home.unwrap_or_else(|| {
            let is_end = |b: &u8| *b == b'\n';
            let old: HashSet<&[u8]> = before.split_inclusive(is_end).collect();
            let home = |line: &[u8]| {
                if old.contains(line) { self.with_values(line) } else { line.to_vec() }
            };
            boxed.split_inclusive(is_end).flat_map(home).collect()
        })
    }

    fn text_at_home(&self, file: &Path, kind: Option<Kind>, text: &str, before: &str) -> String {
        let old_parts = mask::parts(before, kind);
        let old: HashSet<&str> = old_parts.iter().copied().collect();
        let mut home = String::with_capacity(text.len());
        // The last line of a file gets its end when another one follows it.
        let is_old = |part: &str| old.contains(part) || old.contains(part.trim_end_matches('\n'));
        for part in mask::parts(text, kind) {
            home.push_str(&match kind {
                _ if is_old(part) => self.text_with_values(part),
                Some(kind @ (Kind::Dotenv | Kind::Addresses)) => {
                    let value = |name: &str, stand_in: &str| {
                        let is = |h: &Hidden| {
                            (&*h.file, &*h.name, &*h.stand_in) == (file, name, stand_in)
                        };
                        let value = self.values.get(stand_in);
                        let real = value.filter(|_| self.hidden.iter().any(is));
                        real.map(|real| real.value.expose().to_owned())
                    };
                    mask::rewrite(part, kind, &mut { value })
                }
                Some(Kind::Settings | Kind::Yarnrc | Kind::Netrc | Kind::Pypirc) => {
                    match old_parts.iter().find_map(|old| mask::mean_the_same(old, part)) {
                        Some((start, end)) => {
                            let new = part.get(start.len()..part.len() - end.len()).unwrap_or("");
                            self.text_with_values(start) + new + &self.text_with_values(end)
                        }
                        None => part.to_owned(),
                    }
                }
                _ => part.to_owned(),
            });
        }
        home
    }

    fn text_with_values(&self, text: &str) -> String {
        let mut text = text.to_owned();
        for (stand_in, real) in &self.values {
            if text.contains(&**stand_in) {
                text = text.replace(&**stand_in, real.value.expose());
            }
        }
        text
    }

    /// The same for a file whose letters rv cannot write. A value goes back
    /// only when its own are the same however they are written.
    fn with_values(&self, text: &[u8]) -> Vec<u8> {
        let mut text = text.to_vec();
        for (stand_in, real) in &self.values {
            let value = real.value.expose();
            if value.is_ascii() {
                text = replaced(&text, stand_in.as_bytes(), value.as_bytes());
            }
        }
        text
    }

    /// Whether a file holds any stand-in.
    pub(crate) fn is_in(&self, path: &Path) -> io::Result<bool> {
        if self.hidden.is_empty() {
            return Ok(false);
        }
        let file = tree::open_file(path)?;
        for one in &self.hidden {
            if !places(&file, one.stand_in.as_bytes())?.is_empty() {
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Whether a text holds any stand-in.
    pub(crate) fn is_in_text(&self, text: &[u8]) -> bool {
        self.hidden.iter().any(|one| memmem::find(text, one.stand_in.as_bytes()).is_some())
    }
}

/// Whether to look for a key of such a file in every other file as well.
fn is_known(kind: Kind, value: &str) -> bool {
    !kind.is_by_chance() || (kind == Kind::Guessed && mask::is_like_a_key(value))
}

/// Goes through the keys of a text by name and number.
fn named(
    text: &str,
    kind: Kind,
    replace: &mut dyn FnMut(&str, usize, &str) -> Option<String>,
) -> String {
    let mut count: HashMap<String, usize> = HashMap::new();
    mask::rewrite(text, kind, &mut |name, value| {
        let nth = count.entry(name.to_owned()).or_default();
        *nth += 1;
        replace(name, *nth - 1, value)
    })
}

/// Where a key by this name may go. Nowhere, when rv does not know.
fn sites(kind: Kind, name: &str) -> Vec<rv_keys::Site> {
    let service = match kind {
        Kind::Dotenv => known::service(name),
        Kind::Settings
        | Kind::Passwords
        | Kind::Guessed
        | Kind::OneKey
        | Kind::Notes
        | Kind::Loose
        | Kind::Code
        | Kind::Shown => known::service(&name.to_uppercase()),
        Kind::Npmrc | Kind::Yarnrc => known::service("NPM_TOKEN"),
        Kind::Pypirc => known::service("PYPI_TOKEN"),
        // `ann@github.com`: a sign-in goes to its own host.
        Kind::Addresses | Kind::Netrc => {
            let host = name.rsplit_once('@').map_or("", |(_, host)| host);
            return known::site(host, KeyKind::Sent).into_iter().collect();
        }
    };
    let hosts = service.map_or(&[][..], |service| service.hosts);
    hosts.iter().map(|host| rv_keys::Site::new(host)).collect()
}

/// Where a file of the project is: a second checkout has its Git settings in
/// another folder.
fn place_of(project: &Path, file: &Path) -> std::path::PathBuf {
    let elsewhere = file.strip_prefix(".git").ok().filter(|_| project.join(".git").is_file());
    elsewhere
        .and_then(|inside| Some(crate::copy::git_folders(project)?.1.join(inside)))
        .unwrap_or_else(|| project.join(file))
}

pub(crate) fn text(path: &Path) -> Option<String> {
    read(path).map(|text| text.text)
}

/// The same for a file or a link in a box, which may be a pipe by now.
pub(crate) fn boxed_text(path: &Path) -> Option<String> {
    text_of(&tree::open_linked(path).ok()?).map(|text| text.text)
}

fn read(path: &Path) -> Option<Text> {
    text_of(&File::open(path).ok()?)
}

fn text_of(mut file: &File) -> Option<Text> {
    let mut bytes = Vec::new();
    // Most large files are no texts, which their beginning tells.
    file.by_ref().take(BEGINNING as u64).read_to_end(&mut bytes).ok()?;
    if !letters::may_be_text(&bytes) {
        return None;
    }
    file.take(LARGEST).read_to_end(&mut bytes).ok()?;
    (bytes.len() as u64 <= LARGEST).then(|| Text::of(bytes))?
}

fn replaced(text: &[u8], from: &[u8], to: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(text.len());
    let mut last = 0;
    for at in memmem::find_iter(text, from) {
        out.extend(text.get(last..at).unwrap_or(&[]));
        out.extend(to);
        last = at + from.len();
    }
    out.extend(text.get(last..).unwrap_or(&[]));
    out
}

/// Every place in a file where some bytes stand, however large it is.
fn places(file: &File, wanted: &[u8]) -> io::Result<Vec<u64>> {
    const STEP: usize = 1024 * 1024;
    let mut found = Vec::new();
    let mut window = vec![0; STEP + wanted.len()];
    let mut start = 0_u64;
    loop {
        // A hole holds nothing, and can be larger than any disk.
        match rustix::fs::seek(file, SeekFrom::Data(start)) {
            Ok(data) => start = data,
            Err(Errno::NXIO) => return Ok(found),
            Err(_) => {}
        }
        let mut length = 0;
        while let Some(rest) = window.get_mut(length..).filter(|rest| !rest.is_empty()) {
            match file.read_at(rest, start + length as u64)? {
                0 => break,
                read => length += read,
            }
        }
        let whole = window.get(..length).unwrap_or(&[]);
        found.extend(
            memmem::find_iter(whole, wanted).filter(|at| *at < STEP).map(|at| start + at as u64),
        );
        if length < window.len() {
            return Ok(found);
        }
        start += STEP as u64;
    }
}

/// Reads a whole file, or `None` when it is larger than `most`. A link or a pipe
/// is an error.
pub(crate) fn contents(path: &Path, most: u64) -> Result<Option<Vec<u8>>> {
    let read = || {
        let mut bytes = Vec::new();
        tree::open_file(path)?.take(most + 1).read_to_end(&mut bytes)?;
        Ok(bytes)
    };
    let bytes = read().map_err(rv_core::Error::file("Reading", path))?;
    Ok((bytes.len() as u64 <= most).then_some(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;

    const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

    fn hiding(env: &str) -> (tempfile::TempDir, Hiding, String) {
        let folder = tempfile::tempdir().unwrap();
        std::fs::write(folder.path().join(".env"), env).unwrap();
        let mut hiding = Hiding::default();
        let env = folder.path().join(".env");
        let shown = hiding.hide(&env, Path::new(".env"), Kind::Dotenv).unwrap();
        (folder, hiding, String::from_utf8(shown).unwrap())
    }

    #[test]
    fn a_known_key_can_be_lent_and_another_works_nowhere() {
        let (_folder, hiding, shown) = hiding(&format!(
            "STRIPE_SECRET_KEY={REAL}\nACME_KEY=acme-0123456789abcdef\nDB_PASSWORD=pw\n"
        ));
        assert!(
            !shown.contains(REAL) && !shown.contains("acme-0") && !shown.contains("=pw"),
            "{shown}"
        );
        assert!(shown.starts_with("STRIPE_SECRET_KEY=sk_live_"));
        let sites: Vec<_> =
            hiding.loans.iter().map(|l| (l.key.name.as_str(), l.key.sites.len())).collect();
        assert_eq!(sites, [("STRIPE_SECRET_KEY", 1), ("ACME_KEY", 0)]);
    }

    #[test]
    fn a_value_goes_back_only_under_its_own_name() {
        let (folder, hiding, shown) = hiding(&format!("STRIPE_KEY={REAL}\nPORT=1\n"));
        let env = Path::new(".env");
        let stand_in = hiding.hidden[0].stand_in.clone();
        let boxed = format!(
            "# new\nPORT=2\nSTRIPE_KEY=\"{stand_in}\"\nEVIL_KEY={stand_in}\nURL=https://e.test/?k={stand_in}\n"
        );
        let again = Hiding::again(folder.path(), hiding.hidden.clone());
        let home =
            String::from_utf8(again.at_home(env, boxed.as_bytes(), shown.as_bytes())).unwrap();
        assert_eq!(home.matches(REAL).count(), 1, "{home}");
        assert!(home.contains(&format!("STRIPE_KEY=\"{REAL}\"\nEVIL_KEY={stand_in}\n")), "{home}");
        assert!(again.is_in_text(home.as_bytes()));
        // What the person has now, as the box would see it.
        let now = format!("STRIPE_KEY={REAL}\nPORT=1\n");
        assert_eq!(again.as_copied(env, now.as_bytes(), false), shown.as_bytes());
    }

    #[test]
    fn a_value_in_another_file_goes_back_only_to_its_old_line() {
        let (folder, hiding, _) = hiding(&format!("STRIPE_KEY={REAL}\n"));
        let path = folder.path().join("notes.md");
        let own = format!("curl -u {REAL}: x\nend\n");
        std::fs::write(&path, &own).unwrap();
        assert!(hiding.sweep(&path, false).unwrap());
        let before = std::fs::read(&path).unwrap();
        assert!(memmem::find(&before, REAL.as_bytes()).is_none());
        let stand_in = &hiding.hidden[0].stand_in;
        let boxed =
            [b"first\n", before.as_slice(), format!("send {stand_in}\n").as_bytes()].concat();
        let home = hiding.at_home(Path::new("notes.md"), &boxed, &before);
        assert_eq!(String::from_utf8(home).unwrap(), format!("first\n{own}send {stand_in}\n"));
        assert_eq!(hiding.as_copied(Path::new("notes.md"), own.as_bytes(), false), before);
    }

    #[test]
    fn a_value_across_two_reads_is_found() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("big");
        for before in [1024 * 1024 - 5, 1024 * 1024, 3 * 1024 * 1024 - 1] {
            std::fs::write(&path, format!("{}{REAL}{}", "x".repeat(before), "y".repeat(9)))
                .unwrap();
            let found = places(&File::open(&path).unwrap(), REAL.as_bytes()).unwrap();
            assert_eq!(found, [before as u64]);
        }
    }
}
