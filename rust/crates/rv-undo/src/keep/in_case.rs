//! Keeps the project around a command that does not say what it deletes. Undo
//! then brings back what is missing of it, and nothing else.

use std::fs::Metadata;
use std::os::unix::ffi::OsStrExt as _;
use std::path::{Component, Path, PathBuf};

use rv_core::Result;

use super::Keeping;
use crate::git::{self, Git};
use crate::{KeptFile, Kind, Losses, Only, find};

impl Keeping {
    /// Keeps what may hold the thing that a command deletes without saying its
    /// name: the project it works in, and other places that it names. Gives
    /// whether it could.
    pub(crate) fn in_case(&mut self, losses: &Losses) -> Result<bool> {
        self.in_case = true;
        let mut projects: Vec<PathBuf> = Vec::new();
        for within in &losses.within {
            let project = self.project_around(within);
            projects.extend(project.filter(|project| !projects.contains(project)));
        }
        for project in &projects {
            self.whole_in_case(project, Only::Missing)?;
        }
        for near in &losses.near {
            for path in find::matches(near, &mut self.limits) {
                if let Some(path) = self.place(&path).filter(|path| self.is_a_place(path)) {
                    self.whole_in_case(&path, Only::Missing)?;
                }
            }
        }
        // Git's own files come last. What is not committed is worth more.
        for git in std::mem::take(&mut self.gits) {
            self.whole_in_case(&git, Only::Whole)?;
        }
        self.in_case = false;
        let is_kept = |file: &KeptFile| file.only == Some(Only::Missing) && file.entries > 0;
        let any = self.files.iter().any(is_kept);
        if !any {
            self.files.retain(|file| file.only.is_none());
        }
        Ok(any)
    }

    /// The Git project around a folder, or the folder itself when it is in the
    /// home folder.
    fn project_around(&self, within: &Path) -> Option<PathBuf> {
        let within = within.canonicalize().ok()?;
        let project = git::find(&within).and_then(|place| place.top);
        project.or(Some(within)).filter(|path| self.is_a_place(path))
    }

    /// Not a home folder, not one above it, and nothing that belongs to the
    /// system or to programs, unless it is a Git project.
    fn is_a_place(&self, path: &Path) -> bool {
        let Some(home) = self.home.as_ref().and_then(|home| home.canonicalize().ok()) else {
            return false;
        };
        let is_own = path
            .strip_prefix(&home)
            .is_ok_and(|below| below.components().next().is_some_and(|c| !is_for_programs(c)));
        let mut inside = path.ancestors().take_while(|folder| !home.starts_with(folder));
        !home.starts_with(path) && (is_own || inside.any(|folder| folder.join(".git").exists()))
    }

    fn whole_in_case(&mut self, path: &Path, only: Only) -> Result<()> {
        let Ok(meta) = path.symlink_metadata() else { return Ok(()) };
        // The project around a `.git` left it out.
        let is_kept = only == Only::Missing && self.is_kept(path);
        if self.over.is_some() || is_kept || self.is_temporary(path) {
            return Ok(());
        }
        let kind = match (meta.is_dir(), meta.is_symlink()) {
            (true, _) => Kind::Folder,
            (_, true) => Kind::Link,
            _ => Kind::File,
        };
        let of = self.files.len();
        let was_at = path.to_owned();
        self.files.push(KeptFile {
            was_at,
            kind,
            entries: 0,
            folders: 0,
            of_git: None,
            only: Some(only),
        });
        if kind != Kind::Folder {
            self.seen.insert(path.to_owned());
            self.one(of, PathBuf::new(), path, &meta)?;
        } else if only == Only::Whole {
            // Half of it is of no use. It matters only when all of it goes, so
            // undo says it then.
            let said = std::mem::take(&mut self.missing);
            self.in_case = false;
            self.folder(of, PathBuf::new(), path.to_owned(), meta)?;
            self.in_case = true;
            let missing = std::mem::replace(&mut self.missing, said);
            if !missing.is_empty()
                && let Some(file) = self.files.get_mut(of)
            {
                (file.entries, file.folders) = (0, 0);
            }
        } else {
            self.what_git_lacks(of, path)?;
            self.folder(of, PathBuf::new(), path.to_owned(), meta)?;
        }
        self.whole.insert(path.to_owned());
        Ok(())
    }

    /// The files of a project that Git has not got come first, in case there
    /// is no time for all.
    fn what_git_lacks(&mut self, of: usize, project: &Path) -> Result<()> {
        if !project.join(".git").exists() {
            return Ok(());
        }
        let deadline = self.limits.deadline;
        let git = Git::open(project, self.home.as_deref(), deadline).ok().flatten();
        let words = ["ls-files", "-z", "--others", "--modified", "--directory"];
        let names = git.and_then(|git| git.ask(&words, None, deadline).ok()).unwrap_or_default();
        for name in names.split(|byte| *byte == 0).filter(|name| !name.is_empty()) {
            let at: PathBuf = git::path(name).components().collect();
            let path = project.join(&at);
            let Ok(meta) = path.symlink_metadata() else { continue };
            if self.is_not_for(&path, &meta) {
                continue;
            }
            if meta.is_dir() {
                self.walk(of, at, path.clone(), meta)?;
                self.whole.insert(path);
            } else {
                self.one(of, at, &path, &meta)?;
                self.seen.insert(path);
            }
            if self.over.is_some() {
                break;
            }
        }
        Ok(())
    }

    /// Whether something in a folder needs no copy in case: it has one, a tool
    /// makes it again, or it is Git's and gets its own.
    pub(super) fn is_not_for(&mut self, path: &Path, meta: &Metadata) -> bool {
        if meta.is_dir() && path.file_name().is_some_and(|name| name == ".git") {
            if !self.gits.iter().any(|git| git == path) {
                self.gits.push(path.to_owned());
            }
            return true;
        }
        (meta.is_dir() && find::is_rebuilt(path)) || self.is_kept(path)
    }
}

/// Whether a folder in the home folder is for programs: `Library`, `.cache`.
fn is_for_programs(name: Component<'_>) -> bool {
    let name = name.as_os_str();
    name == "Library" || name.as_bytes().starts_with(b".")
}
