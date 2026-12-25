//! The browser that a box has for itself.
//!
//! Chromium runs in the box, on its own screen, so an agent that builds a web
//! page never needs the browser of this computer. A small service in the box
//! steers it (`service/`, in Python, which every box has). rv starts that
//! service as the box's `root` and is the only one who can talk to it: over
//! its input and output, where no program in the box can listen.
//!
//! An agent opens, reads and clicks. It cannot read cookies or storage, and
//! runs scripts only on pages of the box itself. So a person can sign the
//! browser in to a website, and the agent uses the site without ever having
//! the login.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::panic, clippy::indexing_slicing))]

mod lines;
mod logins;
mod service;
mod site;
mod watcher;
mod window;

pub use logins::Logins;
pub use service::{Browser, Running, SOCKET, program, tools};
pub use site::Site;
pub use watcher::{Said, Watcher};
pub use window::{Event, Window};

/// Where the browser's files are inside a box.
pub const MOUNT: &str = "/opt/rv/browser";

/// Where every program in a box finds a Chrome: the same Chromium, with no
/// window and none of the sign-ins.
pub const CHROME: &str = "/opt/google/chrome/chrome";

/// The longest line rv takes from the service: a picture of a large page.
const LONGEST: usize = 32 * 1024 * 1024;
