//! `rv run`: one program, with stand-ins in its environment and the proxy
//! next to it.
//!
//! The program stays in rv's own process group, so the terminal treats it as
//! it would without rv: Ctrl-C and Ctrl-Z reach it straight from the
//! terminal, and it may read and draw. rv only has to survive the Ctrl-C and
//! to hand on what was sent to rv alone.

use std::ffi::OsString;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::ExitStatus;
use std::time::Duration;

use rustix::process::{Pid, Signal, kill_process};
use rv_core::{Error, Result};
use tempfile::TempPath;
use tokio::process::{Child, Command};
use tokio::signal::unix::{SignalKind, signal};
use tokio::sync::mpsc::{UnboundedReceiver, unbounded_channel};

use crate::proxy::{OnUse, Outside, Proxy};
use crate::scrub::Scrubber;
use crate::{KeyKind, Lending, Loan, known};

/// The variables that tell programs which certificates to trust. Each names
/// the same file: the system's certificates plus this run's own.
pub(crate) const TRUST_VARIABLES: [&str; 11] = [
    "SSL_CERT_FILE",
    "NODE_EXTRA_CA_CERTS",
    "REQUESTS_CA_BUNDLE",
    "CURL_CA_BUNDLE",
    "GIT_SSL_CAINFO",
    "PIP_CERT",
    "CARGO_HTTP_CAINFO",
    "AWS_CA_BUNDLE",
    "DENO_CERT",
    "BUNDLE_SSL_CA_CERT",
    "HTTPLIB2_CA_CERTS",
];

/// The variables that send a program's traffic through the proxy.
pub(crate) const PROXY_VARIABLES: [&str; 4] =
    ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"];

/// This machine is never reached through the proxy.
const NOT_PROXIED: &str = "localhost,127.0.0.1,::1";

/// What goes with a temporary AWS key. Next to a stand-in it would only make
/// the request wrong.
const AWS_LEFTOVERS: [&str; 2] = ["AWS_SESSION_TOKEN", "AWS_SECURITY_TOKEN"];

/// Everything a program needs in its environment to use lent keys.
#[must_use]
pub fn session_environment(
    loans: &[Loan],
    proxy_url: &str,
    trusted_file: &Path,
) -> Vec<(String, OsString)> {
    let mut environment: Vec<(String, OsString)> = Vec::new();
    let mut set = |name: &str, value: OsString| environment.push((name.to_owned(), value));
    for loan in loans {
        match (loan.key.kind, loan.stand_in.split_once(':')) {
            (KeyKind::AwsSigning, Some((id, secret))) => {
                set(known::AWS_KEY_ID, id.into());
                set(known::AWS_SECRET, secret.into());
            }
            _ => set(&loan.key.name, loan.stand_in.clone().into()),
        }
    }
    PROXY_VARIABLES.iter().for_each(|name| set(name, proxy_url.into()));
    TRUST_VARIABLES.iter().for_each(|name| set(name, trusted_file.into()));
    ["NO_PROXY", "no_proxy"].iter().for_each(|name| set(name, NOT_PROXIED.into()));
    // Node reads the proxy variables only when told to (Node 22.21 and 24).
    set("NODE_USE_ENV_PROXY", "1".into());
    environment
}

/// A program running with lent keys. When it ends, or when this is dropped,
/// the proxy stops and the stand-ins mean nothing.
pub struct Session {
    /// Kept alive for as long as the program runs.
    pub proxy: Proxy,
    /// The certificates file, removed at the end.
    pub trusted_file: PathBuf,
    environment: Vec<(String, OsString)>,
    removed: Vec<OsString>,
    /// Removes the file when dropped.
    _file: TempPath,
}

impl Session {
    /// Starts the proxy and writes the certificates file into `folder`.
    ///
    /// # Errors
    ///
    /// When the proxy cannot start or the file cannot be written.
    pub fn start(loans: impl Into<Lending>, folder: &Path, on_use: OnUse) -> Result<Self> {
        Self::start_in(loans, folder, on_use, Outside::default())
    }

    /// The same in a changed world, for tests.
    ///
    /// # Errors
    ///
    /// As [`Session::start`].
    #[doc(hidden)]
    pub fn start_in(
        loans: impl Into<Lending>,
        folder: &Path,
        on_use: OnUse,
        world: Outside,
    ) -> Result<Self> {
        let lending = loans.into();
        let loans = lending.loans().to_vec();
        let proxy = Proxy::start(lending, on_use, world)?;
        let write = || {
            // Readable by this person only, under a name nobody can guess.
            let mut file =
                tempfile::Builder::new().prefix("rv-").suffix(".pem").tempfile_in(folder)?;
            file.write_all(proxy.trusted().as_bytes())?;
            Ok(file.into_temp_path())
        };
        let file = write().map_err(Error::file("Writing a file in", folder))?;
        let trusted_file = file.to_path_buf();
        let mut environment = session_environment(&loans, &proxy.url(), &trusted_file);
        environment.extend(second_doors(&loans, &proxy));
        let removed = to_remove(&loans, &environment, std::env::vars_os());
        Ok(Self { proxy, trusted_file, environment, removed, _file: file })
    }

    /// The variables of this terminal that the program does not get, because
    /// a real value is in them.
    #[must_use]
    pub fn removed(&self) -> &[OsString] {
        &self.removed
    }

    /// The variables a program needs to use the lent keys. For a program that
    /// something other than [`Session::run`] starts, which must also take
    /// [`Session::removed`] away.
    #[must_use]
    pub fn environment(&self) -> &[(String, OsString)] {
        &self.environment
    }

    /// Runs the program in the foreground with the terminal, passes signals
    /// on, and returns how it ended.
    ///
    /// # Errors
    ///
    /// When the program cannot be started.
    pub fn run(self, program: &[OsString]) -> Result<ExitStatus> {
        let name = program.first().map(PathBuf::from).unwrap_or_default();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(Error::file("Starting", &name))?;
        runtime.block_on(self.wait(program)).map_err(Error::file("Starting", &name))
    }

    async fn wait(&self, program: &[OsString]) -> std::io::Result<ExitStatus> {
        let mut words = program.iter();
        let name = words.next().ok_or(std::io::ErrorKind::NotFound)?;
        let mut command = Command::new(name);
        command.args(words).envs(self.environment.iter().map(|(name, value)| (name, value)));
        self.removed.iter().for_each(|name| _ = command.env_remove(name));

        // Before the program is there, so that none is missed.
        let mut signals = listen()?;
        let mut child = command.spawn()?;
        let status = loop {
            tokio::select! {
                status = child.wait() => break status?,
                Some(signal) = signals.recv() => pass_on(&child, signal),
            }
        };
        if !status.success() {
            // What the program said last may still be on its way to the
            // proxy, and may be the reason.
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        Ok(status)
    }
}

/// What may be sent to rv and is meant for the program.
const PASSED_ON: [Signal; 6] =
    [Signal::INT, Signal::QUIT, Signal::TERM, Signal::HUP, Signal::USR1, Signal::USR2];

/// Collects the signals that arrive. Those that rv was started to ignore, by
/// `nohup` or by a shell's `&`, stay ignored, in the program as well.
fn listen() -> std::io::Result<UnboundedReceiver<Signal>> {
    let ignored = ignored();
    let (send, receive) = unbounded_channel();
    for wanted in PASSED_ON {
        let number = wanted.as_raw();
        let known = ignored.map(|all| all >> (number - 1) & 1 == 1);
        // Where rv cannot tell, a hangup would end what `nohup` protects.
        if known.unwrap_or(wanted == Signal::HUP) {
            continue;
        }
        let mut arriving = signal(SignalKind::from_raw(number))?;
        let send = send.clone();
        tokio::spawn(async move {
            while arriving.recv().await.is_some() && send.send(wanted).is_ok() {}
        });
    }
    Ok(receive)
}

/// One bit for each signal this process ignores. Linux tells; a Mac does not.
fn ignored() -> Option<u64> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let bits = status.lines().find_map(|line| line.strip_prefix("SigIgn:"))?;
    u64::from_str_radix(bits.trim(), 16).ok()
}

fn pass_on(child: &Child, signal: Signal) {
    // Ctrl-C and Ctrl-\ go to everything in the foreground of the terminal.
    // The program has it already then, and twice means "at once" to many.
    if [Signal::INT, Signal::QUIT].contains(&signal) && in_front() {
        return;
    }
    // `id` is `None` once the program has ended, so the number cannot be
    // somebody else's by now.
    let id = child.id().and_then(|id| Pid::from_raw(i32::try_from(id).ok()?));
    if let Some(id) = id {
        let _ = kill_process(id, signal);
    }
}

/// Whether what is typed into the terminal reaches this process.
fn in_front() -> bool {
    let terminal = std::fs::File::open("/dev/tty").ok();
    let group = terminal.and_then(|terminal| rustix::termios::tcgetpgrp(terminal).ok());
    group == Some(rustix::process::getpgrp())
}

/// Points programs at the second door, where they take an address from a
/// variable. One that the person set themselves is left alone.
fn second_doors(loans: &[Loan], proxy: &Proxy) -> Vec<(String, OsString)> {
    let mut doors = Vec::new();
    for loan in loans {
        let Some(service) = known::service(&loan.key.name) else { continue };
        let (host, path) =
            service.base.split_at(service.base.find('/').unwrap_or(service.base.len()));
        let site = loan.key.sites.iter().find(|site| site.host == host);
        let taken = std::env::var_os(service.base_variable).is_some();
        if let (Some(site), false, false) = (site, taken, service.base_variable.is_empty()) {
            let door = format!("{}{path}", proxy.door(site));
            doors.push((service.base_variable.to_owned(), door.into()));
        }
    }
    doors
}

/// The variables that would hand the program a real value in some spelling.
fn to_remove(
    loans: &[Loan],
    set: &[(String, OsString)],
    all: impl Iterator<Item = (OsString, OsString)>,
) -> Vec<OsString> {
    use std::os::unix::ffi::OsStrExt as _;

    let signs = loans.iter().any(|loan| loan.key.kind == KeyKind::AwsSigning);
    let mut scrubber = Scrubber::new(loans);
    let mut held = Vec::new();
    for (name, value) in all {
        if set.iter().any(|(ours, _)| name == **ours) {
            continue;
        }
        let before = scrubber.found;
        let _ = scrubber.whole(value.as_bytes());
        if scrubber.found > before || (signs && AWS_LEFTOVERS.iter().any(|left| name == **left)) {
            held.push(name);
        }
    }
    held
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Key, Site, Value};

    const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

    fn loan(name: &str, value: &str, host: &str) -> Loan {
        let key = Key {
            name: name.into(),
            sites: vec![Site::new(host)],
            kind: known::kind(name),
            which: None,
        };
        Loan::new(key, Value::new(value.into())).unwrap()
    }

    #[test]
    fn variables_with_the_value_are_taken_away() {
        let loans = [loan("STRIPE_SECRET_KEY", REAL, "api.stripe.com")];
        let set = session_environment(&loans, "http://proxy", Path::new("/tmp/x.pem"));
        assert!(!format!("{set:?}").contains(REAL));
        let all = [
            ("STRIPE_SECRET_KEY", REAL.to_owned()),
            ("OLD_KEY", format!("x{REAL}")),
            ("BASIC", "c2tfbGl2ZV81MUg4YWJjZGVmR0hJSktMbW5vcDo=".to_owned()),
            ("PATH", "/usr/bin".to_owned()),
        ];
        let removed = to_remove(&loans, &set, all.into_iter().map(|(n, v)| (n.into(), v.into())));
        assert_eq!(removed, ["OLD_KEY", "BASIC"]);
    }

    #[test]
    fn an_aws_pair_fills_both_names() {
        let pair = "AKIAIOSFODNN7EXAMPLE:wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY";
        let loans = [loan(known::AWS_SECRET, pair, "s3.eu-central-1.amazonaws.com")];
        let set = session_environment(&loans, "http://proxy", Path::new("/tmp/x.pem"));
        let get = |name| set.iter().find(|(n, _)| n == name).unwrap().1.to_str().unwrap();
        assert_eq!(
            format!("{}:{}", get(known::AWS_KEY_ID), get(known::AWS_SECRET)),
            loans[0].stand_in
        );
        let token = [(OsString::from("AWS_SESSION_TOKEN"), OsString::from("x"))];
        assert_eq!(to_remove(&loans, &set, token.into_iter()), ["AWS_SESSION_TOKEN"]);
    }
}
