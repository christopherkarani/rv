//! Makes the shell find `rv2`: a line in its settings that names
//! `~/.local/bin`, when nothing does yet. `rv uninstall` takes it out.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use rv_core::{Error, Paths, Result};

/// How rv knows its own line again.
const MARK: &str = "# added by rv";

struct Shell {
    /// Its settings, below the home folder.
    file: &'static str,
    line: &'static str,
}

const PATH_LINE: &str = "export PATH=\"$HOME/.local/bin:$PATH\"";
const ZSH: Shell = Shell { file: ".zshrc", line: PATH_LINE };
/// Terminals on a Mac start bash so that it reads only this one.
const BASH_ON_A_MAC: Shell = Shell { file: ".bash_profile", line: PATH_LINE };
const BASH: Shell = Shell { file: ".bashrc", line: PATH_LINE };
const FISH: Shell =
    Shell { file: ".config/fish/conf.d/rv.fish", line: "set -gx PATH $HOME/.local/bin $PATH" };
const ALL: [Shell; 4] = [ZSH, BASH_ON_A_MAC, BASH, FISH];

/// Whether the shell finds `rv2`.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Found {
    Already,
    /// From the next terminal on, by a line in this file.
    Next(PathBuf),
    /// rv does not know this shell's settings.
    Unknown,
}

pub(super) fn make_found(paths: &Paths) -> Result<Found> {
    let path = std::env::var_os("PATH").unwrap_or_default();
    let shell = std::env::var("SHELL").unwrap_or_default();
    let bin = paths.home().join(".local/bin");
    if std::env::split_paths(&path).any(|folder| folder == bin) {
        return Ok(Found::Already);
    }
    add(shell.rsplit('/').next().unwrap_or(""), paths.home())
}

fn add(shell: &str, home: &Path) -> Result<Found> {
    let shell = match shell {
        // Its settings are not where rv would look for them again.
        "zsh" if std::env::var_os("ZDOTDIR").is_some_and(|at| Path::new(&at) != home) => {
            return Ok(Found::Unknown);
        }
        "zsh" => ZSH,
        "bash" if cfg!(target_os = "macos") => BASH_ON_A_MAC,
        "bash" => BASH,
        "fish" => FISH,
        _ => return Ok(Found::Unknown),
    };
    let file = home.join(shell.file);
    let mut text = read(&file)?;
    if !text.lines().any(is_ours) {
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str(&format!("{} {MARK}\n", shell.line));
        if let Some(folder) = file.parent() {
            fs::create_dir_all(folder).map_err(Error::file("Making", folder))?;
        }
        // Through a link too: some keep these files in a repository.
        fs::write(&file, text).map_err(Error::file("Writing", &file))?;
    }
    Ok(Found::Next(file))
}

fn is_ours(line: &str) -> bool {
    line.ends_with(MARK) && ALL.iter().any(|shell| line.starts_with(shell.line))
}

fn read(file: &Path) -> Result<String> {
    match fs::read_to_string(file) {
        Err(why) if why.kind() == io::ErrorKind::NotFound => Ok(String::new()),
        other => other.map_err(Error::file("Reading", file)),
    }
}

/// Takes rv's line out of every file it can be in. A file with nothing else
/// in it goes.
pub(super) fn forget(home: &Path) -> Result<()> {
    for shell in &ALL {
        let file = home.join(shell.file);
        let Ok(text) = read(&file) else { continue };
        if !text.lines().any(is_ours) {
            continue;
        }
        let left: String =
            text.split_inclusive('\n').filter(|line| !is_ours(line.trim_end())).collect();
        let done = if left.is_empty() { fs::remove_file(&file) } else { fs::write(&file, left) };
        done.map_err(Error::file("Writing", &file))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    #[test]
    fn the_line_comes_once_and_goes() {
        let home = tempfile::tempdir().unwrap();
        let at = |file: &str| home.path().join(file);
        fs::write(at(".zshrc"), "alias ll='ls -l'").unwrap();
        for _ in 0..2 {
            assert_eq!(add("zsh", home.path()).unwrap(), Found::Next(at(".zshrc")));
        }
        assert_eq!(
            fs::read_to_string(at(".zshrc")).unwrap(),
            "alias ll='ls -l'\nexport PATH=\"$HOME/.local/bin:$PATH\" # added by rv\n"
        );
        add("fish", home.path()).unwrap();
        assert!(at(".config/fish/conf.d/rv.fish").exists());
        assert_eq!(add("nu", home.path()).unwrap(), Found::Unknown);

        forget(home.path()).unwrap();
        assert_eq!(fs::read_to_string(at(".zshrc")).unwrap(), "alias ll='ls -l'\n");
        assert!(!at(".config/fish/conf.d/rv.fish").exists());
    }
}
