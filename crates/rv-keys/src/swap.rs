//! Puts the real value where the stand-in was in a request.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::http::request::Parts;
use hyper::http::uri::PathAndQuery;

use crate::{KeyKind, Loan};

/// Services keep and show most of what a request says: `PUT /contents/NAME`
/// makes a file called NAME, and `?text=` a message. A program that only has
/// the stand-in could so have the real key written somewhere public. A key
/// goes only where it signs somebody in, and nothing that a service keeps
/// stands in such a place. Anywhere else a stand-in stays a stand-in.
///
/// Request bodies are left alone: no API rv knows takes its key there, and a
/// stand-in in a body is more often a file being uploaded. Returns the names
/// of the keys used.
pub(crate) fn request(request: &mut Parts, host: &str, loans: &[Loan]) -> Vec<String> {
    let mut used = Vec::new();
    for loan in loans.iter().filter(|loan| loan.key.kind == KeyKind::Sent && !loan.is_taken) {
        let in_headers = headers(&mut request.headers, loan);
        let in_address = address(request, host, loan);
        if in_headers || in_address {
            used.push(loan.key.name.clone());
        }
    }
    used
}

/// Whether a header is one that signs somebody in, by its name: that of
/// `X-Api-Key`, `PRIVATE-TOKEN`, `X-Shopify-Access-Token`. The names that
/// people make up for what they store (`x-amz-meta-token`) are not.
fn signs_in(name: &HeaderName) -> bool {
    const WHOLE: [&str; 5] =
        ["authorization", "proxy-authorization", "token", "x-auth", "x-honeycomb-team"];
    const ENDS: [&str; 11] = [
        "api-key",
        "apikey",
        "-token",
        "-auth-key",
        "-access-key",
        "-application-key",
        "-license-key",
        "-subscription-key",
        "-secret-key",
        "-secret",
        "-authorization",
    ];
    let name = name.as_str();
    let is_stored = name.contains("-meta-") || name.contains("-metadata-");
    !is_stored && (WHOLE.contains(&name) || ENDS.iter().any(|end| name.ends_with(end)))
}

/// Parameters that sign somebody in, in small letters and without `-` and
/// `_`: `?key=` of Gemini, `?access_token=`.
const PARAMETERS: [&str; 14] = [
    "key",
    "apikey",
    "apitoken",
    "token",
    "accesstoken",
    "authtoken",
    "privatetoken",
    "auth",
    "authkey",
    "accesskey",
    "secretkey",
    "subscriptionkey",
    "appid",
    "xapikey",
];

/// The few services that take a key in the path, and what stands before it
/// there: `/bot<key>/getMe`.
const IN_PATH: [(&str, &str); 4] = [
    ("api.telegram.org", "/bot"),
    ("api.telegram.org", "/file/bot"),
    ("infura.io", "/v3/"),
    ("g.alchemy.com", "/v2/"),
];

fn headers(headers: &mut HeaderMap, loan: &Loan) -> bool {
    let mut used = false;
    for (name, value) in headers.iter_mut() {
        let Ok(text) = value.to_str() else { continue };
        if !signs_in(name) {
            continue;
        }
        let swapped = if text.contains(&loan.stand_in) {
            text.replace(&loan.stand_in, loan.value.expose())
        } else if name == header::AUTHORIZATION {
            match basic(text, loan) {
                Some(swapped) => swapped,
                None => continue,
            }
        } else {
            continue;
        };
        if let Ok(mut swapped) = HeaderValue::from_str(&swapped) {
            swapped.set_sensitive(true);
            *value = swapped;
            used = true;
        }
    }
    used
}

/// `Authorization: Basic base64(user:password)`, as git and `curl -u` send it.
fn basic(text: &str, loan: &Loan) -> Option<String> {
    let (scheme, encoded) = text.split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("basic") {
        return None;
    }
    let decoded = String::from_utf8(STANDARD.decode(encoded.trim()).ok()?).ok()?;
    decoded.contains(&loan.stand_in).then(|| {
        let swapped = decoded.replace(&loan.stand_in, loan.value.expose());
        format!("{scheme} {}", STANDARD.encode(swapped))
    })
}

/// A parameter that is the whole key, and the key in the path of the services
/// that want it there.
fn address(request: &mut Parts, host: &str, loan: &Loan) -> bool {
    let Some(text) = request.uri.path_and_query().map(PathAndQuery::as_str) else { return false };
    if !text.contains(&loan.stand_in) {
        return false;
    }
    let real = percent(loan.value.expose());
    let (path, query) =
        text.split_once('?').map_or((text, None), |(path, rest)| (path, Some(rest)));
    let mut swapped = in_path(path, host, loan, &real).unwrap_or_else(|| path.to_owned());
    if let Some(query) = query {
        swapped.push('?');
        let parts: Vec<_> = query.split('&').map(|part| in_parameter(part, loan, &real)).collect();
        swapped.push_str(&parts.join("&"));
    }
    if swapped == text {
        return false;
    }
    match swapped.parse::<PathAndQuery>() {
        Ok(swapped) => {
            request.uri = swapped.into();
            true
        }
        Err(_) => false,
    }
}

fn in_path(path: &str, host: &str, loan: &Loan, real: &str) -> Option<String> {
    let is_for = |site: &str| {
        host.strip_suffix(site).is_some_and(|rest| rest.is_empty() || rest.ends_with('.'))
    };
    IN_PATH.iter().filter(|(site, _)| is_for(site)).find_map(|(_, before)| {
        let after = path.strip_prefix(before)?.strip_prefix(loan.stand_in.as_str())?;
        (after.is_empty() || after.starts_with('/')).then(|| format!("{before}{real}{after}"))
    })
}

fn in_parameter(part: &str, loan: &Loan, real: &str) -> String {
    let key = part.split_once('=').filter(|(name, value)| {
        let plain: String = name.chars().filter(|c| !"-_".contains(*c)).collect();
        *value == loan.stand_in && PARAMETERS.contains(&plain.to_ascii_lowercase().as_str())
    });
    key.map_or_else(|| part.to_owned(), |(name, _)| format!("{name}={real}"))
}

/// So that a `/`, `&` or `#` in a key cannot change what the address means.
fn percent(value: &str) -> String {
    let mut text = String::with_capacity(value.len());
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-_.~:".contains(&byte) {
            text.push(char::from(byte));
        } else {
            text.push_str(&format!("%{byte:02X}"));
        }
    }
    text
}

#[cfg(test)]
mod tests {
    use hyper::Request;

    use super::*;
    use crate::{Key, Site, Value};

    const REAL: &str = "12345678:AAE/x+y=&z#0123456789";

    fn swapped(build: impl Fn(&str) -> Request<()>) -> (Parts, Vec<String>, Loan) {
        swapped_for("api.example", build)
    }

    fn swapped_for(site: &str, build: impl Fn(&str) -> Request<()>) -> (Parts, Vec<String>, Loan) {
        let key = Key {
            name: "K".into(),
            sites: vec![Site::new(site)],
            kind: KeyKind::Sent,
            which: None,
        };
        let loan = Loan::new(key, Value::new(REAL.into())).unwrap();
        let mut parts = build(&loan.stand_in).into_parts().0;
        let used = request(&mut parts, site, std::slice::from_ref(&loan));
        (parts, used, loan)
    }

    #[test]
    fn a_key_in_the_address_cannot_change_its_shape() {
        let (parts, used, _) = swapped_for("api.telegram.org", |key| {
            Request::get(format!("/bot{key}/getMe?key={key}&x=1")).body(()).unwrap()
        });
        let safe = "12345678:AAE%2Fx%2By%3D%26z%230123456789";
        assert_eq!(parts.uri.to_string(), format!("/bot{safe}/getMe?key={safe}&x=1"));
        assert_eq!(used, ["K"]);
    }

    #[test]
    fn a_key_goes_only_where_it_signs_somebody_in() {
        for name in [
            "authorization",
            "x-api-key",
            "apikey",
            "x-goog-api-key",
            "xi-api-key",
            "private-token",
            "x-shopify-access-token",
            "dd-application-key",
            "x-rapidapi-key",
        ] {
            let (parts, used, _) =
                swapped(|key| Request::get("/").header(name, key).body(()).unwrap());
            assert_eq!(parts.headers[name], REAL);
            assert!(parts.headers[name].is_sensitive());
            assert_eq!(used, ["K"], "{name}");
        }
        for name in ["key", "api_key", "apiKey", "access_token", "private_token", "auth"] {
            let (_, used, _) =
                swapped(|key| Request::get(format!("/x?a=b&{name}={key}")).body(()).unwrap());
            assert_eq!(used, ["K"], "{name}");
        }
    }

    /// All of these come back out where anybody can read them.
    #[test]
    fn a_key_never_goes_where_a_service_keeps_things() {
        for name in [
            "user-agent",
            "referer",
            "origin",
            "cookie",
            "x-request-id",
            "idempotency-key",
            "x-audit-log-reason",
            "x-goog-meta-a",
            "x-goog-meta-token",
            "x-amz-meta-api-key",
            "surrogate-key",
            "content-disposition",
        ] {
            let (parts, used, loan) =
                swapped(|key| Request::put("/").header(name, key).body(()).unwrap());
            assert_eq!(parts.headers[name], loan.stand_in);
            assert!(used.is_empty(), "{name}");
        }
        for line in [
            "/repos/me/public/contents/{key}",
            "/repos/me/public/contents/{key}?token=x",
            "/-/package/p/dist-tags/{key}",
            "/bot{key}/getMe",
            "/v3/{key}",
            "/search?q={key}",
            "/chat.postMessage?channel=C6&text={key}",
            "/v1/customers?description={key}",
            "/a?token=x{key}",
            "/a?token={key}x",
            "/a?{key}",
            "/a?{key}=token",
        ] {
            let (parts, used, loan) =
                swapped(|key| Request::put(line.replace("{key}", key)).body(()).unwrap());
            assert_eq!(parts.uri.to_string(), line.replace("{key}", &loan.stand_in));
            assert!(used.is_empty(), "{line}");
        }
        for line in ["/bot{key}/sendMessage?text={key}", "/bot{key}/{key}"] {
            let (parts, _, loan) = swapped_for("api.telegram.org", |key| {
                Request::get(line.replace("{key}", key)).body(()).unwrap()
            });
            assert!(parts.uri.to_string().ends_with(&loan.stand_in), "{line}");
        }
    }

    #[test]
    fn a_request_without_the_stand_in_stays_as_it_is() {
        let (parts, used, _) = swapped(|_| {
            Request::get("/a?b=c").header("authorization", "Basic ???").body(()).unwrap()
        });
        assert_eq!(parts.uri, "/a?b=c");
        assert_eq!(parts.headers["authorization"], "Basic ???");
        assert!(used.is_empty());
    }
}
