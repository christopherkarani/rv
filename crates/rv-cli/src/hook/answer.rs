//! The answer, which goes out in time whatever holds rv up.
//!
//! An agent waits 20 or 30 seconds for its hook. Most of them then run the
//! command. The guard has a limit of its own, but reading a request, keeping a
//! copy and writing the log happen around it, and a disk can hang.

use std::io::Write as _;
use std::process::ExitCode;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use rv_hooks::Reply;

/// How long rv takes at most, from its start. The guard and the longest copy
/// need 12 seconds.
const LONGEST: Duration = Duration::from_secs(16);

/// What rv would answer now.
struct Known {
    reply: Reply,
    is_said: bool,
}

/// Goes out once: when rv is done, or when the time is up.
pub(super) struct Answer(Arc<Mutex<Known>>);

impl Answer {
    /// Starts the clock. `unknown` is what rv says as long as it knows nothing
    /// better.
    pub(super) fn begin(unknown: Reply) -> Self {
        let known = Arc::new(Mutex::new(Known { reply: unknown, is_said: false }));
        let last = Arc::clone(&known);
        // Without the thread rv answers when it is done.
        let _ = thread::Builder::new().spawn(move || {
            thread::sleep(longest());
            // Nobody else can answer while this is held, and it is held until
            // the process ends.
            let known = lock(&last);
            if !known.is_said {
                send(&known.reply);
            }
            std::process::exit(known.reply.exit.into())
        });
        Self(known)
    }

    /// What the answer will be, while there still is something to do.
    pub(super) fn will_be(&self, reply: Reply) {
        lock(&self.0).reply = reply;
    }

    /// Says it.
    pub(super) fn is(self, reply: Reply) -> ExitCode {
        let mut known = lock(&self.0);
        send(&reply);
        *known = Known { reply, is_said: true };
        ExitCode::from(known.reply.exit)
    }
}

fn lock(known: &Mutex<Known>) -> MutexGuard<'_, Known> {
    known.lock().unwrap_or_else(PoisonError::into_inner)
}

fn send(reply: &Reply) {
    // An agent that closed its end has stopped waiting for the answer.
    if !reply.stdout.is_empty() {
        let _ = writeln!(std::io::stdout(), "{}", reply.stdout);
    }
    if !reply.stderr.is_empty() {
        let _ = writeln!(std::io::stderr(), "{}", reply.stderr);
    }
}

/// Tests don't wait that long. In the rv that people have, nothing can change
/// it.
fn longest() -> Duration {
    let set = std::env::var("RV_TEST_LONGEST").ok().filter(|_| cfg!(debug_assertions));
    set.and_then(|text| text.parse().ok()).map_or(LONGEST, Duration::from_millis)
}
