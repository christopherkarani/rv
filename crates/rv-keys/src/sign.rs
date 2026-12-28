//! Signs AWS requests again.
//!
//! An AWS secret is never sent. The program signs with the stand-ins, which
//! proves nothing to Amazon. rv reads what was signed, checks that it is for
//! the part of AWS and the region the key was added for, and signs the same
//! request with the real pair, using Amazon's own library.

use std::time::SystemTime;

use aws_credential_types::Credentials;
use aws_sigv4::http_request::{
    PayloadChecksumKind, PercentEncodingMode, SignableBody, SignableRequest, SigningSettings,
    UriPathNormalizationMode, sign,
};
use aws_sigv4::sign::v4;
use hyper::header::{self, HeaderName, HeaderValue};
use hyper::http::request::Parts;

use crate::known::aws_part;
use crate::{KeyKind, Loan};

const HASH: HeaderName = HeaderName::from_static("x-amz-content-sha256");

/// Headers the signer writes itself.
const OURS: [HeaderName; 4] = [
    header::AUTHORIZATION,
    HeaderName::from_static("x-amz-date"),
    HeaderName::from_static("x-amz-security-token"),
    HASH,
];

/// A request that has to be signed again before it leaves.
#[derive(Debug)]
pub(crate) struct Order<'l> {
    loan: &'l Loan,
    region: String,
    part: String,
    /// What the program said about the body, when Amazon checks it anyway.
    /// Without this rv must read the whole body first.
    pub(crate) hash: Option<String>,
}

/// What rv says when it will not sign.
pub(crate) type Refusal = String;

/// Finds out whether a request was signed with a stand-in, and whether rv may
/// sign it for `host`. `None` means it holds no stand-in of an AWS key.
pub(crate) fn order<'l>(
    request: &Parts,
    host: &str,
    loans: &'l [Loan],
) -> Result<Option<Order<'l>>, Refusal> {
    for loan in loans.iter().filter(|loan| loan.key.kind == KeyKind::AwsSigning) {
        let Some((id, _)) = loan.stand_in.split_once(':') else { continue };
        let header = request.headers.get(header::AUTHORIZATION);
        let Some(claim) = header.and_then(|h| h.to_str().ok()).filter(|h| h.contains(id)) else {
            if request.uri.query().is_some_and(|query| query.contains(id)) {
                return Err("rv cannot sign an address that somebody else will open. \
                            Send the request itself instead."
                    .to_owned());
            }
            continue;
        };
        let mut scope = claim
            .strip_prefix("AWS4-HMAC-SHA256 ")
            .and_then(|rest| rest.split([',', ' ']).find_map(|p| p.strip_prefix("Credential=")))
            .ok_or("rv only signs AWS requests of the AWS4-HMAC-SHA256 kind.")?
            .split('/');
        let parts = [scope.next(), scope.next(), scope.next(), scope.next(), scope.next()];
        let [Some(signer), Some(_day), Some(region), Some(part), Some("aws4_request")] = parts
        else {
            return Err("rv could not read what this AWS request was signed for.".to_owned());
        };
        if loan.is_taken {
            return Err("This AWS key was taken away from this program.".to_owned());
        }
        if signer != id {
            return Err("This AWS request was signed with another key.".to_owned());
        }
        // Services that speak Amazon's S3 language elsewhere have no regions
        // rv knows. The signature names their host, so it works only there.
        let (own_part, own_region) = aws_part(host).unwrap_or(("s3", region));
        if (part, region) != (own_part, own_region) {
            return Err(format!(
                "The key {} is for {own_part} in {own_region}, and this request was signed for \
                 {part} in {region}.",
                loan.key.name
            ));
        }
        return Ok(Some(Order {
            loan,
            region: region.to_owned(),
            part: part.to_owned(),
            hash: hash(request, part)?,
        }));
    }
    Ok(None)
}

/// What the program says the body's hash is. For S3 that is enough, because
/// S3 compares it with the body it gets. The others never see it.
fn hash(request: &Parts, part: &str) -> Result<Option<String>, Refusal> {
    let Some(said) = request.headers.get(HASH) else { return Ok(None) };
    let said = said.to_str().unwrap_or("");
    let is_hash = said.len() == 64 && said.bytes().all(|b| b.is_ascii_hexdigit());
    match said {
        "UNSIGNED-PAYLOAD" | "STREAMING-UNSIGNED-PAYLOAD-TRAILER" if part == "s3" => {
            Ok(Some(said.to_owned()))
        }
        _ if is_hash && part == "s3" => Ok(Some(said.to_owned())),
        _ if is_hash => Ok(None),
        _ => Err("This AWS request signs its body piece by piece, and rv cannot do that again. \
                  Turn off signed payloads: rv is on this computer, and the way to AWS is \
                  encrypted."
            .to_owned()),
    }
}

impl Order<'_> {
    pub(crate) fn key(&self) -> &str {
        &self.loan.key.name
    }

    /// Replaces the stand-in's signature with a real one. `body` is needed
    /// when [`Order::hash`] is empty.
    pub(crate) fn sign(&self, request: &mut Parts, host: &str, body: &[u8]) -> Result<(), Refusal> {
        let failed = |why: &dyn std::fmt::Display| format!("rv could not sign for AWS: {why}");
        let sends_hash = request.headers.contains_key(HASH) || self.part == "s3";
        for name in OURS {
            request.headers.remove(name);
        }
        let mut settings = SigningSettings::default();
        if sends_hash {
            settings.payload_checksum_kind = PayloadChecksumKind::XAmzSha256;
        }
        if self.part == "s3" {
            settings.percent_encoding_mode = PercentEncodingMode::Single;
            settings.uri_path_normalization_mode = UriPathNormalizationMode::Disabled;
        }
        let (id, secret) = self.loan.value.expose().split_once(':').ok_or("rv has half a key.")?;
        let identity = Credentials::new(id, secret, None, None, "rv").into();
        let params = v4::SigningParams::builder()
            .identity(&identity)
            .region(&self.region)
            .name(&self.part)
            .time(SystemTime::now())
            .settings(settings)
            .build()
            .map_err(|e| failed(&e))?
            .into();
        // Only headers that nothing between here and Amazon changes.
        let signed = request.headers.iter().filter(|(name, _)| {
            let name = name.as_str();
            ["host", "content-type", "content-md5"].contains(&name) || name.starts_with("x-amz-")
        });
        let signed: Vec<(&str, &str)> = signed
            .map(|(name, value)| Ok((name.as_str(), value.to_str().map_err(|e| failed(&e))?)))
            .collect::<Result<_, Refusal>>()?;
        let body = match self.hash.as_deref() {
            None => SignableBody::Bytes(body),
            Some(hash) => SignableBody::Precomputed(hash.to_owned()),
        };
        let address = format!("https://{host}{}", request.uri);
        let signable =
            SignableRequest::new(request.method.as_str(), address, signed.into_iter(), body)
                .map_err(|e| failed(&e))?;
        let (instructions, _) = sign(signable, &params).map_err(|e| failed(&e))?.into_parts();
        for header in instructions.into_parts().0 {
            let mut value = HeaderValue::from_str(header.value()).map_err(|e| failed(&e))?;
            value.set_sensitive(true);
            request.headers.insert(HeaderName::from_static(header.name()), value);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use hyper::Request;

    use super::*;
    use crate::{Key, Site, Value};

    const REAL: &str = "AKIAIOSFODNN7EXAMPLE:wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY";
    const S3: &str = "s3.eu-central-1.amazonaws.com";

    fn loans() -> Vec<Loan> {
        let sites = vec![Site::new(S3), Site::new("minio.key.test")];
        let key = Key { name: "AWS".into(), sites, kind: KeyKind::AwsSigning, which: None };
        vec![Loan::new(key, Value::new(REAL.into())).unwrap()]
    }

    fn signed(loans: &[Loan], scope: &str) -> Parts {
        let id = loans[0].stand_in.split_once(':').unwrap().0;
        let claim = format!(
            "AWS4-HMAC-SHA256 Credential={id}/20261224/{scope}/aws4_request, SignedHeaders=host, \
             Signature=00"
        );
        let request = Request::get("/photos/a%20b?list").header("host", S3);
        request.header("authorization", claim).body(()).unwrap().into_parts().0
    }

    #[test]
    fn a_request_for_the_keys_own_part_is_signed_again() {
        let loans = loans();
        let mut request = signed(&loans, "eu-central-1/s3");
        let order = order(&request, S3, &loans).unwrap().unwrap();
        order.sign(&mut request, S3, b"").unwrap();
        let claim = request.headers["authorization"].to_str().unwrap();
        assert!(claim.contains("Credential=AKIAIOSFODNN7EXAMPLE/"), "{claim}");
        assert!(claim.contains("/eu-central-1/s3/aws4_request"), "{claim}");
        assert!(request.headers["authorization"].is_sensitive());
        assert!(request.headers.contains_key("x-amz-date") && request.headers.contains_key(HASH));
        let all = format!("{:?}", request.headers);
        assert!(!all.contains("wJalrXUtnFEMI"), "{all}");
    }

    #[test]
    fn another_part_region_or_key_is_refused() {
        let loans = loans();
        for scope in ["eu-central-1/dynamodb", "us-east-1/s3", "us-east-1/iam", "eu-central-1", ""]
        {
            assert!(order(&signed(&loans, scope), S3, &loans).is_err(), "{scope}");
        }
        // Not Amazon: S3 only, in whatever region that service calls itself.
        assert!(order(&signed(&loans, "auto/s3"), "minio.key.test", &loans).unwrap().is_some());
        assert!(order(&signed(&loans, "auto/iam"), "minio.key.test", &loans).is_err());

        let id = loans[0].stand_in.split_once(':').unwrap().0;
        let bearer = |text: String| {
            Request::get("/").header("authorization", text).body(()).unwrap().into_parts().0
        };
        assert!(order(&bearer(format!("Bearer {id}")), S3, &loans).is_err());
        let forged =
            format!("AWS4-HMAC-SHA256 Credential=X{id}/20261224/eu-central-1/s3/aws4_request");
        assert!(order(&bearer(forged), S3, &loans).is_err());
        assert!(order(&bearer("Bearer other".into()), S3, &loans).unwrap().is_none());
        let presigned =
            Request::get(format!("/a?X-Amz-Credential={id}%2F20261224")).body(()).unwrap();
        assert!(order(&presigned.into_parts().0, S3, &loans).is_err());
    }

    #[test]
    fn a_body_signed_in_pieces_is_refused() {
        let loans = loans();
        for (said, fine) in [
            ("UNSIGNED-PAYLOAD", true),
            ("STREAMING-UNSIGNED-PAYLOAD-TRAILER", true),
            (&"a".repeat(64), true),
            ("STREAMING-AWS4-HMAC-SHA256-PAYLOAD", false),
            ("STREAMING-AWS4-HMAC-SHA256-EVENTS", false),
            ("", false),
        ] {
            let mut request = signed(&loans, "eu-central-1/s3");
            request.headers.insert(HASH, said.parse().unwrap());
            assert_eq!(order(&request, S3, &loans).is_ok(), fine, "{said}");
        }
        // Only S3 checks the hash itself, so elsewhere rv makes its own.
        assert_eq!(hash(&signed(&loans, "a/s3"), "sqs").unwrap(), None);
    }
}
