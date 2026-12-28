//! OpenCode's look and models.
//!
//! OpenCode 2 has its theme in `cli.json`, and OpenCode 1 in `tui.json` or in
//! what it remembers itself. Boxes have OpenCode 2. It starts with the first
//! model it can use: the agent's own, the one in the settings, those used
//! last. One that it cannot use it passes over without a word, so rv's part
//! in OpenCode tells the person.

use std::path::Path;

use rv_core::Result;
use serde_json::{Map, Value, json};

use super::super::boxed::{edit, set};
use super::{
    THEMES, Values, at, is_empty, is_plain, is_words, object, put_themes, speak, take, theme_files,
};

const SETTINGS: &str = ".config/opencode";
const STATE: &str = ".local/state/opencode";
/// rv's part in OpenCode that speaks of models.
const PART: &str = "plugins/rv-home";
/// OpenCode runs these through Claude Code, with the sign-in that is there.
pub(super) const CLAUDE: &str = "claude-agent/";
/// How many models OpenCode remembers.
const MOST: usize = 10;
/// Agents that every OpenCode has.
const AGENTS: [&str; 7] = ["build", "plan", "general", "explore", "title", "summary", "compaction"];

/// `provider/name#variant`.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Model {
    name: String,
    variant: Option<String>,
}

impl Model {
    fn new(name: &str, variant: Option<&str>) -> Option<Self> {
        let (name, own) = name.split_once('#').map_or((name, None), |(name, v)| (name, Some(v)));
        let (provider, model) = name.split_once('/')?;
        let variant = own.or(variant).filter(|variant| *variant != "default");
        let is_one = !provider.is_empty() && !model.is_empty() && is_words(name);
        (is_one && variant.is_none_or(is_words))
            .then(|| Self { name: name.to_owned(), variant: variant.map(str::to_owned) })
    }

    /// As it stands in the settings: in one word, or in parts.
    fn read(value: &Value) -> Option<Self> {
        let part = |names: [&str; 2]| names.iter().find_map(|name| value.get(name)?.as_str());
        if let Some(name) = value.as_str() {
            return Self::new(name, None);
        }
        let (provider, model) = (part(["providerID", "provider"])?, part(["modelID", "model"])?);
        Self::new(&format!("{provider}/{model}"), part(["variant", "variant"]))
    }

    fn parts(&self) -> Value {
        let (provider, model) = self.name.split_once('/').unwrap_or_default();
        json!({"providerID": provider, "modelID": model})
    }

    fn whole(&self) -> String {
        let Self { name, variant } = self;
        variant.as_ref().map_or_else(|| name.clone(), |variant| format!("{name}#{variant}"))
    }
}

pub(super) fn outside(home: &Path) -> Values {
    let settings = home.join(SETTINGS);
    let state = home.join(STATE);
    let mut seen = Values::new();

    let new = object(&settings.join("cli.json")).unwrap_or_default();
    let old = object(&state.join("kv.json")).unwrap_or_default();
    let tui = ["tui.jsonc", "tui.json"]
        .iter()
        .find_map(|file| object(&settings.join(file)).and_then(|all| all.get("theme").cloned()));
    let new = new.get("theme").cloned().unwrap_or_default();
    let name = new.get("name").cloned().or(tui).or_else(|| old.get("theme").cloned());
    let mode = new.get("mode").or_else(|| old.get("theme_mode_lock")).cloned();
    let words = |value: &Value| value.as_str().is_some_and(is_words);
    if let Some(name) = name.filter(words) {
        let files = theme_files(&settings.join("themes"), name.as_str().into_iter());
        if !files.is_empty() {
            seen.insert(THEMES.to_owned(), Value::Object(files));
        }
        seen.insert("theme".to_owned(), name);
    }
    if let Some(mode) = mode.filter(words) {
        seen.insert("mode".to_owned(), mode);
    }

    let mut all = Value::Object(Map::new());
    for file in ["config.json", "opencode.json", "opencode.jsonc"] {
        add(&mut all, object(&settings.join(file)).unwrap_or_default());
    }
    let agent = |name: &str| {
        let agent = ["agents", "agent"].iter().find_map(|list| all.get(list)?.get(name))?;
        let model = agent.get("model")?;
        let variant = agent.get("variant").and_then(Value::as_str);
        Model::read(model).map(|own| match (&own.variant, variant) {
            (None, Some(_)) => Model::new(&own.name, variant).unwrap_or(own),
            _ => own,
        })
    };
    let first = all.get("default_agent").and_then(Value::as_str).unwrap_or("build");
    let known = object(&state.join("model.json")).unwrap_or_default();
    let list = |name: &str| -> Vec<Model> {
        known
            .get(name)
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .filter_map(Model::read)
            .collect()
    };
    let mut models: Vec<Model> = agent(first).into_iter().collect();
    models.extend(all.get("model").and_then(Model::read));
    let mut variants = Map::new();
    let known_variants = known.get("variant").and_then(Value::as_object);
    for (model, variant) in known_variants.into_iter().flatten().take(100) {
        if is_words(model) && variant.as_str().is_some_and(is_words) {
            variants.insert(model.clone(), variant.clone());
        }
    }
    // What the settings say of a model counts more than what was used last.
    for model in models.iter().rev() {
        if let Some(variant) = &model.variant {
            variants.insert(model.name.clone(), json!(variant));
        }
    }
    models.extend(list("recent"));
    let names = |models: Vec<Model>| -> Value {
        let mut names: Vec<String> = Vec::new();
        for model in models {
            if !names.contains(&model.name) {
                names.push(model.name);
            }
        }
        names.truncate(MOST);
        json!(names)
    };
    let mut put = |name: &str, value: Value| {
        if !is_empty(&value) {
            seen.insert(name.to_owned(), value);
        }
    };
    put("recent", names(models));
    put("favorite", names(list("favorite")));
    put("variant", Value::Object(variants));
    let others = AGENTS.iter().filter(|name| **name != first);
    let others = others.filter_map(|name| Some(((*name).to_owned(), json!(agent(name)?.whole()))));
    put("agents", Value::Object(others.collect()));
    seen
}

/// Lays newer settings over older ones, as OpenCode does with its files.
fn add(all: &mut Value, more: Values) {
    for (name, value) in more {
        match (all.get_mut(&name), value) {
            (Some(old @ Value::Object(_)), Value::Object(new)) => add(old, new),
            (_, value) => set(all, &[&name], value),
        }
    }
}

/// Gives back the person's own model when OpenCode starts with it.
pub(super) fn inside(home: &Path, seen: &Values, last: &mut Values) -> Result<Option<String>> {
    let settings = home.join(SETTINGS);
    put_themes(&settings.join("themes"), seen, last)?;
    let plain = |name: &str| seen.get(name).filter(|value| is_plain(value)).cloned();
    edit(&settings.join("cli.json"), |now| {
        for (name, there) in [("theme", "theme.name"), ("mode", "theme.mode")] {
            if let Some(value) = take(at(now, there), name, plain(name), last) {
                set(now, &there.split('.').collect::<Vec<_>>(), value);
            }
        }
    })?;

    let models = |name: &str| -> Vec<Model> {
        let names = seen.get(name).and_then(Value::as_array).into_iter().flatten();
        names.filter_map(Model::read).collect()
    };
    let mut is_own = false;
    edit(&home.join(STATE).join("model.json"), |now| {
        for name in ["recent", "favorite"] {
            let there: Vec<Model> = now
                .get(name)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Model::read)
                .collect();
            let wanted = models(name);
            let first = |all: &[Model]| all.first().map(|model| json!(model.name));
            // The first one is the one that OpenCode starts with.
            let from_rv = take(first(&there).as_ref(), name, first(&wanted), last).is_some()
                || first(&there).is_some_and(|first| last.get(name) == Some(&first));
            is_own |= name == "recent" && !from_rv;
            let (front, back) = if from_rv { (wanted, there) } else { (there, wanted) };
            let mut all: Vec<Model> = Vec::new();
            for model in front.into_iter().chain(back) {
                if !all.iter().any(|one| one.name == model.name) {
                    all.push(model);
                }
            }
            all.truncate(MOST);
            if !all.is_empty() {
                set(now, &[name], all.iter().map(Model::parts).collect());
            }
        }
        for (model, variant) in seen.get("variant").and_then(Value::as_object).into_iter().flatten()
        {
            let there = now.get("variant").and_then(|all| all.get(model));
            let wanted = (is_words(model) && is_plain(variant)).then(|| variant.clone());
            if let Some(variant) = take(there, &format!("variant {model}"), wanted, last) {
                set(now, &["variant", model], variant);
            }
        }
    })?;

    let agents: Map<String, Value> = seen
        .get("agents")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter(|(name, _)| AGENTS.contains(&name.as_str()))
        .filter_map(|(name, model)| {
            let model = Model::read(model)?;
            let (provider, id) = model.name.split_once('/')?;
            Some((
                name.clone(),
                json!({"providerID": provider, "id": id, "variant": model.variant}),
            ))
        })
        .collect();
    let model = models("recent").first().filter(|_| !is_own).map(|model| model.name.clone());
    let from_outside = json!({"model": model, "agents": agents});
    for (file, script) in [
        ("index.js", include_str!("../scripts/opencode-home.js")),
        ("tui.js", include_str!("../scripts/opencode-home-tui.js")),
    ] {
        speak(&settings.join(PART).join(file), &from_outside, script)?;
    }
    Ok(model)
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;

    fn write(home: &Path, file: &str, text: &str) {
        let file = home.join(file);
        fs::create_dir_all(file.parent().unwrap()).unwrap();
        fs::write(file, text).unwrap();
    }

    fn from(home: &Path) -> Value {
        Value::Object(outside(home))
    }

    /// The names of the models that the one in the box remembers.
    fn recent(home: &Path) -> Vec<String> {
        let known = object(&home.join(STATE).join("model.json")).unwrap_or_default();
        let known = known.get("recent").and_then(Value::as_array).into_iter().flatten();
        known.filter_map(Model::read).map(|model| model.name).collect()
    }

    fn part(home: &Path, file: &str) -> Value {
        let text = fs::read_to_string(home.join(SETTINGS).join(PART).join(file)).unwrap();
        let line = text.lines().next().unwrap();
        let line = line.strip_prefix("const OUTSIDE = ").unwrap().strip_suffix(';').unwrap();
        serde_json::from_str(line).unwrap()
    }

    #[test]
    fn the_theme_is_where_either_opencode_keeps_it() {
        let home = tempfile::tempdir().unwrap();
        let home = home.path();
        assert_eq!(from(home), json!({}));
        write(home, ".local/state/opencode/kv.json", r#"{"theme": "tokyonight", "x": {"a": 1}}"#);
        assert_eq!(from(home), json!({"theme": "tokyonight"}));
        write(home, ".config/opencode/tui.jsonc", "{ // mine\n \"theme\": \"nord\", }");
        assert_eq!(from(home), json!({"theme": "nord"}));
        let new = r#"{"theme": {"name": "mine", "mode": "dark"}, "keybinds": {"leader": "x"}}"#;
        write(home, ".config/opencode/cli.json", new);
        assert_eq!(from(home), json!({"theme": "mine", "mode": "dark"}));
        let own = r##"{"defs": {"red": "#ff0000"}, "theme": {"primary": {"dark": "red"}}}"##;
        write(home, ".config/opencode/themes/mine.json", own);
        let own: Value = serde_json::from_str(own).unwrap();
        assert_eq!(from(home)["themes"], json!({"mine": own}));
        // It is more than colours, or it is somewhere else.
        write(home, ".config/opencode/themes/mine.json", r#"{"theme": {"a": "$(id)"}}"#);
        assert_eq!(from(home).get("themes"), None);
        write(home, ".config/opencode/cli.json", r#"{"theme": {"name": "../../auth"}}"#);
        write(home, ".config/auth.json", "{}");
        assert_eq!(from(home), json!({"theme": "../../auth"}));
    }

    #[test]
    fn models_come_in_the_order_that_opencode_takes_them() {
        let home = tempfile::tempdir().unwrap();
        let home = home.path();
        write(
            home,
            ".local/state/opencode/model.json",
            r#"{"recent": [{"providerID": "opencode", "modelID": "free"}, {"providerID": "or",
                "modelID": "x/y"}, {"modelID": "?"}], "favorite": [{"providerID": "xai", "modelID":
                "grok"}], "variant": {"xai/grok": "high", "a/opus": "low", "b/`id`": "x"}}"#,
        );
        write(home, ".config/opencode/opencode.json", r#"{"model": "old/one"}"#);
        write(
            home,
            ".config/opencode/opencode.jsonc",
            r#"{ // mine
                "model": "a/sonnet", "provider": {"a": {"options": {"apiKey": "k-1"}}},
                "agents": {"build": {"model": "a/opus#high", "prompt": "secret"},
                    "plan": {"model": {"providerID": "a", "modelID": "haiku", "variant": "max"}},
                    "mine": {"model": "a/other"}} }"#,
        );
        assert_eq!(
            from(home),
            json!({
                "recent": ["a/opus", "a/sonnet", "opencode/free", "or/x/y"],
                "favorite": ["xai/grok"],
                "variant": {"xai/grok": "high", "a/opus": "high"},
                "agents": {"plan": "a/haiku#max"},
            })
        );
    }

    #[test]
    fn a_choice_in_the_box_stays() {
        let home = tempfile::tempdir().unwrap();
        let home = home.path();
        let mut last = Values::new();
        let mut start = |seen: Value| {
            inside(home, seen.as_object().unwrap(), &mut last).unwrap();
        };
        // Nothing to take in, and no file for it.
        start(json!({}));
        assert!(!home.join(".config").exists() && !home.join(".local").exists());

        let seen = json!({"theme": "nord", "recent": ["a/one", "b/two"], "variant": {"a/one": "high"},
                          "agents": {"plan": "a/one#max", "mine": "a/one"}});
        start(seen.clone());
        assert_eq!(read_theme(home), json!({"name": "nord"}));
        assert_eq!(recent(home), ["a/one", "b/two"]);
        let plan = json!({"providerID": "a", "id": "one", "variant": "max"});
        assert_eq!(part(home, "tui.js"), json!({"model": "a/one", "agents": {"plan": plan}}));

        // What rv put in follows the settings outside.
        start(json!({"theme": "dracula", "recent": ["c/three", "a/one"]}));
        assert_eq!(read_theme(home), json!({"name": "dracula"}));
        assert_eq!(recent(home), ["c/three", "a/one", "b/two"]);
        assert_eq!(part(home, "tui.js")["model"], "c/three");

        // The person takes another theme and another model in the box.
        write(home, ".config/opencode/cli.json", r#"{"theme": {"name": "mine", "mode": "light"}}"#);
        write(
            home,
            ".local/state/opencode/model.json",
            r#"{"recent": [{"providerID": "b", "modelID": "two"}], "variant": {"a/one": "low"}}"#,
        );
        start(seen);
        assert_eq!(read_theme(home), json!({"name": "mine", "mode": "light"}));
        assert_eq!(recent(home), ["b/two", "a/one"]);
        let known = object(&home.join(STATE).join("model.json")).unwrap();
        assert_eq!(known["variant"], json!({"a/one": "low"}));
        assert_eq!(part(home, "tui.js")["model"], Value::Null);
    }

    fn read_theme(home: &Path) -> Value {
        object(&home.join(SETTINGS).join("cli.json")).unwrap()["theme"].clone()
    }
}
