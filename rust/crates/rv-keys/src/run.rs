//! `rv run`: one program, with stand-ins in its environment and the proxy
//! next to it.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitStatus;

use rv_core::Result;

use crate::Loan;
use crate::proxy::{OnUse, Proxy};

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
const PROXY_VARIABLES: [&str; 4] = ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"];

/// This machine is never reached through the proxy.
const NOT_PROXIED: &str = "localhost,127.0.0.1,::1";

/// Everything a program needs in its environment to use lent keys.
#[must_use]
pub fn session_environment(
    loans: &[Loan],
    proxy_url: &str,
    trusted_file: &Path,
) -> Vec<(String, OsString)> {
    let mut environment: Vec<(String, OsString)> =
        loans.iter().map(|l| (l.key.name.clone(), l.stand_in.clone().into())).collect();
    environment.extend(PROXY_VARIABLES.iter().map(|n| ((*n).to_owned(), proxy_url.into())));
    environment.extend(TRUST_VARIABLES.iter().map(|n| ((*n).to_owned(), trusted_file.into())));
    environment
        .extend(["NO_PROXY", "no_proxy"].iter().map(|n| ((*n).to_owned(), NOT_PROXIED.into())));
    // Node reads the proxy variables only when told to (Node 22.21 and 24).
    environment.push(("NODE_USE_ENV_PROXY".to_owned(), "1".into()));
    environment
}

/// A program running with lent keys. When it ends, or when this is dropped,
/// the proxy stops and the stand-ins mean nothing.
pub struct Session {
    /// Kept alive for as long as the program runs.
    pub proxy: Proxy,
    /// The certificates file, removed at the end.
    pub trusted_file: PathBuf,
}

impl Session {
    /// Starts the proxy and writes the certificates file into `folder`.
    ///
    /// # Errors
    ///
    /// When the proxy cannot start or the file cannot be written.
    pub fn start(_loans: Vec<Loan>, _folder: &Path, _on_use: OnUse) -> Result<Self> {
        todo!("lane C")
    }

    /// Runs the program in the foreground with the terminal, passes signals
    /// on, and returns how it ended.
    ///
    /// # Errors
    ///
    /// When the program cannot be started.
    pub fn run(self, _program: &[OsString]) -> Result<ExitStatus> {
        todo!("lane C")
    }
}
