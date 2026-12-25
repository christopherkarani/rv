//! What one app gets to see: the tools, prompts and documents of all servers
//! that are on for it, and whose each of them is.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use rmcp::model::{Prompt, Resource, ResourceTemplate, Tool};
use rv_core::App;
use serde_json::{Map, Value, json};

use crate::{Catalog, Server, Servers, inside, names, offer};

/// Apps that put every tool in front of the model get two tools instead of
/// more than this.
const MANY: usize = 40;

/// The most that one server may tell every agent about itself.
const WORDS: usize = 1_500;

/// Finds tools, when there are many.
pub(crate) const FIND: &str = "find_tool";
/// Calls one that was found.
pub(crate) const USE: &str = "use_tool";

/// Where a server is, for one app.
#[derive(Debug, Clone)]
pub(crate) enum At {
    /// On this computer, or at an address.
    Here(Box<Server>),
    /// Its program runs in the app's box, by these words.
    InBox(Vec<String>),
    /// It is the browser of the app's box.
    Browser,
}

/// A server that an app gets.
#[derive(Debug, Clone)]
pub(crate) struct Served {
    pub(crate) name: String,
    pub(crate) at: At,
}

impl Served {
    /// Whether a connection made for one is right for the other.
    pub(crate) fn is_same(&self, now: &Self) -> bool {
        match (&self.at, &now.at) {
            (At::Here(was), At::Here(now)) => {
                was.how == now.how
                    && was.keys == now.keys
                    && was.own == now.own
                    && was.signs_in == now.signs_in
            }
            (At::InBox(was), At::InBox(now)) => was == now,
            (At::Browser, At::Browser) => true,
            _ => false,
        }
    }
}

/// The box that an app is in.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Boxed<'a> {
    pub(crate) project: &'a Path,
    /// What there is to know about its browser, when it has one.
    pub(crate) browser: Option<&'a str>,
}

impl Boxed<'_> {
    /// Where a server is for the agents of this box, if they get it. Of one
    /// that rv knows nothing about, it cannot say what it reaches.
    fn place(self, server: &Server, known: Option<&Catalog>) -> Option<At> {
        let reach = crate::reach(server, &known?.tools());
        if self.browser.is_some()
            && server.boxes.get(self.project) != Some(&false)
            && let Some(words) = inside::words(server)
        {
            return Some(At::InBox(words));
        }
        let is_in = server.is_in_boxes_of(self.project, reach);
        is_in.then(|| At::Here(Box::new(server.clone())))
    }
}

/// Whose a tool or prompt is, and what it is called there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Place {
    pub(crate) server: String,
    pub(crate) name: String,
}

/// What an app sees at one moment.
#[derive(Debug, Default)]
pub(crate) struct View {
    pub(crate) servers: Vec<Served>,
    pub(crate) tools: Vec<Tool>,
    pub(crate) prompts: Vec<Prompt>,
    pub(crate) resources: Vec<Resource>,
    pub(crate) templates: Vec<ResourceTemplate>,
    tool_places: HashMap<String, Place>,
    prompt_places: HashMap<String, Place>,
    documents: HashMap<String, String>,
    about: String,
    is_in_box: bool,
    /// Whether the app gets [`FIND`] and [`USE`].
    pub(crate) is_folded: bool,
}

impl View {
    /// Reads it from the disk. A server that rv cannot read about is left
    /// out: the others still work. In a box, only what may be there.
    pub(crate) fn read(app: App, boxed: Option<Boxed<'_>>, servers: &Servers) -> Self {
        let mut view = Self { is_in_box: boxed.is_some(), ..Self::default() };
        let all = servers.all().unwrap_or_default();
        if let Some(about) = boxed.and_then(|boxed| boxed.browser) {
            view.add_browser(inside::browser_name(&all), about);
        }
        let known = |server: &Server| offer::load(servers.folder(), &server.name).ok().flatten();
        let all = all.into_iter().filter(|server| server.is_on_for(app));
        for server in all {
            let known = known(&server);
            let at = match boxed {
                Some(boxed) => boxed.place(&server, known.as_ref()),
                None => Some(At::Here(Box::new(server.clone()))),
            };
            let Some(at) = at else { continue };
            let place = if matches!(at, At::InBox(_)) { ", and runs in this box" } else { "" };
            view.servers.push(Served { name: server.name.clone(), at });
            let Some(catalog) = known else { continue };
            view.add_tools(&server.name, catalog.tools());
            let now = catalog.now();
            for prompt in &now.prompts {
                let shown = names::shown(&server.name, &prompt.name);
                let place = Place { server: server.name.clone(), name: prompt.name.clone() };
                let mut prompt = prompt.clone();
                prompt.name.clone_from(&shown);
                view.prompts.push(prompt);
                view.prompt_places.insert(shown, place);
            }
            for resource in &now.resources {
                view.documents.entry(resource.uri.clone()).or_insert(server.name.clone());
                view.resources.push(resource.clone());
            }
            for template in &now.templates {
                let start = template.uri_template.split('{').next().unwrap_or_default();
                view.documents.entry(format!("{start}{{")).or_insert(server.name.clone());
                view.templates.push(template.clone());
            }
            let title = catalog.accepted.title.as_deref().unwrap_or(&server.name);
            let words = catalog.accepted.about.as_deref().unwrap_or_default().trim();
            view.about.push_str(&format!(
                "\n\n# {}__… is {title}{place}\n{}",
                server.name,
                cut(words)
            ));
        }
        view.is_folded = !matches!(app, App::Claude | App::Codex) && view.tools.len() > MANY;
        view
    }

    fn add_tools(&mut self, server: &str, tools: Vec<Tool>) {
        for mut tool in tools {
            let shown = names::shown(server, &tool.name);
            let place = Place { server: server.to_owned(), name: tool.name.to_string() };
            tool.name = shown.clone().into();
            self.tool_places.insert(shown, place);
            self.tools.push(tool);
        }
    }

    /// The browser of the box, which no person added.
    fn add_browser(&mut self, name: String, about: &str) {
        let tools = serde_json::from_value(rv_browser::tools()).unwrap_or_default();
        self.add_tools(&name, tools);
        self.about.push_str(&format!("\n\n# {name}__… is this box's browser\n{about}"));
        self.servers.push(Served { name, at: At::Browser });
    }

    /// The tools that the app lists.
    pub(crate) fn listed(&self) -> Vec<Tool> {
        if self.is_folded { folded(&self.names()) } else { self.tools.clone() }
    }

    /// What every agent reads first.
    pub(crate) fn about(&self) -> String {
        let how = if self.is_folded {
            format!("Call {FIND} to see what there is, then {USE}.")
        } else {
            "The name of each tool begins with the server it belongs to.".to_owned()
        };
        let place = if self.is_in_box {
            "rv connects you to the MCP servers on the computer that this box runs on. Unless it \
             says so below, they are outside the box and do not see its files."
        } else {
            "rv connects you to the MCP servers on this computer."
        };
        format!("{place} {how}{}", self.about)
    }

    pub(crate) fn tool(&self, shown: &str) -> Option<&Place> {
        self.tool_places.get(shown)
    }

    pub(crate) fn prompt(&self, shown: &str) -> Option<&Place> {
        self.prompt_places.get(shown)
    }

    /// The server that has a document. An address that fits several shapes
    /// belongs to the most exact one.
    pub(crate) fn document(&self, uri: &str) -> Option<&str> {
        let shapes = self.documents.iter().filter_map(|(shape, server)| {
            let start = shape.strip_suffix('{')?;
            uri.starts_with(start).then_some((start.len(), server))
        });
        let exact = self.documents.get(uri);
        exact.or_else(|| shapes.max().map(|(_, server)| server)).map(String::as_str)
    }

    pub(crate) fn server(&self, name: &str) -> Option<&Served> {
        self.servers.iter().find(|server| server.name == name)
    }

    fn names(&self) -> String {
        let names: Vec<_> = self.servers.iter().map(|server| server.name.as_str()).collect();
        names.join(", ")
    }

    /// The tools that fit some words best, with all that is needed to call
    /// them.
    pub(crate) fn find(&self, words: &str) -> Value {
        let words = words.to_lowercase();
        let words: Vec<&str> =
            words.split(|c: char| !c.is_alphanumeric()).filter(|word| word.len() > 1).collect();
        let mut fits: Vec<(usize, &Tool)> = self
            .tools
            .iter()
            .map(|tool| {
                let name = tool.name.to_lowercase();
                let about = tool.description.as_deref().unwrap_or_default().to_lowercase();
                let fit = |word: &&str| {
                    3 * usize::from(name.contains(*word)) + usize::from(about.contains(*word))
                };
                (words.iter().map(fit).sum(), tool)
            })
            .filter(|(fit, _)| *fit > 0)
            .collect();
        // The order they came in decides between equals.
        fits.sort_by_key(|(fit, _)| std::cmp::Reverse(*fit));
        if fits.is_empty() {
            let names: Vec<&str> = self.tools.iter().map(|tool| tool.name.as_ref()).collect();
            return json!({"found": [], "all": names});
        }
        let found = fits.iter().take(8).map(|(_, tool)| {
            json!({
                "name": tool.name, "description": tool.description, "arguments": *tool.input_schema,
            })
        });
        json!({"found": found.collect::<Vec<_>>()})
    }
}

fn cut(words: &str) -> String {
    match words.char_indices().nth(WORDS) {
        Some((end, _)) => format!("{}…", words.get(..end).unwrap_or(words)),
        None => words.to_owned(),
    }
}

/// The two tools that stand for many.
fn folded(names: &str) -> Vec<Tool> {
    let schema = |value: Value| match value {
        Value::Object(schema) => schema,
        _ => Map::new(),
    };
    let find = schema(json!({
        "type": "object", "required": ["words"],
        "properties": {"words": {
            "type": "string", "description": "What the tool should do, such as: create issue",
        }},
    }));
    let call = schema(json!({
        "type": "object", "required": ["name", "arguments"],
        "properties": {
            "name": {"type": "string", "description": "The tool's name, as found"},
            "arguments": {"type": "object", "description": "What the tool takes"},
        },
    }));
    vec![
        Tool::new(FIND, format!("Finds tools of the MCP servers {names} by what they do."), find),
        Tool::new(USE, format!("Calls a tool that {FIND} found."), call),
    ]
}

/// What the view was read from. A different stamp is a different view.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Stamp(Vec<(PathBuf, Option<SystemTime>, u64)>);

impl Stamp {
    pub(crate) fn of(servers: &Servers) -> Self {
        let mut files = vec![servers.file()];
        let offers = std::fs::read_dir(servers.folder().join("offers"));
        files.extend(offers.into_iter().flatten().flatten().map(|file| file.path()));
        files.retain(|file| file.extension().is_some_and(|end| end == "json"));
        files.sort();
        let stamp = |file: PathBuf| {
            let (time, number) = stamp(&file);
            (file, time, number)
        };
        Self(files.into_iter().map(stamp).collect())
    }
}

/// Every change puts a new file in the old one's place.
fn stamp(file: &Path) -> (Option<SystemTime>, u64) {
    use std::os::unix::fs::MetadataExt as _;
    let data = std::fs::metadata(file).ok();
    (data.as_ref().and_then(|data| data.modified().ok()), data.map_or(0, |data| data.ino()))
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;
    use crate::{How, Offer};

    fn servers(home: &Path, tools: &[(&str, &[&str])]) -> Servers {
        let servers = Servers::at(home);
        for (name, tools) in tools {
            let how = How::Address { url: "https://a.test".into(), headers: BTreeMap::new() };
            servers.put(&Server::new(name, how)).unwrap();
            let tool =
                |name: &&str| Tool::new(name.to_string(), format!("Does {name}"), Map::new());
            let offer = Offer {
                about: Some(format!("{name} says hello")),
                tools: tools.iter().map(tool).collect(),
                resources: vec![
                    serde_json::from_value(json!({"uri": format!("{name}://all"), "name": "all"}))
                        .unwrap(),
                ],
                templates: vec![
                    serde_json::from_value(
                        json!({"uriTemplate": format!("{name}://one/{{id}}"), "name": "one"}),
                    )
                    .unwrap(),
                ],
                ..Offer::default()
            };
            offer::hear(home, name, offer).unwrap();
        }
        servers
    }

    #[test]
    fn everything_leads_back_to_its_server() {
        let home = tempfile::tempdir().unwrap();
        let servers = servers(home.path(), &[("linear", &["list", "get.one"]), ("wax", &["list"])]);
        let view = View::read(App::Cursor, None, &servers);
        assert_eq!(view.listed().len(), 3);
        for tool in &view.tools {
            let place = view.tool(&tool.name).unwrap();
            assert_eq!(names::shown(&place.server, &place.name), tool.name);
        }
        assert_eq!(view.tool("wax__list").unwrap().server, "wax");
        assert_eq!(view.document("wax://all"), Some("wax"));
        assert_eq!(view.document("linear://one/7"), Some("linear"));
        assert_eq!(view.document("other://one/7"), None);
        assert!(view.about().contains("linear says hello"));

        let before = Stamp::of(&servers);
        assert_eq!(before, Stamp::of(&servers));
        servers.edit("linear", |linear| linear.not_in = vec![App::Cursor]).unwrap();
        assert_ne!(before, Stamp::of(&servers));
        assert_eq!(View::read(App::Cursor, None, &servers).tools.len(), 1);
        assert_eq!(View::read(App::Claude, None, &servers).tools.len(), 3);
    }

    #[test]
    fn many_tools_become_two_where_the_app_shows_them_all() {
        let home = tempfile::tempdir().unwrap();
        let many: Vec<String> = (0..50).map(|n| format!("tool_{n}")).collect();
        let mut many: Vec<&str> = many.iter().map(String::as_str).collect();
        many.push("create_issue");
        let servers = servers(home.path(), &[("linear", &many)]);
        assert_eq!(View::read(App::Claude, None, &servers).listed().len(), 51);
        let view = View::read(App::Cursor, None, &servers);
        assert_eq!(
            view.listed().iter().map(|t| t.name.to_string()).collect::<Vec<_>>(),
            [FIND, USE]
        );
        let found = view.find("make a new issue");
        assert_eq!(found["found"][0]["name"], "linear__create_issue");
        assert_eq!(view.find("zebra")["all"].as_array().unwrap().len(), 51);
    }

    #[test]
    fn one_damaged_file_leaves_the_rest() {
        let home = tempfile::tempdir().unwrap();
        let servers = servers(home.path(), &[("a", &["x"]), ("b", &["y"])]);
        std::fs::write(home.path().join("offers/a.json"), "{").unwrap();
        let view = View::read(App::Claude, None, &servers);
        assert_eq!(view.tools.len(), 1);
        assert!(view.tool("b__y").is_some() && view.server("a").is_some());
    }
}
