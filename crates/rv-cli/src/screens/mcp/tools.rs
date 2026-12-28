//! What a server can do, sorted by what matters: does it change something?

use std::process::ExitCode;

use rv_core::Result;
use rv_mcp::offer::{self, Tool};

use super::{Desk, title};
use crate::look::{self, Tone, bold, grey, pad, paint, plain, view};

/// What a tool does, as its server says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Does {
    Reads,
    Changes,
    /// The server says nothing about it.
    Unsaid,
}

fn does(tool: &Tool) -> Does {
    let said = tool.annotations.as_ref();
    match said.and_then(|said| said.read_only_hint) {
        Some(true) => Does::Reads,
        Some(false) => Does::Changes,
        None if said.and_then(|said| said.destructive_hint) == Some(true) => Does::Changes,
        None => Does::Unsaid,
    }
}

/// For a program: what the server says, or nothing.
pub(super) fn only_reads(tool: &Tool) -> Option<bool> {
    match does(tool) {
        Does::Reads => Some(true),
        Does::Changes => Some(false),
        Does::Unsaid => None,
    }
}

/// Whether its name says that something is gone afterwards.
fn deletes(tool: &Tool) -> bool {
    const WORDS: [&str; 6] = ["delete", "remove", "destroy", "drop", "purge", "erase"];
    let name = in_words(tool).to_lowercase();
    name.split(' ').any(|word| WORDS.contains(&word))
}

/// `take screenshot` for `take_screenshot`.
fn in_words(tool: &Tool) -> String {
    name_in_words(&tool.name)
}

pub(super) fn name_in_words(name: &str) -> String {
    plain(name).replace(['_', '-'], " ")
}

/// `25 tools`, and `16 only read · 9 change things`.
pub(super) fn sum(tools: &[Tool]) -> (String, String) {
    let count = |what: Does| tools.iter().filter(|tool| does(tool) == what).count();
    let (reads, changes, unsaid) = (count(Does::Reads), count(Does::Changes), count(Does::Unsaid));
    let what = match (reads, changes, unsaid) {
        (0, 0, 0) => String::new(),
        (0, 0, _) => "it doesn't say which of them change things".to_owned(),
        (_, 0, 0) => "they only read".to_owned(),
        _ => {
            let some = |count: usize, words: &str| (count > 0).then(|| format!("{count} {words}"));
            let changes =
                some(changes, if changes == 1 { "changes things" } else { "change things" });
            let reads = some(reads, if reads == 1 { "only reads" } else { "only read" });
            let unsaid = some(unsaid, if unsaid == 1 { "doesn't say" } else { "don't say" });
            [reads, changes, unsaid].into_iter().flatten().collect::<Vec<_>>().join(" · ")
        }
    };
    (look::count(tools.len(), "tool", "tools"), what)
}

/// The names one behind the other. None of them is broken in two.
fn say_names(start: &str, tools: &[&Tool]) {
    // Words are joined by what no name has once it is in words.
    let names: Vec<String> = tools.iter().map(|tool| in_words(tool).replace(' ', "_")).collect();
    for line in look::wrapped(&format!("{start}{}", names.join(" · ")), 4) {
        look::point(&format!("  {}", grey(&line.replace('_', " "))));
    }
}

/// `rv mcp linear tools`.
pub(super) fn one(desk: &Desk<'_>, name: &str) -> Result<ExitCode> {
    let Some(server) = super::page::meant(desk, name)? else { return Ok(super::page::not_there()) };
    if crate::person::is_here() {
        open(desk, &server);
        return super::list::show(desk, Some(server));
    }
    print(desk, &server, true);
    desk.next("More about it", &format!("rv mcp {}", server.name));
    Ok(ExitCode::SUCCESS)
}

/// Shows them in the place of the window until the person goes back.
pub(super) fn open(desk: &Desk<'_>, server: &rv_mcp::Server) {
    view(|| print(desk, server, false), "esc back", &[]);
}

/// `is_whole` is for a program, which has room for all of it.
fn print(desk: &Desk<'_>, server: &rv_mcp::Server, is_whole: bool) {
    const SHOWN: usize = 12;
    let catalog = offer::load(&desk.paths.servers(), &server.name).ok().flatten();
    let tools = catalog.map(|catalog| catalog.tools()).unwrap_or_default();
    let (count, _) = sum(&tools);
    look::header(&format!("mcp {} tools", server.name), &count);
    if tools.is_empty() {
        look::detail("It has no tools.");
        return;
    }
    let of = |what: Does| tools.iter().filter(|tool| does(tool) == what).collect::<Vec<_>>();
    let (mut changes, reads, unsaid) = (of(Does::Changes), of(Does::Reads), of(Does::Unsaid));
    // What cannot be taken back must not be among the ones left out.
    changes.sort_by_key(|tool| !deletes(tool));
    let group = |head: &str, note: &str, tools: &[&Tool]| {
        if tools.is_empty() {
            return;
        }
        look::point(&format!("{}  {}", bold(head), grey(note)));
        let most = if is_whole { usize::MAX } else { SHOWN };
        let shown = if tools.len() == most.saturating_add(1) { most + 1 } else { most };
        let (now, later) = tools.split_at(tools.len().min(shown));
        let wide = now.iter().map(|tool| look::width(&in_words(tool))).max().unwrap_or(0);
        for tool in now {
            let wide = wide.min(36) + 2;
            look::point(&format!("  {}{}", pad(&in_words(tool), wide), what(tool, wide + 4)));
        }
        if !later.is_empty() {
            say_names(&format!("{} more: ", later.len()), later);
        }
    };
    let title = title(server);
    group("Change things", &format!("{}, as {title} says", changes.len()), &changes);
    if !changes.is_empty() && !reads.is_empty() {
        look::blank();
    }
    if !reads.is_empty() {
        look::point(&format!("{}  {}", bold("Only read"), grey(&reads.len().to_string())));
        say_names("", &reads);
    }
    if !unsaid.is_empty() && unsaid.len() < tools.len() {
        look::blank();
    }
    group("Not said", &format!("{title} doesn't say whether these change things"), &unsaid);
}

/// The first sentence of what a server says about a tool, in the one line that
/// is left behind `before` columns.
fn what(tool: &Tool, before: usize) -> String {
    if deletes(tool) && does(tool) != Does::Reads {
        return paint(Tone::Amber, "deletes");
    }
    let words = plain(tool.description.as_deref().unwrap_or_default());
    let words = words.split_whitespace().collect::<Vec<_>>().join(" ");
    let first = words.split_once(". ").map_or(words.as_str(), |(first, _)| first);
    let lines = look::wrapped(first.trim_end_matches('.'), before);
    let more = if lines.len() > 1 { "…" } else { "" };
    grey(&format!("{}{more}", look::lower(lines.first().map_or("", String::as_str))))
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use serde_json::json;

    use super::*;

    fn tool(name: &str, reads: Option<bool>) -> Tool {
        let hints = reads.map(|reads| json!({"readOnlyHint": reads}));
        serde_json::from_value(json!({
            "name": name, "inputSchema": {"type": "object"}, "annotations": hints,
        }))
        .unwrap()
    }

    #[test]
    fn a_server_says_what_its_tools_do() {
        let (get, save) = (tool("get_issue", Some(true)), tool("save_issue", Some(false)));
        let (ask, delete) = (tool("ask", None), tool("delete-comment", Some(false)));
        let says = |tools: &[&Tool]| sum(&tools.iter().copied().cloned().collect::<Vec<_>>());
        assert_eq!(says(&[&get, &get, &save]).1, "2 only read · 1 changes things");
        assert_eq!(says(&[&ask]).1, "it doesn't say which of them change things");
        assert_eq!(says(&[&get]), ("1 tool".into(), "they only read".into()));
        assert_eq!(says(&[&get, &save, &ask]).1, "1 only reads · 1 changes things · 1 doesn't say");
        assert!(deletes(&delete) && !deletes(&save) && !deletes(&tool("undeleted", None)));
        assert_eq!(in_words(&delete), "delete comment");
    }
}
