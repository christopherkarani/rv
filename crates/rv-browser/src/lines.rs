//! Lines of JSON over a socket, both ways, without one side holding up the
//! other.

use std::io::{self, BufRead, Read as _, Write as _};
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::sync::mpsc::{SyncSender, sync_channel};
use std::thread;

/// How many lines may wait for one listener. The service sends no new picture
/// before the last ones were seen, so more than this is somebody who stopped
/// reading.
const WAITING: usize = 256;

/// Somebody who hears lines. A thread of its own writes to them.
#[derive(Debug)]
pub(crate) struct Listener {
    lines: SyncSender<Arc<[u8]>>,
    stream: UnixStream,
}

impl Listener {
    pub(crate) fn new(stream: &UnixStream) -> io::Result<Self> {
        let (lines, waiting) = sync_channel::<Arc<[u8]>>(WAITING);
        let mut to = stream.try_clone()?;
        thread::Builder::new().name("rv-browser-out".to_owned()).spawn(move || {
            for line in waiting {
                if to.write_all(&line).is_err() {
                    break;
                }
            }
            // What was written is still read; then the other side sees the end.
            let _ = to.shutdown(Shutdown::Write);
        })?;
        Ok(Self { lines, stream: stream.try_clone()? })
    }

    /// Passes a line on, which ends with a newline. One who does not read
    /// loses the connection.
    pub(crate) fn tell(&self, line: &Arc<[u8]>) {
        if self.lines.try_send(Arc::clone(line)).is_err() {
            let _ = self.stream.shutdown(Shutdown::Both);
        }
    }
}

/// The next line with its newline, or `None` at the end. A line that never
/// ends is the end.
pub(crate) fn next(from: &mut impl BufRead, most: usize) -> Option<Vec<u8>> {
    let mut line = Vec::new();
    let limit = u64::try_from(most).unwrap_or(u64::MAX);
    from.by_ref().take(limit).read_until(b'\n', &mut line).ok()?;
    (line.last() == Some(&b'\n')).then_some(line)
}

/// One line for a value.
pub(crate) fn line(value: &serde_json::Value) -> Vec<u8> {
    let mut line = value.to_string().into_bytes();
    line.push(b'\n');
    line
}

#[cfg(test)]
mod tests {
    use std::io::BufReader;

    use super::*;

    #[test]
    fn a_line_without_an_end_is_not_a_line() {
        let mut from = BufReader::new(&b"one\ntwo"[..]);
        assert_eq!(next(&mut from, 100).unwrap(), b"one\n");
        assert_eq!(next(&mut from, 100), None);
        let mut long = BufReader::new(&b"0123456789\n"[..]);
        assert_eq!(next(&mut long, 5), None);
    }

    #[test]
    fn who_stops_reading_is_let_go() {
        let (mine, theirs) = UnixStream::pair().unwrap();
        let listener = Listener::new(&mine).unwrap();
        let line: Arc<[u8]> = vec![b'x'; 1024 * 1024].into();
        // Would wait forever if this thread wrote to them itself.
        for _ in 0..=2 * WAITING {
            listener.tell(&line);
        }
        let mut heard = Vec::new();
        let _ = io::Read::read_to_end(&mut &theirs, &mut heard);
        assert!(heard.len() < WAITING * line.len());
    }
}
