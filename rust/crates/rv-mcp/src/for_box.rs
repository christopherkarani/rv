//! The servers of this computer, for the agents in one box.
//!
//! Inside a box, `rv mcp serve <app>` is only a pipe to a name that leads to
//! rv outside. There, in the process of `rv claude`, each app of the box gets
//! the same gateway as one outside. So the keys, the sign-ins and the
//! servers' programs stay out of the box.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use rv_core::{App, Paths, Result};
use rv_keys::proxy::{Room, Visitor};
use tokio::runtime::Runtime;
use tokio::sync::{Semaphore, watch};

use crate::view::{At, Boxed, View};
use crate::{Around, Servers, gateway};

/// Where a box finds rv's servers. Nobody can have such a name on the
/// internet.
pub const ROOM: &str = "servers.rv.internal";

/// The most apps of one box that rv answers at the same time. Each may start
/// every server's program.
const MOST: u32 = 24;

/// How long the last servers may take to end.
const TO_END: Duration = Duration::from_secs(10);

/// Which servers the boxes of a project have, by name.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Sorted {
    /// Those an agent in a box gets.
    pub inside: Vec<String>,
    /// Those that are on, and would let it use this computer.
    pub outside: Vec<String>,
}

impl Sorted {
    /// Reads it from the disk. The browser of the box is not among them.
    #[must_use]
    pub fn read(app: App, project: &Path, has_browser: bool, servers: &Servers) -> Self {
        let on = |boxed| {
            let all = View::read(app, boxed, servers).servers.into_iter();
            all.filter(|server| !matches!(server.at, At::Browser)).map(|server| server.name)
        };
        let boxed = Boxed { project, browser: has_browser.then_some("") };
        let inside: Vec<String> = on(Some(boxed)).collect();
        let outside = on(None).filter(|name| !inside.contains(name)).collect();
        Self { inside, outside }
    }
}

/// Answers the apps of one box. Dropping it ends their servers, and waits for
/// that.
#[derive(Debug)]
pub struct ForBox {
    runtime: Option<Runtime>,
    stop: watch::Sender<bool>,
    places: Arc<Semaphore>,
}

impl ForBox {
    /// Starts answering, for the box of one project. The room is for
    /// [`Proxy::start_for_box`](rv_keys::proxy::Proxy::start_for_box), under
    /// the name [`ROOM`].
    ///
    /// # Errors
    ///
    /// When rv cannot start.
    pub fn start(app: App, project: &Path, paths: &Paths, around: Around) -> Result<(Self, Room)> {
        let runtime = crate::runtime()?;
        let (stop, stopped) = watch::channel(false);
        let places = Arc::new(Semaphore::new(usize::try_from(MOST).unwrap_or(1)));
        let (handle, free) = (runtime.handle().clone(), Arc::clone(&places));
        let (project, paths): (PathBuf, Paths) = (project.to_owned(), paths.clone());
        let room: Room = Arc::new(move |visitor: Visitor| {
            // One too many is turned away: the box sees a closed connection.
            let Ok(place) = Arc::clone(&free).try_acquire_owned() else { return };
            let (project, paths, around) = (project.clone(), paths.clone(), around.clone());
            let mut stopped = stopped.clone();
            handle.spawn(async move {
                let stop = async move {
                    let _ = stopped.wait_for(|is_over| *is_over).await;
                };
                let over = tokio::io::split(visitor);
                gateway::answer(app, Some(&project), &paths, around, over, stop).await;
                drop(place);
            });
        });
        Ok((Self { runtime: Some(runtime), stop, places }, room))
    }
}

impl Drop for ForBox {
    fn drop(&mut self) {
        let _ = self.stop.send(true);
        let Some(runtime) = self.runtime.take() else { return };
        // When all places are free again, every program has ended.
        runtime.block_on(async {
            let _ = tokio::time::timeout(TO_END, self.places.acquire_many(MOST)).await;
        });
        runtime.shutdown_background();
    }
}
