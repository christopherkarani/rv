//! A server on the internet, with a sign-in, on a port of this computer.

use std::collections::HashMap;
use std::io::{Read as _, Write as _};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

/// What the site has seen and handed out.
#[derive(Default)]
pub struct Book {
    /// Every request: its path, and its headers in small letters.
    pub asked: Vec<(String, HashMap<String, String>)>,
    /// The sign-in that counts now.
    pub access: String,
    pub refresh: String,
    /// How often somebody handed in a refresh token.
    pub refreshed: usize,
    /// How often that token had been used before.
    pub reused: usize,
    /// How long a sign-in says it lasts.
    pub lasts: u64,
    /// What was handed back at the end.
    pub ended: Vec<String>,
}

#[derive(Clone)]
pub struct Site {
    pub base: String,
    pub book: Arc<Mutex<Book>>,
    /// Where `/away` leads.
    away: String,
}

/// Made up here, and nobody's.
pub const KEY: &str = "acme_live_9Kd2LmXz7TnRk4Ws8YbQ";

impl Site {
    pub fn open(away: &str) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let book = Arc::new(Mutex::new(Book { lasts: 3600, ..Book::default() }));
        let site = Self { base, book, away: away.to_owned() };
        let mine = site.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let site = mine.clone();
                std::thread::spawn(move || site.answer(stream));
            }
        });
        site
    }

    pub fn paths(&self) -> Vec<String> {
        self.book.lock().unwrap().asked.iter().map(|(path, _)| path.clone()).collect()
    }

    fn answer(&self, mut stream: TcpStream) {
        let Some((line, headers, body)) = read(&mut stream) else { return };
        let mut words = line.split(' ');
        let (method, path) = (words.next().unwrap(), words.next().unwrap());
        self.book.lock().unwrap().asked.push((path.to_owned(), headers.clone()));
        let base = &self.base;
        let (status, extra, answer) = match (method, path.split('?').next().unwrap()) {
            ("GET", "/.well-known/oauth-protected-resource/mcp") => ok(json!({
                "resource": format!("{base}/mcp"), "authorization_servers": [base],
            })),
            ("GET", "/.well-known/oauth-authorization-server") => ok(json!({
                "issuer": base, "authorization_endpoint": format!("{base}/authorize"),
                "token_endpoint": format!("{base}/token"),
                "registration_endpoint": format!("{base}/register"),
                "revocation_endpoint": format!("{base}/revoke"),
                "response_types_supported": ["code"],
                "code_challenge_methods_supported": ["S256"],
                "token_endpoint_auth_methods_supported": ["none"],
            })),
            ("POST", "/register") => {
                let mut asked: Value = serde_json::from_slice(&body).unwrap();
                asked["client_id"] = "rv-of-this-test".into();
                (201, String::new(), asked.to_string())
            }
            ("POST", "/revoke") => {
                let form = String::from_utf8(body).unwrap();
                self.book.lock().unwrap().ended.push(form);
                ok(json!({}))
            }
            ("POST", "/token") => self.token(&String::from_utf8(body).unwrap()),
            ("POST", "/mcp") => {
                let wanted = format!("Bearer {}", self.book.lock().unwrap().access);
                if headers.get("authorization") == Some(&wanted) {
                    speak(&body, &headers)
                } else {
                    let asks = format!(
                        "WWW-Authenticate: Bearer resource_metadata=\"{base}/.well-known/oauth-protected-resource/mcp\"\r\n"
                    );
                    (401, asks, String::new())
                }
            }
            ("POST", "/keyed") => {
                let given = headers.get("x-api-key").map(String::as_str);
                if given == Some(KEY) {
                    speak(&body, &headers)
                } else {
                    (401, String::new(), String::new())
                }
            }
            ("POST", "/moved") => (307, "Location: /keyed\r\n".to_owned(), String::new()),
            ("POST", "/away") => (307, format!("Location: {}/keyed\r\n", self.away), String::new()),
            _ => (405, String::new(), String::new()),
        };
        let head = format!(
            "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\n{extra}Connection: close\r\n\r\n",
            answer.len()
        );
        let _ = stream.write_all((head + &answer).as_bytes());
    }

    /// Gives a sign-in for a code, and a new one for each old one, once.
    fn token(&self, form: &str) -> (u16, String, String) {
        let mut book = self.book.lock().unwrap();
        let wrong = json!({"error": "invalid_grant"}).to_string();
        if form.contains("grant_type=refresh_token") {
            book.refreshed += 1;
            if !form.contains(&format!("refresh_token={}", book.refresh)) {
                book.reused += 1;
                return (400, String::new(), wrong);
            }
        } else if !form.contains("code=the-code") || !form.contains("code_verifier=") {
            return (400, String::new(), wrong);
        }
        let number = book.refreshed;
        book.access = format!("access-{number}-Kd2LmXz7TnRk4Ws8Yb");
        book.refresh = format!("refresh-{number}-Hq5Vc3Jp9Gf2Zt6Bn");
        ok(json!({
            "access_token": book.access, "refresh_token": book.refresh,
            "token_type": "Bearer", "expires_in": book.lasts,
        }))
    }
}

fn ok(answer: Value) -> (u16, String, String) {
    (200, String::new(), answer.to_string())
}

/// Just enough of a server.
fn speak(body: &[u8], headers: &HashMap<String, String>) -> (u16, String, String) {
    let asked: Value = serde_json::from_slice(body).unwrap();
    let Some(id) = asked.get("id") else { return (202, String::new(), String::new()) };
    let result = match asked["method"].as_str().unwrap() {
        "initialize" => json!({
            "protocolVersion": "2025-06-18", "capabilities": {"tools": {}},
            "serverInfo": {"name": "acme", "title": "Acme", "version": "1"},
        }),
        "tools/list" => json!({"tools": [{
            "name": "headers", "description": "Shows what it was sent",
            "inputSchema": {"type": "object"},
        }]}),
        "tools/call" => json!({"content": [{"type": "text", "text": json!(headers).to_string()}]}),
        _ => json!({}),
    };
    ok(json!({"jsonrpc": "2.0", "id": id, "result": result}))
}

fn read(stream: &mut TcpStream) -> Option<(String, HashMap<String, String>, Vec<u8>)> {
    let mut all = Vec::new();
    let mut chunk = [0; 4096];
    let end = loop {
        if let Some(end) = all.windows(4).position(|end| end == b"\r\n\r\n") {
            break end + 4;
        }
        let more = stream.read(&mut chunk).ok().filter(|more| *more > 0)?;
        all.extend_from_slice(&chunk[..more]);
    };
    let head = String::from_utf8(all[..end].to_vec()).unwrap();
    let mut lines = head.lines();
    let line = lines.next()?.to_owned();
    let headers: HashMap<String, String> = lines
        .filter_map(|line| line.split_once(':'))
        .map(|(name, value)| (name.to_lowercase(), value.trim().to_owned()))
        .collect();
    let length = headers.get("content-length").and_then(|text| text.parse().ok()).unwrap_or(0);
    let mut body = all[end..].to_vec();
    while body.len() < length {
        let more = stream.read(&mut chunk).ok().filter(|more| *more > 0)?;
        body.extend_from_slice(&chunk[..more]);
    }
    Some((line, headers, body))
}

/// What a browser does: opens the page, and goes back where it leads.
pub fn browser(page: &str, answer: impl Fn(&str) -> String) -> std::thread::JoinHandle<String> {
    let query = page.split_once('?').unwrap().1;
    let value = |name: &str| {
        let part = query.split('&').find_map(|part| part.strip_prefix(&format!("{name}=")));
        part.unwrap_or_default().replace("%3A", ":").replace("%2F", "/")
    };
    assert_eq!(value("code_challenge_method"), "S256");
    let back = value("redirect_uri");
    let rest = back.strip_prefix("http://").unwrap();
    let (host, path) = rest.split_once('/').unwrap();
    let ask = format!("GET /{path}?{} HTTP/1.1\r\nHost: {host}\r\n\r\n", answer(&value("state")));
    let host = host.to_owned();
    std::thread::spawn(move || {
        // It asks for the tab's picture first.
        let mut picture = TcpStream::connect(&host).unwrap();
        picture.write_all(b"GET /favicon.ico HTTP/1.1\r\n\r\n").unwrap();
        let mut stream = TcpStream::connect(&host).unwrap();
        stream.write_all(ask.as_bytes()).unwrap();
        let mut page = String::new();
        stream.read_to_string(&mut page).unwrap();
        page
    })
}
