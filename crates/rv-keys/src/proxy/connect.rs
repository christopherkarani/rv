//! Opens connections to the outside.

use std::io;
use std::net::SocketAddr;
use std::time::Duration;

use tokio::net::TcpStream;
use tokio::task::JoinSet;
use tokio::time::timeout;

use super::{Shared, names};

/// How long somebody may take to answer.
pub(super) const PATIENCE: Duration = Duration::from_secs(20);

/// How long one address may take before the next is tried beside it. A
/// network that says it has IPv6 and does not is common.
const HEAD_START: Duration = Duration::from_millis(250);

/// Connects to `host:port`. For a box, only to the internet.
pub(super) async fn connect(wanted: &str, shared: &Shared) -> io::Result<TcpStream> {
    let connecting = async {
        if let Some(elsewhere) = shared.addresses.get(wanted) {
            return TcpStream::connect(elsewhere).await;
        }
        let mut found: Vec<_> = tokio::net::lookup_host(wanted).await?.collect();
        if shared.names.is_some() {
            let all = found.len();
            let is_outside = |ip| names::is_public(ip) && !names::is_ours(ip);
            found.retain(|address| is_outside(address.ip()));
            if found.len() < all && found.is_empty() {
                let why = "a box reaches the internet, not this computer or its network";
                return Err(io::Error::new(io::ErrorKind::PermissionDenied, why));
            }
        }
        first(in_turns(found)).await
    };
    let stream = timeout(PATIENCE, connecting).await??;
    stream.set_nodelay(true)?;
    Ok(stream)
}

/// The two families of addresses, one after the other.
fn in_turns(addresses: Vec<SocketAddr>) -> Vec<SocketAddr> {
    let first_is_new = addresses.first().is_some_and(SocketAddr::is_ipv6);
    let (first, second): (Vec<_>, Vec<_>) =
        addresses.into_iter().partition(|address| address.is_ipv6() == first_is_new);
    let mut second = second.into_iter();
    let mut turns = Vec::new();
    for address in first {
        turns.push(address);
        turns.extend(second.next());
    }
    turns.extend(second);
    turns
}

/// The first of these that answers.
async fn first(addresses: Vec<SocketAddr>) -> io::Result<TcpStream> {
    let mut left = addresses.into_iter();
    let mut tries = JoinSet::new();
    let mut last = io::Error::new(io::ErrorKind::NotFound, "this name has no address");
    loop {
        if let Some(address) = left.next() {
            tries.spawn(TcpStream::connect(address));
        }
        match timeout(HEAD_START, tries.join_next()).await {
            Ok(Some(Ok(Ok(stream)))) => return Ok(stream),
            Ok(Some(Ok(Err(why)))) => last = why,
            Ok(Some(Err(why))) => last = why.into(),
            Ok(None) => return Err(last),
            Err(_) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_families_get_their_turn() {
        let read = |text: &str| text.split(' ').map(|a| a.parse().unwrap()).collect::<Vec<_>>();
        let given = read("[::1]:1 [::2]:1 [::3]:1 1.1.1.1:1 2.2.2.2:1");
        assert_eq!(in_turns(given), read("[::1]:1 1.1.1.1:1 [::2]:1 2.2.2.2:1 [::3]:1"));
        let given = read("1.1.1.1:1 [::1]:1 [::2]:1");
        assert_eq!(in_turns(given), read("1.1.1.1:1 [::1]:1 [::2]:1"));
        assert!(in_turns(Vec::new()).is_empty());
    }

    #[tokio::test]
    async fn a_dead_address_does_not_stop_the_next() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let alive = listener.local_addr().unwrap();
        let dead = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
        assert_eq!(first(vec![dead, alive]).await.unwrap().peer_addr().unwrap(), alive);
        assert!(first(vec![dead]).await.is_err());
        assert!(first(Vec::new()).await.is_err());
    }
}
