//! Keeps the guard's promise to answer: on time, and also when it breaks.

use std::sync::mpsc;
use std::time::Duration;

use rv_core::paths::COMMAND_NAME;
use rv_core::{Judgement, ToolCall};

use crate::{Around, judge, judge::unfinished};

/// How long the guard may think. Ordinary commands take a few milliseconds;
/// see the measured table in `rust/ARCHITECTURE.md`.
pub const DEADLINE: Duration = Duration::from_millis(1_500);

/// Stack for the thread that reads the command. The parser recurses; this is
/// address space, not memory, until it is used.
const STACK: usize = 64 * 1024 * 1024;

/// [`judge`], with an answer after `deadline` at the latest.
///
/// A deadline that passes, a panic, and a thread that cannot start all stop
/// the command. The hook process ends right after, which ends the thread.
pub fn judge_in_time(call: &ToolCall, around: &Around, deadline: Duration) -> Judgement {
    let (send, receive) = mpsc::sync_channel(1);
    let (call, around) = (call.clone(), around.clone());
    let worker = std::thread::Builder::new().stack_size(STACK).spawn(move || {
        let _ = send.send(judge(&call, &around));
    });
    if worker.is_err() {
        return unfinished(
            "could not be checked, because this machine is out of memory",
            "try again",
        );
    }
    match receive.recv_timeout(deadline) {
        Ok(judgement) => judgement,
        Err(mpsc::RecvTimeoutError::Timeout) => {
            unfinished("took rv too long to check", "split it into smaller commands")
        }
        Err(mpsc::RecvTimeoutError::Disconnected) => unfinished(
            "made rv fail while checking it",
            &format!("say it another way, and run {COMMAND_NAME} doctor"),
        ),
    }
}
