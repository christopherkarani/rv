//! Web sockets. What the program says passes as it is. What the API says is
//! read message by message and scrubbed, because a value may be cut in two by
//! the frames it travels in.

use std::io;

use hyper::upgrade::OnUpgrade;
use hyper_util::rt::TokioIo;
use tokio::io::{
    AsyncRead, AsyncReadExt as _, AsyncWrite, AsyncWriteExt as _, BufReader, copy, split,
};

use super::Failure;
use crate::scrub::Scrubber;

/// How much is read at once.
const PIECE: usize = 16 * 1024;

/// Passes messages both ways until the API hangs up. Returns how many values
/// were taken out.
pub(super) async fn relay(
    program: OnUpgrade,
    api: OnUpgrade,
    scrubber: Scrubber,
) -> Result<usize, Failure> {
    let (program, api) = tokio::try_join!(program, api)?;
    let (mut from_program, to_program) = split(TokioIo::new(program));
    let (from_api, mut to_api) = split(TokioIo::new(api));
    let up = async {
        let _ = copy(&mut from_program, &mut to_api).await;
        let _ = to_api.shutdown().await;
        std::future::pending::<Result<usize, Failure>>().await
    };
    tokio::select! {
        done = messages(BufReader::new(from_api), to_program, scrubber) => Ok(done?),
        done = up => done,
    }
}

/// The API's messages, scrubbed. A long one goes on in pieces as it comes, so
/// it may arrive in other frames than it left in; that is allowed on the way.
async fn messages(
    mut from: impl AsyncRead + Unpin,
    mut to: impl AsyncWrite + Unpin,
    mut scrubber: Scrubber,
) -> io::Result<usize> {
    // What the next frame of the message says it is: the first names its
    // kind, the others go on.
    let mut kind = GOES_ON;
    loop {
        let mut head = [0_u8; 2];
        if let Err(end) = from.read_exact(&mut head).await {
            let _ = to.shutdown().await;
            return if end.kind() == io::ErrorKind::UnexpectedEof {
                Ok(scrubber.found)
            } else {
                Err(end)
            };
        }
        let [first, second] = head;
        let (last, is) = (first & 0x80 != 0, first & 0x0F);
        // Compressed; masked, which only a program does; or a ping, pong or
        // goodbye longer than those may be.
        if first & 0x70 != 0 || second & 0x80 != 0 || (is >= 8 && second > 125) {
            return Err(io::Error::other("a frame rv cannot read"));
        }
        let mut left = match second {
            126 => u64::from(from.read_u16().await?),
            127 => from.read_u64().await?,
            short => u64::from(short),
        };
        // Ping, pong and goodbye may come in the middle of a message.
        if is >= 8 {
            let mut text = vec![0_u8; usize::from(second)];
            from.read_exact(&mut text).await?;
            let clean = scrubber.whole(&text);
            frame(&mut to, last, is, &clean).await?;
            continue;
        }
        if is != GOES_ON {
            kind = is;
        }
        loop {
            let size = usize::try_from(left).unwrap_or(PIECE).min(PIECE);
            let mut piece = vec![0_u8; size];
            from.read_exact(&mut piece).await?;
            left -= size as u64;
            let ends = last && left == 0;
            let mut clean = scrubber.next(&piece);
            if ends {
                clean.extend(scrubber.finish());
            }
            if ends || !clean.is_empty() {
                frame(&mut to, ends, kind, &clean).await?;
                kind = GOES_ON;
            }
            if left == 0 {
                break;
            }
        }
    }
}

const GOES_ON: u8 = 0;

async fn frame(
    to: &mut (impl AsyncWrite + Unpin),
    last: bool,
    kind: u8,
    text: &[u8],
) -> io::Result<()> {
    let mut frame = Vec::with_capacity(text.len() + 10);
    frame.push(if last { 0x80 } else { 0 } | kind);
    match (u8::try_from(text.len()), u16::try_from(text.len())) {
        (Ok(short @ 0..126), _) => frame.push(short),
        (_, Ok(middle)) => {
            frame.push(126);
            frame.extend(middle.to_be_bytes());
        }
        _ => {
            frame.push(127);
            frame.extend((text.len() as u64).to_be_bytes());
        }
    }
    frame.extend(text);
    to.write_all(&frame).await?;
    to.flush().await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Key, KeyKind, Loan, Site, Value};

    const REAL: &str = "sk_live_51H8abcdefGHIJKLmnop";

    fn loan() -> Loan {
        let key = Key {
            name: "K".into(),
            sites: vec![Site::new("api.example")],
            kind: KeyKind::Sent,
            which: None,
        };
        Loan::new(key, Value::new(REAL.into())).unwrap()
    }

    async fn through(loan: &Loan, frames: &[u8]) -> io::Result<Vec<u8>> {
        let mut out = Vec::new();
        messages(frames, &mut out, Scrubber::new([loan])).await?;
        Ok(out)
    }

    async fn framed(last: bool, kind: u8, text: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        frame(&mut out, last, kind, text).await.unwrap();
        out
    }

    /// Puts frames back together: the text of every message, in order.
    fn read(mut frames: &[u8]) -> String {
        let mut text = Vec::new();
        while let [first, second, rest @ ..] = frames {
            let (length, at) = match second {
                126 => (usize::from(u16::from_be_bytes([rest[0], rest[1]])), 2),
                127 => {
                    (usize::try_from(u64::from_be_bytes(rest[..8].try_into().unwrap())).unwrap(), 8)
                }
                short => (usize::from(*short), 0),
            };
            text.extend(&rest[at..at + length]);
            text.extend(if first & 0x80 == 0 { b"".as_slice() } else { b"|" });
            frames = &rest[at + length..];
        }
        String::from_utf8(text).unwrap()
    }

    #[tokio::test]
    async fn a_value_cut_in_two_by_frames_is_found() {
        let loan = loan();
        for cut in 1..REAL.len() {
            let mut frames =
                framed(false, 1, format!("you sent {}", &REAL[..cut]).as_bytes()).await;
            // A ping in the middle is no part of the message.
            frames.extend(framed(true, 9, b"hi").await);
            frames.extend(framed(true, 0, format!("{} ok", &REAL[cut..]).as_bytes()).await);
            let out = read(&through(&loan, &frames).await.unwrap());
            assert!(!out.contains(REAL), "{out}");
            assert_eq!(out.replace("hi|", ""), format!("you sent {} ok|", loan.stand_in));
        }
    }

    #[tokio::test]
    async fn long_messages_and_goodbyes_are_scrubbed_too() {
        let loan = loan();
        let long = format!("{}{REAL}{}", "x".repeat(PIECE - 9), "y".repeat(70_000));
        let mut frames = framed(true, 2, long.as_bytes()).await;
        frames.extend(framed(true, 8, format!("no {REAL}").as_bytes()).await);
        let out = read(&through(&loan, &frames).await.unwrap());
        assert_eq!(out, format!("{long}|no {REAL}|").replace(REAL, &loan.stand_in));
    }

    #[tokio::test]
    async fn frames_rv_cannot_read_end_the_connection() {
        let loan = loan();
        // Compressed; masked; one that ends too early; and an endless ping.
        for frames in [
            &[0xC1_u8, 1, 0][..],
            &[0x81, 0x81, 0, 0, 0, 0, 0],
            &[0x81, 5, b'a'],
            &[0x89, 126, 0, 200],
        ] {
            assert!(through(&loan, frames).await.is_err(), "{frames:?}");
        }
    }
}
