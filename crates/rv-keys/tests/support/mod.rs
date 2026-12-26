//! A stand-in for a real API: TLS, its own certificate authority, and a
//! habit of repeating the key it was sent.

#![allow(dead_code, reason = "every test file uses a part of this")]

pub mod raw;
pub mod setup;

use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use http_body_util::{BodyExt as _, StreamBody};
use hyper::body::{Bytes, Frame, Incoming};
use hyper::{Request, Response};
use hyper_util::rt::TokioIo;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};

/// The host the API answers as.
pub const HOST: &str = "api.key.test";

pub struct Api {
    pub address: SocketAddr,
    pub root: CertificateDer<'static>,
    /// Every request line and `authorization` header it received.
    pub heard: Arc<Mutex<Vec<String>>>,
}

/// A TLS server's settings for this host, and the root it proves itself with.
pub fn certified(host: &str) -> (Arc<rustls::ServerConfig>, CertificateDer<'static>) {
    let mut params = rcgen::CertificateParams::default();
    params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    let root_key = rcgen::KeyPair::generate().unwrap();
    let root = params.self_signed(&root_key).unwrap().der().clone();
    let issuer = rcgen::Issuer::new(params, root_key);
    let key = rcgen::KeyPair::generate().unwrap();
    let leaf = rcgen::CertificateParams::new(vec![host.to_owned()])
        .unwrap()
        .signed_by(&key, &issuer)
        .unwrap();
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let config = rustls::ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![leaf.der().clone()],
            PrivateKeyDer::try_from(key.serialize_der()).unwrap(),
        )
        .unwrap();
    (Arc::new(config), root)
}

/// Starts the API on a thread of its own. It lives until the test ends.
pub fn api() -> Api {
    let (config, root) = certified(HOST);
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let address = listener.local_addr().unwrap();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let hears = Arc::clone(&heard);
    std::thread::spawn(move || {
        tokio::runtime::Runtime::new().unwrap().block_on(async move {
            let listener = tokio::net::TcpListener::from_std(listener).unwrap();
            let acceptor = tokio_rustls::TlsAcceptor::from(config);
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                stream.set_nodelay(true).unwrap();
                let (acceptor, hears) = (acceptor.clone(), Arc::clone(&hears));
                tokio::spawn(async move {
                    let Ok(stream) = acceptor.accept(stream).await else { return };
                    let service = hyper::service::service_fn(move |request| {
                        answer(request, Arc::clone(&hears))
                    });
                    let _ = hyper::server::conn::http1::Builder::new()
                        .serve_connection(TokioIo::new(stream), service)
                        .await;
                });
            }
        });
    });
    Api { address, root, heard }
}

type Body = http_body_util::combinators::BoxBody<Bytes, hyper::Error>;

async fn answer(
    request: Request<Incoming>,
    heard: Arc<Mutex<Vec<String>>>,
) -> Result<Response<Body>, hyper::Error> {
    let sent = request.headers().get("authorization").map_or("", |v| v.to_str().unwrap());
    let line = format!("{} {} {sent}", request.method(), request.uri());
    heard.lock().unwrap().push(line.clone());
    let path = request.uri().path().to_owned();
    let secret = sent.rsplit(' ').next().unwrap_or("").to_owned();
    let full =
        |text: String| http_body_util::Full::new(Bytes::from(text)).map_err(|n| match n {}).boxed();
    Ok(match path.as_str() {
        // The key back, three bytes at a time, as a stream of its own length.
        "/stream" => {
            let text = format!("data: {secret}\n\ndata: done\n\n");
            let (send, receive) = tokio::sync::mpsc::channel::<Bytes>(1);
            tokio::spawn(async move {
                for chunk in text.into_bytes().chunks(3) {
                    let _ = send.send(Bytes::copy_from_slice(chunk)).await;
                    tokio::time::sleep(Duration::from_millis(1)).await;
                }
            });
            let frames = Frames(receive);
            Response::new(StreamBody::new(frames).boxed())
        }
        "/zipped" => Response::builder()
            .header("content-encoding", "gzip")
            .body(full("not really".to_owned()))
            .unwrap(),
        "/repo.git/info/refs" => Response::builder()
            .header("content-type", "application/x-git-upload-pack-advertisement")
            .body(full(format!(
                "001e# service=git-upload-pack\n0000{}0000",
                packet(&format!("{} refs/heads/main\0\n", "1".repeat(40)))
            )))
            .unwrap(),
        // A redirect or an error page that repeats what it was sent.
        _ => Response::builder().header("x-you-sent", sent).body(full(line)).unwrap(),
    })
}

fn packet(line: &str) -> String {
    format!("{:04x}{line}", line.len() + 4)
}

struct Frames(tokio::sync::mpsc::Receiver<Bytes>);

impl futures_core::Stream for Frames {
    type Item = Result<Frame<Bytes>, hyper::Error>;

    fn poll_next(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        self.0.poll_recv(cx).map(|b| b.map(|b| Ok(Frame::data(b))))
    }
}
