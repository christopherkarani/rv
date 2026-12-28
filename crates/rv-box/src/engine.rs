//! Starting and removing a box with `msb`.

use std::ffi::OsString;
use std::io::IsTerminal as _;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use rv_core::{Error, Paths, Result};
use rv_keys::proxy::Proxy;

use crate::{HOME_INSIDE, IMAGE, IMAGE_SIZE, fetch};

/// The variable that carries the proxy's password to `msb`, so that it shows
/// up in no process list.
const PASSWORD_VARIABLE: &str = "RV_PROXY_PASSWORD";

/// Where the certificates file is inside the box.
const TRUSTED_INSIDE: &str = "/etc/rv/trusted.pem";

/// Where the guard is inside the box: the installed place, so that it finds
/// its folder the way it does on the outside.
pub const GUARD_INSIDE: &str = "/home/rv/.rv/bin/rv";

/// The folder in which the box and rv leave each other notes.
pub const TALK_INSIDE: &str = "/rv/talk";

/// Where the browser's files are inside the box.
const BROWSER_INSIDE: &str = "/opt/rv/browser";

/// Who the agent is inside the box. The files it gets look like its own.
const AGENT_USER: &str = "1000:1000";

/// The keys that would leave a box alone in the background. rv's boxes have
/// no background, so nobody should type them by accident: Ctrl-] is `msb`'s
/// own choice, and an editor uses it.
const NEVER_TYPED: &str = "ctrl-],ctrl-^,ctrl-],ctrl-^,ctrl-],ctrl-^";

/// `msb` and its own folder.
#[derive(Debug, Clone)]
pub struct Engine {
    program: PathBuf,
    library: PathBuf,
    state: PathBuf,
}

/// One box to start.
#[derive(Debug, Clone)]
pub struct Boot<'a> {
    /// `rv-` and the run's id.
    pub name: String,
    /// The project copy to mount at `/work`.
    pub work: &'a Path,
    /// Where in it the agent starts.
    pub start_in: &'a Path,
    /// The folder on this computer that is the agent's home in every box. It
    /// keeps the agent's own sign-in; rv never looks at that.
    pub home: &'a Path,
    /// The folder of notes, mounted at [`TALK_INSIDE`].
    pub talk: &'a Path,
    /// Variables the agent sees: stand-ins, never values.
    pub environment: Vec<(String, OsString)>,
    /// The certificates file on this computer.
    pub trusted_file: &'a Path,
    /// The static Linux rv, from `Run::guard`. It starts the agent and judges
    /// what it runs, because a lent key can do harm that the box does not
    /// contain.
    pub guard: &'a Path,
    /// Settings that the agent puts above those of a project: the file on this
    /// computer, and where the agent looks for it.
    pub above_projects: Option<(&'a Path, &'a str)>,
    /// The browser's folder, [`fetch::browser`]. It may be empty until an
    /// agent needs it.
    pub browser: &'a Path,
    /// What the box may use.
    pub size: Size,
    /// The words for [`Boot::guard`] inside the box.
    pub words: Vec<OsString>,
    /// Whether the agent gets the terminal. Otherwise its output goes where
    /// rv's own does.
    pub on_terminal: bool,
}

/// Who runs a program in a box.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Who {
    /// As the agent, with its folder and its variables.
    Agent,
    /// As `root`, out of the agent's reach.
    Root,
}

/// What a box may use of this computer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Size {
    /// How many processors.
    pub processors: u8,
    /// Memory in megabytes.
    pub memory: u32,
    /// How many megabytes it may write into each of its folders.
    pub disk: u64,
}

impl Engine {
    /// The engine in rv's folder.
    #[must_use]
    pub fn installed(paths: &Paths) -> Self {
        Self {
            program: fetch::program(paths),
            library: fetch::library(paths),
            state: paths.boxes(),
        }
    }

    /// `msb` with its files in rv's folder instead of `~/.microsandbox`, and
    /// without a person's own settings for it: one of them would start boxes
    /// on a server.
    fn msb(&self) -> Command {
        let mut command = Command::new(&self.program);
        for (name, _) in std::env::vars_os() {
            if name.to_string_lossy().starts_with("MSB_") {
                command.env_remove(name);
            }
        }
        command
            .env("MSB_HOME", &self.state)
            .env("MSB_PATH", &self.program)
            .env("MSB_LIBKRUNFW_PATH", &self.library);
        command
    }

    /// The command that starts a box in the foreground.
    ///
    /// The box reaches nothing by itself. Every TCP connection goes to
    /// `proxy`, which `msb` tells the address; with the proxy gone, it fails.
    /// Every name is asked of rv too, which answers with addresses it made
    /// up and asks nobody. `msb` keeps to this outside the box, so no user in
    /// there can change it, `root` included.
    #[must_use]
    pub fn start_command(&self, boot: &Boot<'_>, proxy: &Proxy, names: SocketAddr) -> Command {
        let mut command = self.msb();
        let folder = format!(
            "uid=1000,gid=1000,stat-virt=relaxed,host-perms=mirror,quota={}M",
            boot.size.disk
        );
        let mount = |from: &Path, to: &str| {
            let mut text = from.as_os_str().to_owned();
            text.push(":");
            text.push(to);
            text
        };
        command
            .args(["run", "--quiet", "--name", &boot.name])
            .args(["--user", AGENT_USER, "--hostname", "box", "--detach-keys", NEVER_TYPED])
            .args(["--cpus", &boot.size.processors.to_string()])
            .args(["--memory", &format!("{}M", boot.size.memory)])
            .arg("--mount-dir")
            .arg(mount(boot.work, &format!("/work:{folder}")))
            .arg("--mount-dir")
            .arg(mount(boot.home, &format!("{HOME_INSIDE}:{folder}")))
            .arg("--mount-dir")
            .arg(mount(boot.talk, &format!("{TALK_INSIDE}:uid=1000,gid=1000,quota=64M")))
            .arg("--mount-file")
            .arg(mount(boot.trusted_file, &format!("{TRUSTED_INSIDE}:ro")))
            .arg("--mount-file")
            .arg(mount(boot.guard, &format!("{GUARD_INSIDE}:ro")))
            .arg("--mount-dir")
            .arg(mount(boot.browser, &format!("{BROWSER_INSIDE}:ro")))
            .arg("--workdir")
            .arg(Path::new("/work").join(boot.start_in))
            .args(["--net-default", "deny"])
            .args(["--net-rule", RULES])
            .args(["--dns-nameserver", &names.to_string()])
            .args(["--proxy", &format!("http://{}", proxy.address())])
            .args(["--http-connect-username", "rv"])
            .args(["--http-connect-password-env", PASSWORD_VARIABLE])
            .env(PASSWORD_VARIABLE, proxy.password());
        if let Some((settings, inside)) = boot.above_projects {
            command.arg("--mount-file").arg(mount(settings, &format!("{inside}:ro")));
        }
        if !boot.on_terminal {
            command.arg("--stream");
            if std::io::stdin().is_terminal() {
                command.arg("--no-stdin");
            }
        }
        for (name, value) in &boot.environment {
            let mut pair = OsString::from(format!("{name}="));
            pair.push(value);
            command.arg("--env").arg(pair);
        }
        command.args(["--entrypoint", GUARD_INSIDE, IMAGE, "--"]).args(&boot.words);
        command
    }

    /// The command that runs a program in a box that is up, beside its agent.
    /// Its input and output are this command's.
    #[must_use]
    pub fn beside_command(&self, name: &str, who: Who, words: &[&str]) -> Command {
        let mut command = self.msb();
        command.args(["exec", "--quiet", "--stream"]);
        match who {
            Who::Agent => command.args(["--user", AGENT_USER, name, "--"]),
            // Nothing that the agent may have set: not its variables, and not
            // what it put in front of a program's name.
            Who::Root => command.args(["--user", "0:0", "--workdir", "/", name, "--"]).args([
                "/usr/bin/env",
                "-i",
                "PATH=/usr/sbin:/usr/bin:/sbin:/bin",
                "LANG=C.UTF-8",
            ]),
        };
        command.args(words);
        command
    }

    /// Gets the image, once for this computer. What arrived before a stop is
    /// used by the next call. `tick` gets the bytes that are here and all of
    /// them; `false` ends it, and gives `false`.
    ///
    /// # Errors
    ///
    /// When there is no connection or no room.
    pub fn pull(&self, tick: &mut dyn FnMut(u64, u64) -> bool) -> Result<bool> {
        let failed = |why: String| Error::Program { program: "msb".to_owned(), why };
        let mut pull = self.msb();
        pull.args(["pull", "--quiet", IMAGE]);
        pull.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped());
        let mut pull = pull.spawn().map_err(|why| {
            failed(format!("could not be started: {}", rv_core::error::said(&why)))
        })?;
        let mut most = 0;
        loop {
            if let Some(status) = pull.try_wait().map_err(|why| failed(why.to_string()))? {
                if status.success() {
                    let marker = self.has_image_file();
                    std::fs::write(&marker, IMAGE).map_err(Error::file("Writing", &marker))?;
                    return Ok(true);
                }
                tick(self.arrived().max(most), IMAGE_SIZE);
                return Err(failed(format!("could not get the agent image: {}", said(&mut pull))));
            }
            // What is unpacked takes the place of what was downloaded, so the
            // folder shrinks at times.
            most = self.arrived().max(most);
            if !tick(most, IMAGE_SIZE) {
                let _ = pull.kill();
                let _ = pull.wait();
                return Ok(false);
            }
            std::thread::sleep(Duration::from_millis(80));
        }
    }

    /// How much of the image is here, whoever gets it.
    #[must_use]
    pub fn arrived(&self) -> u64 {
        size_of(&self.state.join("cache")).min(IMAGE_SIZE)
    }

    /// Whether [`Self::pull`] got the image rv uses now.
    #[must_use]
    pub fn has_image(&self) -> bool {
        std::fs::read_to_string(self.has_image_file()).is_ok_and(|image| image == IMAGE)
    }

    fn has_image_file(&self) -> PathBuf {
        self.state.join("image")
    }

    /// Ends a box as its power button would: what its programs wrote is on this
    /// computer's disk by then. `false` when it did not end so in a few
    /// seconds, and [`Self::remove`] has to do it.
    #[must_use]
    pub fn stop(&self, name: &str) -> bool {
        let mut msb = self.msb();
        msb.args(["stop", "--quiet", "--timeout", ENDS_WITHIN, name]);
        msb.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        msb.status().is_ok_and(|status| status.success())
    }

    /// Removes a box, running or not. A running one is cut off. Its project
    /// copy and its home stay.
    ///
    /// # Errors
    ///
    /// When it may still be there.
    pub fn remove(&self, name: &str) -> Result<()> {
        let output = self.msb().args(["rm", "--force", name]).output();
        let output = output.map_err(|why| Error::Program {
            program: "msb".to_owned(),
            why: format!("could not be started: {}", rv_core::error::said(&why)),
        })?;
        let said = String::from_utf8_lossy(&output.stderr);
        if output.status.success() || said.contains("not found") {
            return Ok(());
        }
        Err(Error::Program {
            program: "msb".to_owned(),
            why: format!("could not remove the box: {}", said.lines().next().unwrap_or("")),
        })
    }
}

/// How long a box may take to end by itself, in seconds.
const ENDS_WITHIN: &str = "5";

/// Which addresses a box may use at all. Those that rv makes up are in
/// `198.18.0.0/15`, which nobody has on the internet; TCP goes to the proxy,
/// whatever the address. The two ports are for asking names, which only rv
/// answers.
const RULES: &str = "deny@public:tcp:53,deny@public:tcp:853,allow@dns,allow@198.18.0.0/15:tcp,\
                     allow@public:tcp";

/// What a program that failed wrote last.
fn said(child: &mut Child) -> String {
    let mut text = String::new();
    if let Some(mut stderr) = child.stderr.take() {
        let _ = std::io::Read::read_to_string(&mut stderr, &mut text);
    }
    let line = text.lines().map(str::trim).rfind(|line| !line.is_empty());
    line.unwrap_or("it did not say why").to_owned()
}

/// What the files below a folder take on the disk.
fn size_of(folder: &Path) -> u64 {
    use std::os::unix::fs::MetadataExt as _;
    let Ok(entries) = folder.read_dir() else { return 0 };
    let sizes = entries.flatten().map(|entry| match entry.metadata() {
        Ok(meta) if meta.is_dir() => size_of(&entry.path()),
        Ok(meta) => meta.blocks() * 512,
        Err(_) => 0,
    });
    sizes.sum()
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
    use std::collections::HashMap;
    use std::sync::Arc;

    use rv_keys::proxy::Outside;

    use super::*;

    fn boot<'a>(folder: &'a Path, words: &[&str]) -> Boot<'a> {
        Boot {
            name: "rv-test".into(),
            work: folder,
            start_in: Path::new("app"),
            home: folder,
            talk: folder,
            environment: vec![("STRIPE_SECRET_KEY".into(), "sk_live_standin".into())],
            trusted_file: folder,
            guard: folder,
            above_projects: Some((folder, "/etc/agent/settings.json")),
            browser: folder,
            size: Size { processors: 2, memory: 2048, disk: 8192 },
            words: words.iter().map(Into::into).collect(),
            on_terminal: true,
        }
    }

    fn proxy() -> (Proxy, SocketAddr) {
        let proxy =
            Proxy::start_for_box(Vec::new(), Arc::new(|_| {}), Outside::default(), HashMap::new())
                .unwrap();
        let names = proxy.names().unwrap();
        (proxy, names)
    }

    fn engine(msb: impl Into<PathBuf>, state: &Path) -> Engine {
        let msb = msb.into();
        Engine { library: msb.with_file_name("libkrunfw.so"), program: msb, state: state.into() }
    }

    #[test]
    fn the_guard_inside_is_where_an_installed_one_is() {
        let paths = Paths::from_binary(Path::new(GUARD_INSIDE)).unwrap();
        assert_eq!(paths.home(), Path::new(HOME_INSIDE));
    }

    #[test]
    fn the_password_is_not_on_the_command_line() {
        let (proxy, names) = proxy();
        let engine = engine("msb", Path::new("/tmp/state"));
        let boot = boot(Path::new("/tmp/work"), &["box-inside", "claude"]);
        let command = engine.start_command(&boot, &proxy, names);
        let line: Vec<_> = command.get_args().map(|a| a.to_string_lossy().into_owned()).collect();
        assert!(!line.iter().any(|arg| arg.contains(proxy.password())), "{line:?}");
        assert!(command.get_envs().any(|(name, _)| name == PASSWORD_VARIABLE));
        assert_eq!(line.last().unwrap(), "claude");
        assert!(line.contains(&"/work/app".to_owned()));
        // The agent may not write what it is told from above.
        assert!(line.contains(&"/tmp/work:/etc/agent/settings.json:ro".to_owned()), "{line:?}");
    }

    /// `RV_MSB=/path/to/msb cargo test -p rv-box -- --ignored` asks the real
    /// `msb` whether it understands the command line. Without a hypervisor it
    /// must fail later than reading its arguments: here at the library, which
    /// is not one.
    #[test]
    #[ignore = "needs a real msb"]
    fn msb_understands_the_command_line() {
        let folder = tempfile::tempdir().unwrap();
        let msb = folder.path().join("msb");
        std::fs::copy(std::env::var_os("RV_MSB").unwrap(), &msb).unwrap();
        let file = |name: &str| {
            let path = folder.path().join(name);
            std::fs::write(&path, "").unwrap();
            path
        };
        let (trusted, guard) = (file("trusted.pem"), file("rv-linux"));
        file("libkrunfw.so");
        let made = |name: &str| {
            let path = folder.path().join(name);
            std::fs::create_dir_all(&path).unwrap();
            path
        };
        let (work, home, talk) = (made("work/app"), made("home"), made("talk"));
        let (proxy, names) = proxy();
        let engine = engine(msb, folder.path());
        let work = work.parent().unwrap();
        let words = ["box-inside", "claude", "--", "--continue"];
        let boot = Boot {
            work,
            home: &home,
            talk: &talk,
            trusted_file: &trusted,
            guard: &guard,
            above_projects: Some((&trusted, "/etc/agent/settings.json")),
            ..boot(work, &words)
        };
        for on_terminal in [true, false] {
            let boot = Boot { on_terminal, ..boot.clone() };
            let output = engine.start_command(&boot, &proxy, names).output().unwrap();
            let said = String::from_utf8_lossy(&output.stderr).into_owned();
            println!("{:?}\n{said}", output.status);
            assert!(!output.status.success());
            for refused in ["unexpected argument", "Usage:", "invalid", "parse", "requires"] {
                assert!(!said.contains(refused), "{said}");
            }
            engine.remove("rv-test").unwrap();
        }
        assert!(!engine.stop("rv-never-made"));
        engine.remove("rv-never-made").unwrap();
    }
}
