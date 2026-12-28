//! The person's terminal, before an agent draws in it and after.

use std::io::{IsTerminal as _, Write as _};
use std::os::fd::{AsFd as _, OwnedFd};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use rustix::termios::{
    LocalModes, OptionalActions, QueueSelector, SpecialCodeIndex, Termios, tcflush, tcgetattr,
    tcgetpgrp, tcsetattr,
};
use tokio::signal::unix::{SignalKind, signal};

/// What an agent may have switched on, switched off again: the mouse, focus,
/// marks around pasted text, held-back drawing, keys sent in long form, the
/// second screen, colours, a hidden cursor and its shape.
const AS_BEFORE: &[u8] = b"\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l\x1b[?1015l\
    \x1b[?1004l\x1b[?2004l\x1b[?2026l\x1b[<9u\x1b[>4;0m\x1b[?1047l\x1b[?1l\x1b>\x1b[?7h\
    \x1b[0m\x1b[?25h\x1b[0 q";

/// What a terminal takes for "no key does this".
const NO_KEY: u8 = if cfg!(target_os = "macos") { 0xff } else { 0 };

const HIDE_CURSOR: &[u8] = b"\x1b[?25l";
const SHOW_CURSOR: &[u8] = b"\x1b[?25h";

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

    /// What is typed does not show while rv draws, and neither does the
    /// cursor. The agent gets it later.
    pub fn hide_typing(&self) {
        let mut modes = self.modes.clone();
        // Typing that is hidden but still comes line by line looks like a
        // password to some terminals, which then show a lock.
        modes.local_modes -= LocalModes::ECHO | LocalModes::ICANON;
        modes.special_codes[SpecialCodeIndex::VMIN] = 1;
        modes.special_codes[SpecialCodeIndex::VTIME] = 0;
        // Ctrl-Z would leave the shell without a cursor.
        modes.special_codes[SpecialCodeIndex::VSUSP] = NO_KEY;
        let _ = tcsetattr(&self.device, OptionalActions::Now, &modes);
        self.write(HIDE_CURSOR);
    }

    /// Undoes [`Self::hide_typing`].
    pub fn show_typing(&self) {
        self.show_cursor();
        let _ = tcsetattr(&self.device, OptionalActions::Now, &self.modes);
    }

    /// The part of [`Self::show_typing`] for a program that has set the
    /// terminal up for itself already.
    pub fn show_cursor(&self) {
        self.write(SHOW_CURSOR);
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
        self.write(AS_BEFORE);
    }

    fn write(&self, bytes: &[u8]) {
        if let Ok(device) = self.device.try_clone() {
            let _ = std::fs::File::from(device).write_all(bytes);
        }
    }

    /// Whether rv is the program in front, and not one behind a shell.
    fn is_ours(&self) -> bool {
        tcgetpgrp(&self.device).is_ok_and(|owner| owner == rustix::process::getpgrp())
    }
}

/// The terminal of a [`Quiet`], for whoever has to give it back.
static QUIET: Mutex<Option<Terminal>> = Mutex::new(None);
/// Somebody else takes care of Ctrl-C.
static IS_HEARD: AtomicBool = AtomicBool::new(false);

/// No cursor and no typing on the screen for as long as rv works there. It
/// comes back however rv ends: with this, or by Ctrl-C.
#[derive(Debug)]
pub struct Quiet(());

impl Quiet {
    /// `None` when there is no terminal, when it is another program's, and
    /// when it is quiet already.
    #[must_use]
    pub fn begin() -> Option<Self> {
        static LISTENS: std::sync::Once = std::sync::Once::new();
        let is_seen = std::io::stdin().is_terminal() && std::io::stdout().is_terminal();
        let terminal = Terminal::now().filter(|terminal| is_seen && terminal.is_ours())?;
        LISTENS.call_once(give_back_when_ended);
        let mut quiet = QUIET.lock().unwrap_or_else(PoisonError::into_inner);
        if quiet.is_some() {
            return None;
        }
        terminal.hide_typing();
        *quiet = Some(terminal);
        Some(Self(()))
    }

    /// Whether there is one now.
    #[must_use]
    pub fn is_now() -> bool {
        QUIET.lock().unwrap_or_else(PoisonError::into_inner).is_some()
    }
}

impl Drop for Quiet {
    fn drop(&mut self) {
        give_back();
    }
}

fn give_back() {
    if let Some(terminal) = QUIET.lock().unwrap_or_else(PoisonError::into_inner).take() {
        terminal.show_typing();
    }
}

/// Ctrl-C and a plain `kill` end rv as before, but not without a cursor.
fn give_back_when_ended() {
    const BY_A_SIGNAL: i32 = 128;
    on_a_thread(async {
        let kinds = (SignalKind::interrupt(), SignalKind::terminate());
        let (Ok(mut interrupts), Ok(mut ends)) = (signal(kinds.0), signal(kinds.1)) else {
            return;
        };
        loop {
            let ended_by = tokio::select! {
                _ = interrupts.recv() => kinds.0,
                _ = ends.recv() => kinds.1,
            };
            if ended_by == kinds.0 && IS_HEARD.load(Ordering::Relaxed) {
                continue;
            }
            give_back();
            std::process::exit(BY_A_SIGNAL + ended_by.as_raw_value());
        }
    });
}

fn on_a_thread(work: impl Future<Output = ()> + Send + 'static) {
    std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_io().build();
        if let Ok(runtime) = runtime {
            runtime.block_on(work);
        }
    });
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
        IS_HEARD.store(true, Ordering::Relaxed);
        on_a_thread(async move {
            let Ok(mut interrupts) = signal(SignalKind::interrupt()) else { return };
            while interrupts.recv().await.is_some() {
                sets.0.store(true, Ordering::Relaxed);
            }
        });
        typed
    }

    /// Whether it was typed since the start.
    #[must_use]
    pub fn is_typed(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}
