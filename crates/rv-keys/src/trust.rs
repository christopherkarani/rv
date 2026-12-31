//! Which certificates count.
//!
//! rv itself trusts what this computer trusts, and never a file or folder that
//! an environment variable names. An agent sets the environment of the `rv
//! run` it starts, so such a variable could make a stranger's server look like
//! the API, and rv would hand it the key.

use std::path::Path;
#[cfg(any(target_os = "macos", test))]
use std::time::{Duration, Instant};

use rustls::pki_types::CertificateDer;

type Certificates = Vec<CertificateDer<'static>>;

/// What this computer trusts, whatever the environment says.
#[cfg(not(target_os = "macos"))]
#[allow(clippy::unnecessary_wraps)] // A Mac may not answer.
pub(crate) fn by_this_computer() -> Result<Certificates, &'static str> {
    // Where the Linux families keep it: Debian, Fedora, SUSE, Alpine.
    const FILES: [&str; 5] = [
        "/etc/ssl/certs/ca-certificates.crt",
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
        "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/ca-bundle.pem",
        "/etc/ssl/cert.pem",
    ];
    let file = FILES.iter().map(Path::new).find(|file| file.exists());
    let folder = file.is_none().then_some(Path::new("/etc/ssl/certs")).filter(|f| f.is_dir());
    Ok(rustls_native_certs::load_certs_from_paths(file, folder).certs)
}

/// What this computer trusts, whatever the environment says: the Keychain's
/// trust settings. The person's own come before the administrator's, and those
/// before Apple's.
///
/// macOS gives up after about five seconds when many programs ask at once. rv
/// then asks again. It never goes on without one of the lists: that may be the
/// one in which the person distrusts a certificate. When it is only a single
/// certificate that macOS says nothing about, that one is not trusted.
#[cfg(target_os = "macos")]
pub(crate) fn by_this_computer() -> Result<Certificates, &'static str> {
    patiently(Duration::from_secs(30), apart(std::process::id()), settings_of_this_mac)
        .or_else(|but_for_some| but_for_some.filter(|rest| !rest.is_empty()).ok_or(()))
        .map_err(
            |()| "macOS is too busy to say which certificates it trusts. Try again in a moment",
        )
}

/// The error holds what is trusted without the certificates that macOS said
/// nothing about, or nothing when a whole list is missing.
#[cfg(target_os = "macos")]
fn settings_of_this_mac() -> Result<Certificates, Option<Certificates>> {
    use std::collections::HashMap;

    use security_framework::trust_settings::{Domain, TrustSettings, TrustSettingsForCertificate};

    /// `errSecItemNotFound`.
    const NOTHING_FOR_IT: i32 = -25300;

    let mut all: HashMap<Vec<u8>, bool> = HashMap::new();
    let mut complete = true;
    for domain in [Domain::User, Domain::Admin, Domain::System] {
        let settings = TrustSettings::new(domain);
        // No settings at all are an empty list, not an error.
        for certificate in settings.iter().map_err(|_| None)? {
            // No setting at all means that it is trusted.
            let trusted = match settings.tls_trust_settings_for_certificate(&certificate) {
                Ok(None) => true,
                Ok(Some(setting)) => matches!(
                    setting,
                    TrustSettingsForCertificate::TrustRoot
                        | TrustSettingsForCertificate::TrustAsRoot
                ),
                Err(why) => {
                    complete &= why.code() == NOTHING_FOR_IT;
                    false
                }
            };
            all.entry(certificate.to_der()).or_insert(trusted);
        }
    }
    let trusted = all.into_iter().filter(|(_, trusted)| *trusted).map(|(der, _)| der.into());
    let trusted = trusted.collect();
    if complete { Ok(trusted) } else { Err(Some(trusted)) }
}

/// Asks until there is an answer or `limit` has passed, and a little later
/// each time.
#[cfg(any(target_os = "macos", test))]
fn patiently<T, E>(
    limit: Duration,
    pause: Duration,
    mut ask: impl FnMut() -> Result<T, E>,
) -> Result<T, E> {
    let start = Instant::now();
    let mut wait = pause;
    loop {
        match ask() {
            Err(_) if start.elapsed() + wait < limit => std::thread::sleep(wait),
            answer => return answer,
        }
        wait += pause;
    }
}

/// How long this program waits before it asks again: a quarter of a second to
/// four. Programs that started together have numbers in a row, so they do not
/// all come back at once.
#[cfg(any(target_os = "macos", test))]
fn apart(program: u32) -> Duration {
    Duration::from_millis(250) * (program % 16 + 1)
}

/// What programs here were told to trust besides. Only for the program: its
/// connections that hold no key must work as they did.
pub(crate) fn by_the_environment() -> Certificates {
    let files = crate::run::TRUST_VARIABLES.iter().filter_map(std::env::var_os);
    let mut files: Vec<_> = files.collect();
    files.sort();
    files.dedup();
    files
        .iter()
        .flat_map(|file| {
            rustls_native_certs::load_certs_from_paths(Some(Path::new(file)), None).certs
        })
        .collect()
}

/// Certificates as the text file that programs read.
pub(crate) fn as_text(certificates: &[CertificateDer<'_>]) -> String {
    use base64::Engine as _;

    let mut text = String::new();
    for certificate in certificates {
        text.push_str("-----BEGIN CERTIFICATE-----\n");
        let encoded = base64::engine::general_purpose::STANDARD.encode(certificate);
        for (at, letter) in encoded.chars().enumerate() {
            if at > 0 && at % 64 == 0 {
                text.push('\n');
            }
            text.push(letter);
        }
        text.push_str("\n-----END CERTIFICATE-----\n");
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_busy_computer_is_asked_again() {
        let mut asked = 0;
        let answer = patiently(Duration::from_secs(60), Duration::from_millis(1), || {
            asked += 1;
            if asked < 4 { Err(-36) } else { Ok("the list") }
        });
        assert_eq!(answer, Ok("the list"));
        assert_eq!(asked, 4);
    }

    #[test]
    fn one_that_never_answers_ends_in_its_error() {
        let start = Instant::now();
        let answer: Result<(), i32> =
            patiently(Duration::from_millis(50), Duration::from_millis(1), || Err(-36));
        assert_eq!(answer, Err(-36));
        assert!(start.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn programs_that_start_together_come_back_apart() {
        let waits: std::collections::HashSet<_> = (100..116).map(apart).collect();
        assert_eq!(waits.len(), 16);
    }

    #[test]
    fn this_computer_has_certificates() {
        assert!(!by_this_computer().unwrap().is_empty());
    }
}
