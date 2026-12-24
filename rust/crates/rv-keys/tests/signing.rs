//! Amazon's own signer against Amazon's own examples, so that the swap can
//! sign again with it. Ported settings: whether a path is tidied, whether the
//! body's hash is a header, and whether a session token is signed.

#![allow(missing_docs, clippy::unwrap_used, clippy::indexing_slicing)]

use std::time::{Duration, SystemTime};

use aws_credential_types::Credentials;
use aws_sigv4::http_request::{
    PayloadChecksumKind, SessionTokenMode, SignableBody, SignableRequest, SigningSettings,
    UriPathNormalizationMode, sign,
};
use aws_sigv4::sign::v4;
use rv_testkit::SigningVector;

/// A bare space in an address is not HTTP: no program can send it through the
/// swap, and hyper refuses it.
const NOT_HTTP: [&str; 2] = ["get-space-normalized", "get-space-unnormalized"];

fn signature(vector: &SigningVector) -> Result<String, String> {
    let say = |e: &dyn std::fmt::Display| format!("{}: {e}", vector.name);
    let (head, body) = vector.request.split_once("\n\n").unwrap_or((&vector.request, ""));
    let mut lines = head.trim_end().lines();
    let first = lines.next().unwrap();
    let (method, rest) = first.split_once(' ').unwrap();
    let address = rest.rsplit_once(' ').unwrap().0;
    let mut headers: Vec<(String, String)> = Vec::new();
    for line in lines {
        if line.starts_with([' ', '\t']) {
            let last = headers.last_mut().unwrap();
            last.1 = format!("{} {}", last.1, line.trim());
        } else {
            let (name, value) = line.split_once(':').unwrap();
            headers.push((name.to_ascii_lowercase(), value.trim().to_owned()));
        }
    }

    let context = &vector.context;
    let flag = |name: &str| context[name].as_bool().unwrap_or(false);
    let word = |name: &str| context["credentials"][name].as_str().map(str::to_owned);
    let mut settings = SigningSettings::default();
    if flag("sign_body") {
        settings.payload_checksum_kind = PayloadChecksumKind::XAmzSha256;
    }
    if !flag("normalize") {
        settings.uri_path_normalization_mode = UriPathNormalizationMode::Disabled;
    }
    if flag("omit_session_token") {
        settings.session_token_mode = SessionTokenMode::Exclude;
    }
    let identity = Credentials::new(
        word("access_key_id").unwrap(),
        word("secret_access_key").unwrap(),
        word("token"),
        None,
        "rv",
    )
    .into();
    // Every example is from the same moment, 2015-08-30T12:36:00Z.
    assert_eq!(context["timestamp"], "2015-08-30T12:36:00Z");
    let params = v4::SigningParams::builder()
        .identity(&identity)
        .region(context["region"].as_str().unwrap())
        .name(context["service"].as_str().unwrap())
        .time(SystemTime::UNIX_EPOCH + Duration::from_secs(1_440_938_160))
        .settings(settings)
        .build()
        .map_err(|e| say(&e))?
        .into();
    let host = &headers.iter().find(|(name, _)| name == "host").unwrap().1;
    let request = SignableRequest::new(
        method,
        format!("https://{host}{address}"),
        headers.iter().map(|(n, v)| (n.as_str(), v.as_str())),
        SignableBody::Bytes(body.trim_end_matches('\n').as_bytes()),
    )
    .map_err(|e| say(&e))?;
    Ok(sign(request, &params).map_err(|e| say(&e))?.into_parts().1)
}

#[test]
fn amazons_examples_come_out_the_same() {
    let mut vectors = rv_testkit::signing_vectors();
    vectors.retain(|vector| !NOT_HTTP.contains(&&*vector.name));
    let mut wrong = Vec::new();
    for vector in &vectors {
        match signature(vector) {
            Ok(signature) if signature == vector.signature.trim() => {}
            Ok(_) => wrong.push(format!("{}: another signature", vector.name)),
            Err(why) => wrong.push(why),
        }
    }
    println!("{} of {} the same", vectors.len() - wrong.len(), vectors.len());
    assert!(wrong.is_empty(), "{wrong:#?}");
}
