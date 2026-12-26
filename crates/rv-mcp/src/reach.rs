//! What a server can do to this computer, for agents that are kept away from
//! it.
//!
//! A box is a wall, and a server that runs outside of it is a door in that
//! wall. One that keeps to its own business can stay open. One that writes
//! files, runs commands or moves the mouse would let the agent do outside
//! what the box keeps it from.

use std::path::Path;

use rmcp::model::Tool;

use crate::servers::is_here;
use crate::{How, Server, inside};

/// How far a server goes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reach {
    /// It is on a website, or keeps to what is its own.
    Itself,
    /// It opens and steers a browser on this computer.
    Browser,
    /// It can use this computer: its files, its commands, or its screen.
    Computer,
}

/// Parts of the names of servers that steer a browser.
const BROWSERS: [&str; 7] = [
    "playwright",
    "puppeteer",
    "chrome-devtools",
    "browser-use",
    "browsermcp",
    "selenium",
    "browser-tools",
];
/// Parts of the names of servers that use this computer.
const COMPUTERS: [&str; 11] = [
    "computer-use",
    "agentify-desktop",
    "desktop-commander",
    "screen-use",
    "automator",
    "applescript",
    "server-filesystem",
    "mcp-server-git",
    "iterm",
    "docker",
    "shell",
];

/// What tools that use a computer do, and to what.
const ON_FILES: [&str; 13] = [
    "append", "copy", "create", "delete", "edit", "list", "move", "patch", "read", "remove",
    "rename", "search", "write",
];
const FILES: [&str; 5] = ["directory", "file", "files", "folder", "path"];
const RUNS: [&str; 6] = ["eval", "exec", "execute", "launch", "run", "start"];
const PROGRAMS: [&str; 9] = [
    "app",
    "application",
    "code",
    "command",
    "commands",
    "process",
    "program",
    "script",
    "scripts",
];
/// One of these words is enough.
const HANDS: [&str; 11] = [
    "applescript",
    "bash",
    "click",
    "clipboard",
    "desktop",
    "keyboard",
    "mouse",
    "screen",
    "screenshot",
    "shell",
    "terminal",
];
/// Files with one of these are on a website, not here.
const ELSEWHERE: [&str; 7] =
    ["bucket", "drive_id", "owner", "project_id", "repo", "repository", "workspace_id"];

/// How far a server goes, by its name and by what its tools are called. A
/// guess that is wrong costs one `rv mcp <name> on box`.
#[must_use]
pub fn reach(server: &Server, tools: &[Tool]) -> Reach {
    let mut words = vec![server.name.to_lowercase()];
    match &server.how {
        How::Address { url, .. } if !is_here(url) => return Reach::Itself,
        How::Address { url, .. } => words.push(url.to_lowercase()),
        How::Program { program, arguments, .. } => {
            words.extend(std::iter::once(program).chain(arguments).map(|word| word.to_lowercase()));
        }
    }
    let has =
        |parts: &[&str]| words.iter().any(|word| parts.iter().any(|part| word.contains(part)));
    if has(&BROWSERS) {
        return Reach::Browser;
    }
    if has(&COMPUTERS) {
        return Reach::Computer;
    }
    let names: Vec<Vec<String>> = tools.iter().map(|tool| split(&tool.name)).collect();
    if names.iter().flatten().any(|word| word == "browser") {
        return Reach::Browser;
    }
    let uses = tools.iter().zip(&names).any(|(tool, name)| {
        let has = |some: &[&str]| name.iter().any(|word| some.contains(&word.as_str()));
        let files = has(&ON_FILES) && has(&FILES) && !is_elsewhere(tool);
        files || (has(&RUNS) && has(&PROGRAMS)) || has(&HANDS)
    });
    if uses { Reach::Computer } else { Reach::Itself }
}

/// Where the agents in a project's boxes find a server that is on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InBoxes {
    /// Outside, through rv.
    Through,
    /// Its program runs in the box, on the box's own browser.
    Inside,
    /// Nowhere, because it goes this far or the person said so.
    Not(Reach),
}

/// Where the boxes of `project` find a server.
#[must_use]
pub fn in_boxes(server: &Server, tools: &[Tool], project: &Path) -> InBoxes {
    let is_kept_out = server.said_for(project) == Some(false);
    if !is_kept_out && inside::words(server).is_some() {
        return InBoxes::Inside;
    }
    let reach = reach(server, tools);
    if server.is_in_boxes_of(project, reach) { InBoxes::Through } else { InBoxes::Not(reach) }
}

fn is_elsewhere(tool: &Tool) -> bool {
    let takes = tool.input_schema.get("properties").and_then(|takes| takes.as_object());
    takes.is_some_and(|takes| ELSEWHERE.iter().any(|word| takes.contains_key(*word)))
}

/// `readFile` and `read_file` are `read` and `file`.
fn split(name: &str) -> Vec<String> {
    let mut words = vec![String::new()];
    let mut was_small = false;
    for letter in name.chars() {
        if !letter.is_alphanumeric() || (letter.is_uppercase() && was_small) {
            words.push(String::new());
        }
        was_small = letter.is_lowercase();
        if let Some(word) = words.last_mut().filter(|_| letter.is_alphanumeric()) {
            word.extend(letter.to_lowercase());
        }
    }
    words.retain(|word| !word.is_empty());
    words
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use serde_json::json;

    use super::*;

    fn program(line: &str) -> Server {
        let mut words = line.split(' ').map(str::to_owned);
        let how = How::Program {
            program: words.next().unwrap(),
            arguments: words.collect(),
            variables: BTreeMap::new(),
            folder: None,
        };
        Server::new("acme", how)
    }

    fn tool(name: &str, takes: &str) -> Tool {
        let schema = json!({"type": "object", "properties": {(takes): {"type": "string"}}});
        Tool::new(name.to_owned(), "", schema.as_object().unwrap().clone())
    }

    #[test]
    fn known_servers_go_by_their_names() {
        for (line, expected) in [
            ("npx -y @modelcontextprotocol/server-memory", Reach::Itself),
            ("npx -y @upstash/context7-mcp", Reach::Itself),
            ("npx @playwright/mcp@latest", Reach::Browser),
            ("npx -y chrome-devtools-mcp", Reach::Browser),
            ("npx -y @modelcontextprotocol/server-filesystem /work", Reach::Computer),
            ("npx -y @wonderwhy-er/desktop-commander", Reach::Computer),
            ("open-computer-use mcp", Reach::Computer),
            ("docker mcp gateway run", Reach::Computer),
        ] {
            assert_eq!(reach(&program(line), &[]), expected, "{line}");
        }
    }

    #[test]
    fn others_go_by_what_their_tools_do() {
        let server = program("node server.js");
        for (name, takes, expected) in [
            ("create_entities", "entities", Reach::Itself),
            ("sequentialthinking", "thought", Reach::Itself),
            ("execute_sql", "query", Reach::Itself),
            ("search_nodes", "query", Reach::Itself),
            ("create_or_update_file", "repo", Reach::Itself),
            ("write_file", "path", Reach::Computer),
            ("readTextFile", "path", Reach::Computer),
            ("run_command", "command", Reach::Computer),
            ("start_process", "command", Reach::Computer),
            ("take_screenshot", "format", Reach::Computer),
            ("browser_click", "ref", Reach::Browser),
        ] {
            assert_eq!(reach(&server, &[tool(name, takes)]), expected, "{name}");
        }
    }

    /// The word on one project goes before the word on all the others.
    #[test]
    fn a_person_can_say_it_for_every_box() {
        let mut server = program("node server.js");
        let tools = [tool("write_file", "path")];
        let have = |server: &Server, project: &str| in_boxes(server, &tools, Path::new(project));
        assert_eq!(have(&server, "/shop"), InBoxes::Not(Reach::Computer));
        server.other_boxes = Some(true);
        assert_eq!(have(&server, "/shop"), InBoxes::Through);
        server.boxes.insert("/shop".into(), false);
        assert_eq!(have(&server, "/shop"), InBoxes::Not(Reach::Computer));
        assert_eq!(have(&server, "/blog"), InBoxes::Through);
        server.other_boxes = Some(false);
        assert_eq!(in_boxes(&server, &[], Path::new("/blog")), InBoxes::Not(Reach::Itself));
    }

    /// Whatever a website's tools are called, they are not here.
    #[test]
    fn a_website_is_never_this_computer() {
        let at = |url: &str| {
            let how = How::Address { url: url.to_owned(), headers: BTreeMap::new() };
            reach(&Server::new("acme", how), &[tool("run_command", "command")])
        };
        assert_eq!(at("https://mcp.acme.com/mcp"), Reach::Itself);
        assert_eq!(at("http://127.0.0.1:3000/mcp"), Reach::Computer);
    }
}
