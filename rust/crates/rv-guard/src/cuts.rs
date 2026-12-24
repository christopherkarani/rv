//! When a matched pack rule still lets the command run.
//!
//! Every case is one line of the stop-list decision and one [`Cut`]. The
//! Swift rv's `Sources/RVService/LeanStops.swift` is the reference and its
//! tests are the acceptance list (LANES.md, lane A).

use rv_core::verdict::Cut;
use rv_core::{Hit, ToolCall};
use rv_shell::Run;

use crate::Around;

/// Disk commands that change nothing a person would miss.
const HARMLESS_DISK: [&str; 11] = [
    "umount-force",
    "losetup-device",
    "mdadm-stop",
    "btrfs-balance",
    "btrfs-device-add",
    "btrfs-filesystem-resize",
    "dmsetup-create",
    "dmsetup-load",
    "dmsetup-clear",
    "nbd-client-connect",
    "nbd-client-disconnect",
];

/// Why this hit does not stop, or `None` when it does.
///
/// `run` is the command that matched. It is `None` for a rule that spans
/// several commands and for text that did not parse: there only the cuts that
/// drop a rule altogether apply, because nothing says what the command names.
pub(crate) fn cut(hit: &Hit, run: Option<&Run>, _call: &ToolCall, _around: &Around) -> Option<Cut> {
    match (hit.rule.pack(), hit.rule.rule()) {
        ("system.disk", rule) if HARMLESS_DISK.contains(&rule) => Some(Cut::HarmlessDisk),
        ("core.filesystem", "redirect-truncate-dynamic-path") => Some(Cut::UnknownTarget),
        // Lane A: the cuts that depend on what the command names.
        _ => run.and(None),
    }
}
