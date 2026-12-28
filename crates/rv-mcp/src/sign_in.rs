//! Signing in to a server, in the person's own browser.
//!
//! The browser comes back to a page on this computer that is there for this
//! one sign-in. What the server hands out goes straight to the
//! [`Vault`]. The library checks everything else: whose page it
//! was, that the answer belongs to this question, and who may give keys out.

use std::sync::Arc;
use std::time::Duration;

use rmcp::transport::auth::{
    AuthError, AuthorizationManager, AuthorizationRequest, CredentialStore as _, OAuthState,
};
use rv_core::Result;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Notify;

use crate::{How, Server, Vault};

/// How long a service may take to hear that somebody signs out.
const TO_SIGN_OUT: Duration = Duration::from_secs(6);

/// Ends the wait for a person, from another thread.
#[derive(Debug, Clone, Default)]
pub struct Stop(Arc<Notify>);

impl Stop {
    /// Ends it now, or as soon as there is one.
    pub fn now(&self) {
        self.0.notify_one();
    }
}

/// Why a sign-in did not work.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum NoSignIn {
    /// The person said no on the page.
    Closed,
    /// The person did not want to wait any longer.
    Stopped,
    /// Nobody came back in time.
    Waited,
    /// The server lets no new program in by itself: it wants a key.
    NotOffered,
    /// Something else, in the server's or the system's words.
    Other(String),
}

impl std::fmt::Display for NoSignIn {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Closed => f.write_str("The sign-in page said no."),
            Self::Stopped => f.write_str("You stopped the sign-in."),
            Self::Waited => f.write_str("Nobody signed in."),
            Self::NotOffered => f.write_str("This server has no sign-in for rv. It wants a key."),
            Self::Other(why) => write!(f, "The sign-in failed: {why}"),
        }
    }
}

/// Signs in to the server `name` at an address, and keeps the sign-in.
/// `open` gets the page to show. Waits at most `most`, or until `stop`.
///
/// # Errors
///
/// Outside, when rv itself cannot start. Inside, why there is no sign-in.
pub fn sign_in(
    name: &str,
    how: &How,
    vault: &Vault,
    most: Duration,
    stop: &Stop,
    open: impl FnOnce(&str),
) -> Result<Result<(), NoSignIn>> {
    crate::link::use_rvs_crypto();
    // Before anybody signs in for nothing, and while there is a terminal.
    vault.store()?;
    let done = async {
        tokio::select! {
            done = go(name, how, vault, most, open) => done,
            () = stop.0.notified() => Err(NoSignIn::Stopped),
        }
    };
    Ok(crate::runtime()?.block_on(done))
}

/// Tells the service that a sign-in is over, so that it is not on the
/// person's list there any more. Whether the service took it: many do not
/// offer that. The sign-in here is the [`Vault`]'s to forget.
#[must_use]
pub fn sign_out(server: &Server, vault: &Vault) -> bool {
    crate::link::use_rvs_crypto();
    // While there is a terminal.
    if vault.store().is_err() {
        return false;
    }
    let Ok(runtime) = crate::runtime() else { return false };
    let told = async { tokio::time::timeout(TO_SIGN_OUT, tell(server, vault)).await };
    matches!(runtime.block_on(told), Ok(Some(())))
}

async fn tell(server: &Server, vault: &Vault) -> Option<()> {
    let kept = vault.sign_in(&server.name, &server.how).load().await.ok()??;
    let manager = AuthorizationManager::new(server.how.url()?).await.ok()?;
    let service = manager.resolve_metadata().await.ok()?.metadata;
    // The sign-in goes only to the one that gave it out.
    let whose = service.issuer.as_ref().unwrap_or(&service.token_endpoint);
    if kept.issuer.as_ref() != Some(whose) {
        return None;
    }
    let page = service.additional_fields.get("revocation_endpoint")?.as_str()?.to_owned();
    if !page.starts_with("https://") && !crate::servers::is_here(&page) {
        return None;
    }
    let client = crate::link::client().ok()?;
    let all = serde_json::to_value(&kept).ok()?;
    let mut took = None;
    // The first one ends the whole sign-in where a service follows the rule.
    for kind in ["refresh_token", "access_token"] {
        let Some(token) = all.pointer(&format!("/token_response/{kind}")) else { continue };
        let form = format!(
            "token={}&token_type_hint={kind}&client_id={}",
            coded(token.as_str()?),
            coded(&kept.client_id)
        );
        let sent = client
            .post(&page)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(form)
            .send()
            .await;
        if sent.ok()?.status().is_success() {
            took = Some(());
        }
    }
    took
}

/// With percent codes for everything that means something in a form.
fn coded(text: &str) -> String {
    use std::fmt::Write as _;
    let mut out = String::new();
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            out.push(char::from(byte));
        } else {
            let _ = write!(out, "%{byte:02X}");
        }
    }
    out
}

async fn go(
    name: &str,
    how: &How,
    vault: &Vault,
    most: Duration,
    open: impl FnOnce(&str),
) -> Result<(), NoSignIn> {
    let url = how.url().ok_or(NoSignIn::NotOffered)?;
    let mut manager = AuthorizationManager::new(url).await.map_err(said)?;
    manager.set_credential_store(vault.sign_in(name, how));
    let door = TcpListener::bind(("127.0.0.1", 0)).await.map_err(|e| other(&e))?;
    let port = door.local_addr().map_err(|e| other(&e))?.port();
    let back = format!("http://127.0.0.1:{port}/callback");

    let mut state = OAuthState::Unauthorized(manager);
    let request =
        AuthorizationRequest::new(back).with_client_name("rv").with_initial_scope_selection();
    state.start_authorization(request).await.map_err(said)?;
    open(&state.get_authorization_url().await.map_err(said)?);

    let answer = tokio::time::timeout(most, wait(&door, port)).await;
    let (stream, answer) = answer.map_err(|_| NoSignIn::Waited)?;
    let done = match refusal(&answer) {
        Some(why) => Err(why),
        None => state.handle_callback_url(&answer).await.map_err(said),
    };
    show(stream, done.as_ref().err()).await;
    done
}

fn said(why: AuthError) -> NoSignIn {
    match why {
        AuthError::RegistrationFailed(_) | AuthError::NoAuthorizationSupport => {
            NoSignIn::NotOffered
        }
        why => NoSignIn::Other(crate::trouble::tidy(&why.to_string())),
    }
}

fn other(why: &std::io::Error) -> NoSignIn {
    NoSignIn::Other(why.to_string())
}

/// What the page came back with instead of a yes.
fn refusal(url: &str) -> Option<NoSignIn> {
    let query = url.split_once('?').map_or("", |(_, query)| query);
    let value = |name: &str| {
        let mut parts = query.split('&').filter_map(|part| part.split_once('='));
        parts.find(|(known, _)| *known == name).map(|(_, value)| plain(value))
    };
    let why = value("error")?;
    Some(match why.as_str() {
        "access_denied" => NoSignIn::Closed,
        _ => {
            let words = value("error_description").unwrap_or(why);
            NoSignIn::Other(crate::trouble::tidy(&words))
        }
    })
}

/// Takes the percent codes out.
fn plain(text: &str) -> String {
    let mut bytes = Vec::new();
    let mut rest = text.as_bytes();
    while let [first, after @ ..] = rest {
        rest = after;
        let code = match (first, after) {
            (b'%', [a, b, ..]) => std::str::from_utf8(&[*a, *b])
                .ok()
                .and_then(|code| u8::from_str_radix(code, 16).ok()),
            _ => None,
        };
        if let Some(byte) = code {
            bytes.push(byte);
            rest = rest.get(2..).unwrap_or_default();
        } else {
            bytes.push(if *first == b'+' { b' ' } else { *first });
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

/// Waits for the browser to come back. Browsers also ask for a picture for
/// the tab, and other programs may knock.
async fn wait(door: &TcpListener, port: u16) -> (TcpStream, String) {
    loop {
        let Ok((mut stream, _)) = door.accept().await else {
            tokio::time::sleep(Duration::from_millis(50)).await;
            continue;
        };
        let reading = tokio::time::timeout(Duration::from_secs(5), request(&mut stream));
        let Ok(Some(path)) = reading.await else { continue };
        if path.starts_with("/callback?") {
            return (stream, format!("http://127.0.0.1:{port}{path}"));
        }
        let none = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        let _ = stream.write_all(none.as_bytes()).await;
    }
}

/// The path that a browser asks for.
async fn request(stream: &mut TcpStream) -> Option<String> {
    let mut text = Vec::new();
    let mut chunk = [0; 2048];
    while !text.windows(4).any(|end| end == b"\r\n\r\n") {
        let more = stream.read(&mut chunk).await.ok().filter(|more| *more > 0)?;
        text.extend_from_slice(chunk.get(..more)?);
        if text.len() > 64 * 1024 {
            return None;
        }
    }
    let text = String::from_utf8_lossy(&text);
    let mut words = text.lines().next()?.split(' ');
    (words.next()? == "GET").then(|| words.next().map(str::to_owned))?
}

/// The last page the person sees.
async fn show(mut stream: TcpStream, why: Option<&NoSignIn>) {
    let (title, text) = match why {
        None => ("Signed in", "You can close this page and go back to your terminal."),
        Some(_) => ("Not signed in", "Go back to your terminal to see why."),
    };
    let page = format!(
        "<!doctype html><meta charset=utf-8><meta name=color-scheme content=\"light dark\">\
         <title>{title}</title><style>body{{font:16px/1.5 system-ui;display:grid;\
         place-content:center;height:90vh;text-align:center}}p{{opacity:.7}}</style>\
         <main><h1>{title}</h1><p>{text}</p></main>"
    );
    let answer = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\n\
         Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n{page}",
        page.len()
    );
    let _ = stream.write_all(answer.as_bytes()).await;
    let _ = stream.shutdown().await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_no_is_not_a_failure() {
        let came = |query: &str| refusal(&format!("http://127.0.0.1:1/callback?{query}"));
        assert_eq!(came("error=access_denied&state=x"), Some(NoSignIn::Closed));
        assert_eq!(
            came("error=server_error&error_description=Try+again%21"),
            Some(NoSignIn::Other("Try again!".into()))
        );
        assert_eq!(came("code=error&state=x"), None);
        assert_eq!(plain("100%"), "100%");
        let odd = "a+b/c=d é&x~";
        assert_eq!(coded(odd), "a%2Bb%2Fc%3Dd%20%C3%A9%26x~");
        assert_eq!(plain(&coded(odd)), odd);
    }
}
