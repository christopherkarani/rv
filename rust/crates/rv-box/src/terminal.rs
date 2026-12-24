//! The person's terminal, before an agent draws in it and after.

use std::io::{IsTerminal as _, Write as _};
use std::os::fd::{AsFd as _, OwnedFd};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use rustix::termios::{
    LocalModes, OptionalActions, QueueSelector, Termios, tcflush, tcgetattr, tcsetattr,
};
use tokio::signal::unix::{SignalKind, signal};

/// What an agent may have switched on, switched off again: the mouse, focus,
/// marks around pasted text, held-back drawing, keys sent in long form, the
/// second screen, colours, a hidden cursor and its shape.
const AS_BEFORE: &[u8] = b"\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l\x1b[?1015l\
    \x1b[?1004l\x1b[?2004l\x1b[?2026l\x1b[<9u\x1b[>4;0m\x1b[?1047l\x1b[?1l\x1b>\x1b[?7h\
    \x1b[0m\x1b[?25h\x1b[0 q";

/// How long a terminal may take to answer what an agent asked it last. What
/// comes later would show up as typed text.
const LAST_ANSWERS: Duration = Duration::from_millis(120);

/// The terminal as it was.
#[derive(Debug)]
pub struct Terminal {
    device: OwnedFd,
    modes: Termios,
}

impl Terminal {
    /// The one rv was started in, if there is one.
    #[must_use]
    pub fn now() -> Option<Self> {
        let (stderr, stdin) = (std::io::stderr(), std::io::stdin());
        let device = if stderr.is_terminal() {
            stderr.as_fd().try_clone_to_owned()
        } else if stdin.is_terminal() {
            stdin.as_fd().try_clone_to_owned()
        } else {
            return None;
        };
        let device = device.ok()?;
        let modes = tcgetattr(&device).ok()?;
        Some(Self { device, modes })
    }

    /// What is typed does not show while rv draws. The agent gets it later.
    pub fn hide_typing(&self) {
        let mut modes = self.modes.clone();
        modes.local_modes -= LocalModes::ECHO;
        let _ = tcsetattr(&self.device, OptionalActions::Now, &modes);
    }

    /// Undoes [`Self::hide_typing`].
    pub fn show_typing(&self) {
        let _ = tcsetattr(&self.device, OptionalActions::Now, &self.modes);
    }

    /// Takes back whatever an agent did to it. A window that is gone does not
    /// mind.
    pub fn restore(&self) {
        self.reset_drawing();
        std::thread::sleep(LAST_ANSWERS);
        let _ = tcflush(&self.device, QueueSelector::IFlush);
        self.show_typing();
    }

    /// The part of [`Self::restore`] that can be done when a shell is using
    /// the terminal already.
    pub fn reset_drawing(&self) {
        if let Ok(device) = self.device.try_clone() {
            let _ = std::fs::File::from(device).write_all(AS_BEFORE);
        }
    }
}

/// Whether Ctrl-C was typed. From the first call on it no longer ends rv,
/// which has something to say first.
#[derive(Debug, Clone, Default)]
pub struct Interrupt(Arc<AtomicBool>);

impl Interrupt {
    /// Starts to listen. When that is not possible, Ctrl-C ends rv as ever.
    #[must_use]
    pub fn listen() -> Self {
        let typed = Self::default();
        let sets = typed.clone();
        std::thread::spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_io().build();
            let Ok(runtime) = runtime else { return };
            runtime.block_on(async {
                let Ok(mut interrupts) = signal(SignalKind::interrupt()) else { return };
                while interrupts.recv().await.is_some() {
                    sets.0.store(true, Ordering::Relaxed);
                }
            });
        });
        typed
    }

    /// Whether it was typed since the start.
    #[must_use]
    pub fn is_typed(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}
