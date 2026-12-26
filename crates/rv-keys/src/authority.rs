//! A certificate authority that lives as long as one run.
//!
//! Its private key never leaves memory, and its certificate says that it may
//! only vouch for the hosts the run's keys belong to. A copy of the
//! certificate is useless for reading any other traffic.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, SystemTime};

use base64::Engine as _;
use base64::prelude::BASE64_STANDARD;
use rcgen::{
    BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, GeneralSubtree, IsCa,
    Issuer, KeyPair, KeyUsagePurpose, NameConstraints, PublicKeyData as _,
};
use rustls::ServerConfig;
use rustls::pki_types::PrivateKeyDer;
use sha2::{Digest as _, Sha256};

pub(crate) struct Authority {
    issuer: Issuer<'static, KeyPair>,
    /// The key of every host it answers as.
    key: KeyPair,
    /// The certificate programs are told to trust.
    pub(crate) certificate: String,
    made: Mutex<HashMap<String, Arc<ServerConfig>>>,
}

type Failure = Box<dyn std::error::Error + Send + Sync>;

const DAY: Duration = Duration::from_secs(24 * 60 * 60);

/// From yesterday, for a clock that is a little slow, for a year. Apple's
/// programs refuse a certificate that says it is good for much longer.
fn valid_now(params: &mut CertificateParams) {
    let now = SystemTime::now();
    params.not_before = (now - DAY).into();
    params.not_after = (now + 365 * DAY).into();
}

impl Authority {
    pub(crate) fn new(hosts: impl IntoIterator<Item = String>) -> Result<Self, Failure> {
        let mut params = CertificateParams::default();
        valid_now(&mut params);
        params.distinguished_name.push(DnType::CommonName, "rv, this run only");
        params.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        params.key_usages = vec![KeyUsagePurpose::KeyCertSign];
        params.name_constraints = Some(NameConstraints {
            permitted_subtrees: hosts.into_iter().map(GeneralSubtree::DnsName).collect(),
            excluded_subtrees: Vec::new(),
        });
        let key = KeyPair::generate()?;
        let certificate = params.self_signed(&key)?.pem();
        let issuer = Issuer::new(params, key);
        Ok(Self { issuer, key: KeyPair::generate()?, certificate, made: Mutex::default() })
    }

    /// The hash of the public key it answers with, as Chromium takes it for a
    /// certificate that its own list does not know.
    pub(crate) fn hash(&self) -> String {
        BASE64_STANDARD.encode(Sha256::digest(self.key.subject_public_key_info()))
    }

    /// A TLS server setup that answers as `host`. HTTP/1.1 only: one
    /// connection in, one out, one request at a time.
    pub(crate) fn answer_as(&self, host: &str) -> Result<Arc<ServerConfig>, Failure> {
        let mut made = self.made.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(config) = made.get(host) {
            return Ok(Arc::clone(config));
        }
        let mut params = CertificateParams::new(vec![host.to_owned()])?;
        valid_now(&mut params);
        // Python 3.13 and later refuse a certificate that does not say which
        // authority signed it.
        params.use_authority_key_identifier_extension = true;
        params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
        params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        let leaf = params.signed_by(&self.key, &self.issuer)?;
        let key = PrivateKeyDer::try_from(self.key.serialize_der())?;
        let mut config = ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::aws_lc_rs::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(vec![leaf.der().clone()], key)?;
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        let config = Arc::new(config);
        made.insert(host.to_owned(), Arc::clone(&config));
        Ok(config)
    }
}
