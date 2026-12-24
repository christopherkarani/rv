//! Puts the real value where the stand-in was in a request.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use hyper::header::{self, HeaderMap, HeaderValue};
use hyper::http::uri::PathAndQuery;
use hyper::{Request, Uri};

use crate::Loan;

/// Replaces every stand-in in the headers, in Basic sign-in and in the
/// address. Returns the names of the keys used. Request bodies are left
/// alone: no API rv knows takes its key there, and a stand-in in a body is
/// more often a file being uploaded.
pub(crate) fn request<B>(request: &mut Request<B>, loans: &[&Loan]) -> Vec<String> {
    let mut used = Vec::new();
    for loan in loans {
        let in_headers = headers(request.headers_mut(), loan);
        let in_address = address(request.uri_mut(), loan);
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
        let swapped = if text.contains(&loan.stand_in) {
            text.replace(&loan.stand_in, loan.value.expose())
        } else if name == header::AUTHORIZATION || name == header::PROXY_AUTHORIZATION {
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

/// `?key=…`, as the Gemini API takes it.
fn address(uri: &mut Uri, loan: &Loan) -> bool {
    let Some(text) = uri.path_and_query().map(PathAndQuery::as_str) else { return false };
    if !text.contains(&loan.stand_in) {
        return false;
    }
    let swapped = text.replace(&loan.stand_in, loan.value.expose());
    match swapped.parse::<Uri>() {
        Ok(parsed) => {
            *uri = parsed;
            true
        }
        Err(_) => false,
    }
}
