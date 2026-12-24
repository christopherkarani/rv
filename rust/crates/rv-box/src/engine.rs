//! Starting and removing a box with `msb`.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus};

use rv_core::{Error, Paths, Result};
use rv_keys::proxy::Proxy;

use crate::HOME_INSIDE;

/// The microsandbox release rv ships and was tested with. Its command line
/// may change between releases, so an update is a change to this file.
pub const ENGINE_VERSION: &str = "0.8.7";

/// The variable that carries the proxy's password to `msb`, so that it shows
/// up in no process list.
const PASSWORD_VARIABLE: &str = "RV_PROXY_PASSWORD";

/// Where the certificates file is inside the box.
const TRUSTED_INSIDE: &str = "/etc/rv/trusted.pem";

/// `msb`, as shipped beside rv.
#[derive(Debug, Clone)]
pub struct Engine {
    program: PathBuf,
    state: PathBuf,
}

/// Where the guard is inside the box: the installed place, so that it finds
/// its folder the way it does on the outside.
const GUARD_INSIDE: &str = "/home/rv/.rv2/bin/rv";

/// One box to start.
#[derive(Debug)]
pub struct Boot<'a> {
    /// `rv-` and the run's id.
    pub name: String,
    /// The image, pinned by digest: [`crate::IMAGE`].
    pub image: String,
    /// The project copy to mount at `/work`.
    pub work: &'a Path,
    /// The named volume that is the agent's home folder. It keeps the
    /// agent's own sign-in between runs; rv never looks inside.
    pub home_volume: String,
    /// Variables the agent sees: stand-ins, never values.
    pub environment: Vec<(String, OsString)>,
    /// The certificates file on this machine.
    pub trusted_file: &'a Path,
    /// The static Linux rv, `Paths::helpers()/rv-linux`. It judges inside the
    /// box too, because a lent key can do harm that the box does not contain.
    pub guard: &'a Path,
    /// Processors and memory in megabytes.
    pub size: (u8, u32),
    /// The command inside the box.
    pub program: Vec<OsString>,
}

impl Engine {
    /// The engine shipped with this rv.
    #[must_use]
    pub fn shipped(paths: &Paths) -> Self {
        Self { program: paths.helpers().join("msb"), state: paths.boxes().join("engine") }
    }

    /// Another `msb`, for tests.
    #[must_use]
    pub fn at(program: impl Into<PathBuf>, state: impl Into<PathBuf>) -> Self {
        Self { program: program.into(), state: state.into() }
    }

    /// `msb` with its files under rv's folder instead of `~/.microsandbox`.
    fn msb(&self) -> Command {
        let mut command = Command::new(&self.program);
        command.env("MSB_HOME", &self.state);
        command
    }

    /// The command that starts a box in the foreground.
    ///
    /// Every TCP connection the box makes goes through `proxy`; `msb` passes
    /// it the address and rv reads the name from the TLS greeting. With the
    /// proxy gone, connections fail. They never go out another way.
    #[must_use]
    pub fn start_command(&self, boot: &Boot<'_>, proxy: &Proxy) -> Command {
        let mut command = self.msb();
        let mount = |from: &Path, to: &str| {
            let mut text = from.as_os_str().to_owned();
            text.push(":");
            text.push(to);
            text
        };
        command
            .arg("run")
            .args(["--name", &boot.name])
            .args(["--cpus", &boot.size.0.to_string()])
            .args(["--memory", &format!("{}M", boot.size.1)])
            .arg("--mount-dir")
            .arg(mount(boot.work, "/work"))
            .args(["--mount-named", &format!("{}:{HOME_INSIDE}", boot.home_volume)])
            .arg("--mount-file")
            .arg(mount(boot.trusted_file, &format!("{TRUSTED_INSIDE}:ro")))
            .arg("--mount-file")
            .arg(mount(boot.guard, &format!("{GUARD_INSIDE}:ro")))
            .args(["--workdir", "/work"])
            .args(["--net", "public"])
            .args(["--proxy", &format!("http://{}", proxy.address())])
            .args(["--http-connect-username", "rv"])
            .args(["--http-connect-password-env", PASSWORD_VARIABLE])
            .env(PASSWORD_VARIABLE, proxy.password());
        for (name, value) in &boot.environment {
            let mut pair = OsString::from(format!("{name}="));
            pair.push(value);
            command.arg("--env").arg(pair);
        }
        command.arg(&boot.image).arg("--").args(&boot.program);
        command
    }

    /// Runs a box until the agent ends, with the terminal attached.
    ///
    /// # Errors
    ///
    /// When `msb` cannot be started.
    pub fn run(&self, boot: &Boot<'_>, proxy: &Proxy) -> Result<ExitStatus> {
        self.start_command(boot, proxy).status().map_err(|e| Error::Program {
            program: self.program.display().to_string(),
            why: format!("could not be started: {e}"),
        })
    }

    /// Removes a box, running or not. Its project copy and its home volume
    /// stay.
    ///
    /// # Errors
    ///
    /// When `msb` cannot be started or refuses.
    pub fn remove(&self, name: &str) -> Result<()> {
        let status = self.msb().args(["rm", "--force", name]).status();
        match status {
            Ok(status) if status.success() => Ok(()),
            Ok(status) => Err(Error::Program {
                program: "msb".to_owned(),
                why: format!("could not remove {name}: {status}"),
            }),
            Err(e) => Err(Error::Program {
                program: "msb".to_owned(),
                why: format!("could not be started: {e}"),
            }),
        }
    }
}

/// The certificate variables for programs inside the box. The proxy needs no
/// variables there: `msb` sends everything through it.
#[must_use]
pub fn trust_inside(
    environment: Vec<(String, OsString)>,
    trusted: &Path,
) -> Vec<(String, OsString)> {
    environment
        .into_iter()
        .filter(|(name, _)| !name.to_ascii_lowercase().ends_with("proxy"))
        .map(|(name, value)| {
            if value == trusted.as_os_str() { (name, TRUSTED_INSIDE.into()) } else { (name, value) }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use rv_keys::proxy::Outside;

    use super::*;

    fn boot(work: &Path) -> Boot<'_> {
        Boot {
            name: "rv-test".into(),
            image: "docker.io/library/debian:12-slim".into(),
            work,
            home_volume: "rv-home-claude".into(),
            environment: vec![("STRIPE_SECRET_KEY".into(), "sk_live_standin".into())],
            trusted_file: Path::new("/tmp/trusted.pem"),
            guard: Path::new("/tmp/rv-linux"),
            size: (2, 4096),
            program: vec!["claude".into()],
        }
    }

    #[test]
    fn the_guard_inside_is_where_an_installed_one_is() {
        let paths = Paths::from_binary(Path::new(GUARD_INSIDE)).unwrap();
        assert_eq!(paths.home(), Path::new(HOME_INSIDE));
    }

    #[test]
    fn the_password_is_not_on_the_command_line() {
        let proxy = Proxy::start(Vec::new(), Arc::new(|_| {}), Outside::default()).unwrap();
        let engine = Engine::at("msb", "/tmp/state");
        let command = engine.start_command(&boot(Path::new("/tmp/work")), &proxy);
        let line: Vec<_> = command.get_args().map(|a| a.to_string_lossy().into_owned()).collect();
        assert!(!line.iter().any(|arg| arg.contains(proxy.password())), "{line:?}");
        assert!(command.get_envs().any(|(name, _)| name == PASSWORD_VARIABLE));
        assert_eq!(line.last().unwrap(), "claude");
    }

    /// `RV_MSB=/path/to/msb cargo test -p rv-box -- --ignored` asks the real
    /// `msb` whether it understands the command line. Without a hypervisor it
    /// must fail later than reading its arguments.
    #[test]
    #[ignore = "needs a real msb"]
    fn msb_understands_the_command_line() {
        let msb = std::env::var_os("RV_MSB").unwrap();
        let folder = tempfile::tempdir().unwrap();
        let work = folder.path().join("work");
        std::fs::create_dir(&work).unwrap();
        let trusted = folder.path().join("trusted.pem");
        std::fs::write(&trusted, "").unwrap();
        let guard = folder.path().join("rv-linux");
        std::fs::write(&guard, "").unwrap();
        let proxy = Proxy::start(Vec::new(), Arc::new(|_| {}), Outside::default()).unwrap();
        let engine = Engine::at(msb, folder.path().join("state"));
        let boot = Boot { trusted_file: &trusted, guard: &guard, ..boot(&work) };
        let output = engine.start_command(&boot, &proxy).output().unwrap();
        let said = String::from_utf8_lossy(&output.stderr).into_owned();
        println!("{:?}\n{said}", output.status);
        assert!(!said.contains("unexpected argument") && !said.contains("Usage:"), "{said}");
    }
}
