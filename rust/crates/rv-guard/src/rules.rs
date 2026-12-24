//! Rules that need more than a pattern.
//!
//! Each file here is one subject. A rule is a function from a command to the
//! hits it finds; it never decides "allow", it only stays silent.

pub mod agent_settings;
pub(crate) mod downloads;
pub mod git;
pub mod homes;
pub mod key_files;
pub mod rv_itself;

use std::path::Path;

use rv_core::ToolCall;
use rv_shell::Run;

use crate::packs::{self, Text};
use crate::{Around, judge::Found};

/// Every rule for one shell command, in the order they are asked.
pub(crate) fn on_run(run: &Run, call: &ToolCall, around: &Around) -> Vec<Found> {
    let seen = rv_itself::touch::look(run, call, around);
    // The first stop is the one a person reads. rv's folder is in the home
    // folder, and `rm -rf ~` is about more than rv.
    let (mut found, homes): (Vec<Found>, Vec<Found>) = homes::on_run(run, call, around)
        .into_iter()
        .partition(|one| one.hit.rule.as_str() == homes::DELETES_HOME);
    found.extend(rv_itself::on_run(run, &seen, around));
    found.extend(key_files::on_run(&seen, call, around));
    found.extend(agent_settings::on_run(run, &seen, call, around));
    found.extend(git::on_run(run, call, around));
    found.extend(homes);
    found
}

/// The rules about how commands hang together.
pub(crate) fn on_runs(runs: &[Run]) -> Vec<Found> {
    downloads::on_runs(runs)
}

/// Rules for a file the agent reads with its own tool.
pub(crate) fn on_read(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    key_files::on_read(path, call, around)
}

/// Rules for a file the agent writes with its own tool.
pub(crate) fn on_write(path: &Path, call: &ToolCall, around: &Around) -> Vec<Found> {
    let mut found = rv_itself::on_write(path, call, around);
    found.extend(key_files::on_write(path, call, around));
    found.extend(agent_settings::on_write(path, call, around));
    found.extend(homes::on_write(path, call, around));
    found
}

/// The one rule about the text as written: `:(){ :|:& };:` is a shape, not a
/// command, and reading it piece by piece loses the shape.
pub(crate) fn on_text(text: &str) -> Vec<Found> {
    if !text.contains('(') {
        return Vec::new();
    }
    packs::rule("core.filesystem", "fork-bomb")
        .filter(|(_, rule)| rule.pattern().matches(&Text::new(text)).unwrap_or(true))
        .map(|(pack, rule)| Found::pack(pack, rule, text))
        .into_iter()
        .collect()
}
