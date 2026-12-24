//! Puts the real value where the stand-in was in a request.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::http::request::Parts;
use hyper::http::uri::PathAndQuery;

use crate::{KeyKind, Loan};

/// Headers that never sign anybody in, and that services like to store and
/// show. A stand-in in one of these stays a stand-in.
const NOT_FOR_KEYS: [HeaderName; 3] = [header::USER_AGENT, header::REFERER, header::ORIGIN];

/// Replaces every stand-in in the headers, in Basic sign-in and in the
/// address. Returns the names of the keys used. Request bodies are left
/// alone: no API rv knows takes its key there, and a stand-in in a body is
/// more often a file being uploaded.
pub(crate) fn request(request: &mut Parts, loans: &[Loan]) -> Vec<String> {
    let mut used = Vec::new();
    for loan in loans.iter().filter(|loan| loan.key.kind == KeyKind::Sent) {
        let in_headers = headers(&mut request.headers, loan);
        let in_address = address(request, loan);
        if in_headers || in_address {
            used.push(loan.key.name.clone());
        }
    }
    used
}

fn headers(headers: &mut HeaderMap, loan: &Loan) -> bool {
    let mut used = false;
    for (name, value) in headers.iter_mut() {
        let Ok(text) = value.to_str() else { continue };
        let swapped = if NOT_FOR_KEYS.contains(name) {
            continue;
        } else if text.contains(&loan.stand_in) {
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

/// `?key=…`, as the Gemini API takes it, or a part of the path, as Telegram
/// does.
fn address(request: &mut Parts, loan: &Loan) -> bool {
    let Some(text) = request.uri.path_and_query().map(PathAndQuery::as_str) else { return false };
    if !text.contains(&loan.stand_in) {
        return false;
    }
    let swapped = text.replace(&loan.stand_in, &percent(loan.value.expose()));
    match swapped.parse::<PathAndQuery>() {
        Ok(swapped) => {
            request.uri = swapped.into();
            true
        }
        Err(_) => false,
    }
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
        let key =
            Key { name: "K".into(), sites: vec![Site::new("api.example")], kind: KeyKind::Sent };
        let loan = Loan::new(key, Value::new(REAL.into())).unwrap();
        let mut parts = build(&loan.stand_in).into_parts().0;
        let used = request(&mut parts, std::slice::from_ref(&loan));
        (parts, used, loan)
    }

    #[test]
    fn a_key_in_the_address_cannot_change_its_shape() {
        let (parts, used, _) =
            swapped(|key| Request::get(format!("/bot{key}/getMe?key={key}&x=1")).body(()).unwrap());
        let safe = "12345678:AAE%2Fx%2By%3D%26z%230123456789";
        assert_eq!(parts.uri.to_string(), format!("/bot{safe}/getMe?key={safe}&x=1"));
        assert_eq!(used, ["K"]);
    }

    #[test]
    fn a_key_goes_only_where_keys_belong() {
        let (parts, used, loan) = swapped(|key| {
            let request = Request::get("/").header("user-agent", key).header("referer", key);
            request.header("x-api-key", key).header("apikey", key).body(()).unwrap()
        });
        assert_eq!(parts.headers["user-agent"], loan.stand_in);
        assert_eq!(parts.headers["referer"], loan.stand_in);
        // Some APIs want the same key twice.
        assert_eq!(parts.headers["x-api-key"], REAL);
        assert_eq!(parts.headers["apikey"], REAL);
        assert!(parts.headers["apikey"].is_sensitive());
        assert_eq!(used, ["K"]);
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
