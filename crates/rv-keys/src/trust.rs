//! Which certificates count.
//!
//! rv itself trusts what this computer trusts, and never a file or folder that
//! an environment variable names. An agent sets the environment of the `rv
//! run` it starts, so such a variable could make a stranger's server look like
//! the API, and rv would hand it the key.

use std::path::Path;

use rustls::pki_types::CertificateDer;

/// What this computer trusts, whatever the environment says.
#[cfg(not(target_os = "macos"))]
pub(crate) fn by_this_computer() -> Vec<CertificateDer<'static>> {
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
    rustls_native_certs::load_certs_from_paths(file, folder).certs
}

/// What this computer trusts, whatever the environment says: the Keychain's
/// trust settings. The person's own come before the administrator's, and those
/// before Apple's.
#[cfg(target_os = "macos")]
pub(crate) fn by_this_computer() -> Vec<CertificateDer<'static>> {
    use std::collections::HashMap;
    use std::time::Duration;

    use security_framework::trust_settings::{Domain, TrustSettings, TrustSettingsForCertificate};

    /// `errSecNoTrustSettings`.
    const NO_SETTINGS: i32 = -25263;
    const ASK_AGAIN: u32 = 5;
    const MOMENT: Duration = Duration::from_millis(100);

    let mut all: HashMap<Vec<u8>, bool> = HashMap::new();
    for domain in [Domain::User, Domain::Admin, Domain::System] {
        let settings = TrustSettings::new(domain);
        // A busy Mac refuses now and then, and answers a moment later. Only a
        // person and an administrator may have no settings at all.
        let mut asked = 1;
        let certificates = loop {
            match settings.iter() {
                Ok(certificates) => break Some(certificates),
                Err(why) if why.code() == NO_SETTINGS || asked == ASK_AGAIN => break None,
                Err(_) => std::thread::sleep(MOMENT * asked),
            }
            asked += 1;
        };
        let Some(certificates) = certificates else { continue };
        for certificate in certificates {
            // No setting at all means that it is trusted.
            let trusted = match settings.tls_trust_settings_for_certificate(&certificate) {
                Ok(None) => true,
                Ok(Some(setting)) => matches!(
                    setting,
                    TrustSettingsForCertificate::TrustRoot
                        | TrustSettingsForCertificate::TrustAsRoot
                ),
                Err(_) => false,
            };
            all.entry(certificate.to_der()).or_insert(trusted);
        }
    }
    all.into_iter().filter(|(_, trusted)| *trusted).map(|(der, _)| der.into()).collect()
}

/// What programs here were told to trust besides. Only for the program: its
/// connections that hold no key must work as they did.
pub(crate) fn by_the_environment() -> Vec<CertificateDer<'static>> {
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
