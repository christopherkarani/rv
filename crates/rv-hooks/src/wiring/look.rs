//! How a person's own agent looks and which model it starts with, taken into
//! a box.
//!
//! Only settings that are named here go in, and only values that are plain
//! words: no key, no sign-in, no program and no address. What was chosen in
//! the box stays. What rv put there itself follows the settings outside.

mod opencode;
mod packages;

use std::path::Path;

use rv_core::{Host, Paths, Result};
use serde_json::{Map, Value, json};

use super::boxed::{edit, set};
use super::{json, keep, toml};

type Values = Map<String, Value>;

/// What rv put into the agent's settings in this box, in rv's own folder.
const RECORD: &str = "look.json";

/// An agent whose choices all stand in one settings file.
struct Settings {
    file: &'static str,
    is_toml: bool,
    /// Where they are in it.
    names: &'static [&'static str],
    /// The folder of the person's own themes, and the names that pick one.
    themes: Option<(&'static str, &'static [&'static str])>,
    /// A setting that says that the model is not the maker's own.
    elsewhere: Option<&'static str>,
}

fn settings(host: Host) -> Option<Settings> {
    Some(match host {
        Host::Claude => Settings {
            file: ".claude/settings.json",
            is_toml: false,
            names: &[
                "tui",
                "theme",
                "editorMode",
                "prefersReducedMotion",
                "syntaxHighlightingDisabled",
                "model",
                "effortLevel",
                "alwaysThinkingEnabled",
            ],
            themes: None,
            elsewhere: None,
        },
        Host::Codex => Settings {
            file: ".codex/config.toml",
            is_toml: true,
            names: &[
                "model",
                "model_reasoning_effort",
                "plan_mode_reasoning_effort",
                "model_reasoning_summary",
                "model_verbosity",
                "personality",
                "service_tier",
                "tui.theme",
                "tui.status_line",
                "tui.status_line_use_colors",
                "tui.terminal_title",
                "tui.alternate_screen",
                "tui.animations",
                "tui.show_tooltips",
                "tui.vim_mode_default",
            ],
            themes: None,
            elsewhere: Some("model_provider"),
        },
        Host::Antigravity => Settings {
            file: ".gemini/antigravity-cli/settings.json",
            is_toml: false,
            names: &[
                "colorScheme",
                "lightColorScheme",
                "darkColorScheme",
                "altScreenMode",
                "runningLightSpeed",
                "verbosity",
                "showThinking",
                "editorMode",
                "vimInsertFirst",
                "model",
            ],
            themes: None,
            elsewhere: Some("modelProvider"),
        },
        Host::Pi => Settings {
            file: ".pi/agent/settings.json",
            is_toml: false,
            names: &[
                "theme",
                "tuiMode",
                "quietStartup",
                "hideThinkingBlock",
                "editorPaddingX",
                "outputPad",
                "showHardwareCursor",
                "defaultProvider",
                "defaultModel",
                "defaultThinkingLevel",
            ],
            themes: Some((".pi/agent/themes", &["theme"])),
            elsewhere: None,
        },
        _ => return None,
    })
}

/// How the person's own agent looks on this computer and which model it
/// starts with, so that the one in a box can do the same. Nothing else of its
/// settings.
#[must_use]
pub fn look(host: Host, paths: &Paths) -> Option<Vec<u8>> {
    let home = paths.home();
    let seen = if host == Host::Opencode {
        opencode::outside(home)
    } else {
        outside(host, home, &settings(host)?)
    };
    (!seen.is_empty()).then(|| Value::Object(seen).to_string().into_bytes())
}

/// What there is to know before the agent in a box starts.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct InBox {
    /// A word for the person.
    pub word: Option<String>,
    /// The person's model that it starts with, and the agent whose program
    /// and sign-in that model needs.
    pub through: Option<(Host, String)>,
}

/// Gives the agent in a box that look and that model. What was chosen in the
/// box stays.
///
/// # Errors
///
/// When the agent's settings cannot be written.
pub fn look_in_box(host: Host, paths: &Paths, look: Option<&[u8]>) -> Result<InBox> {
    let seen = look.and_then(|look| serde_json::from_slice(look).ok()).unwrap_or_default();
    let record = paths.root().join(RECORD);
    let mut last: Values = object(&record).unwrap_or_default();
    let before = last.clone();
    let mut through = None;
    if host == Host::Opencode {
        let model = opencode::inside(paths.home(), &seen, &mut last)?;
        through = model.filter(|model| model.starts_with(opencode::CLAUDE));
    } else if let Some(settings) = settings(host) {
        inside(host, paths.home(), &settings, &seen, &mut last)?;
        if host == Host::Pi {
            packages::inside(&paths.home().join(settings.file), &seen, &mut last)?;
            speak_in_pi(paths.home(), &settings, &last)?;
        }
    }
    if last != before {
        keep::write(&record, &format!("{:#}", Value::Object(last)))?;
    }
    let elsewhere = seen.get(MODEL_ELSEWHERE).and_then(Value::as_str);
    let word = elsewhere.filter(|model| is_words(model)).map(|model| {
        format!("Your model {model} comes from a provider that this box doesn't have.")
    });
    Ok(InBox { word, through: through.map(|model| (Host::Claude, model)) })
}

const SETTINGS: &str = "settings";
const THEMES: &str = "themes";
const MODEL_ELSEWHERE: &str = "model elsewhere";

fn outside(host: Host, home: &Path, settings: &Settings) -> Values {
    let mut seen = Values::new();
    let Some(all) = read(&home.join(settings.file), settings.is_toml) else { return seen };
    let mut own = Values::new();
    for name in settings.names {
        if let Some(value) = at(&all, name).filter(|value| is_plain(value)) {
            own.insert((*name).to_owned(), value.clone());
        }
    }
    let provider = settings.elsewhere.and_then(|name| at(&all, name)).and_then(Value::as_str);
    let is_elsewhere = match host {
        // The names that Amazon's and Google's clouds give Claude's models.
        Host::Claude => own
            .get("model")
            .and_then(Value::as_str)
            .is_some_and(|model| model.contains(['.', ':', '/', '@'])),
        Host::Codex => provider.is_some_and(|name| name != "openai"),
        _ => provider.is_some_and(|name| !name.is_empty()),
    };
    if let Some(model) = own.get("model").filter(|_| is_elsewhere) {
        seen.insert(MODEL_ELSEWHERE.to_owned(), model.clone());
        own.remove("model");
    }
    if let Some((folder, names)) = settings.themes {
        let chosen = names.iter().filter_map(|name| own.get(*name)?.as_str());
        let files = theme_files(&home.join(folder), chosen);
        if !files.is_empty() {
            seen.insert(THEMES.to_owned(), Value::Object(files));
        }
    }
    if !own.is_empty() {
        seen.insert(SETTINGS.to_owned(), Value::Object(own));
    }
    if let Some(packages) = (host == Host::Pi).then(|| packages::outside(&all)).flatten() {
        seen.insert(packages::PACKAGES.to_owned(), packages);
    }
    seen
}

fn inside(
    host: Host,
    home: &Path,
    settings: &Settings,
    seen: &Values,
    last: &mut Values,
) -> Result<()> {
    if let Some((folder, _)) = settings.themes {
        put_themes(&home.join(folder), seen, last)?;
    }
    let none = Values::new();
    let own = seen.get(SETTINGS).and_then(Value::as_object).unwrap_or(&none);
    let mut change = |now: &Value| -> Vec<(&'static str, Value)> {
        let mut new = Vec::new();
        for name in settings.names {
            // Without a word on it Claude gets the whole screen: for each new
            // home it decides anew, and until somebody has signed in it takes
            // the old way.
            let usual = (host == Host::Claude && *name == "tui").then(|| json!("fullscreen"));
            let wanted = own.get(*name).filter(|value| is_plain(value)).cloned().or(usual);
            if let Some(value) = take(at(now, name), name, wanted, last) {
                new.push((*name, value));
            }
        }
        new
    };
    let file = home.join(settings.file);
    if settings.is_toml {
        let text = keep::read(&file)?.unwrap_or_default();
        let Ok(now) = toml::whole(&text) else { return Ok(()) };
        let new = change(&now).into_iter().try_fold(text.clone(), |text, (name, value)| {
            toml::set(&text, &name.split('.').collect::<Vec<_>>(), &value)
        });
        return match new {
            Ok(new) if new != text => keep::write(&file, &new),
            _ => Ok(()),
        };
    }
    edit(&file, |now| {
        for (name, value) in change(now) {
            set(now, &name.split('.').collect::<Vec<_>>(), value);
        }
    })
}

/// rv's part in Pi that speaks of the person's model, while it is the one
/// that Pi starts with.
fn speak_in_pi(home: &Path, settings: &Settings, last: &Values) -> Result<()> {
    let now = read(&home.join(settings.file), false).unwrap_or_default();
    let [provider, model, thinking] = ["defaultProvider", "defaultModel", "defaultThinkingLevel"]
        .map(|name| now.get(name).filter(|value| last.get(name) == Some(value)).cloned());
    let outside = match (provider, model, thinking) {
        (Some(provider), Some(model), None) => json!({"model": model, "provider": provider}),
        (Some(provider), Some(model), Some(thinking)) => {
            json!({"model": model, "provider": provider, "thinking": thinking})
        }
        _ => json!({}),
    };
    speak(
        &home.join(".pi/agent/extensions/rv-home.js"),
        &outside,
        include_str!("scripts/pi-home.js"),
    )
}

/// Puts a script of rv's into an agent in a box, with what it is about. None
/// comes where there is nothing to say.
fn speak(file: &Path, outside: &Value, script: &str) -> Result<()> {
    let now = keep::read(file)?;
    let has_words =
        outside.as_object().is_some_and(|all| all.values().any(|value| !is_empty(value)));
    let text = format!("const OUTSIDE = {outside};\n\n{script}");
    if now.as_deref() == Some(&text) || now.is_none() && !has_words {
        return Ok(());
    }
    keep::write(file, &text)
}

fn is_empty(value: &Value) -> bool {
    match value {
        Value::Null => true,
        Value::Array(all) => all.is_empty(),
        Value::Object(all) => all.is_empty(),
        _ => false,
    }
}

/// What goes into a box for one setting, or nothing when it stays as it is.
/// It stays when it was chosen there: when it is not what rv put in last.
fn take(
    now: Option<&Value>,
    name: &str,
    wanted: Option<Value>,
    last: &mut Values,
) -> Option<Value> {
    let wanted = wanted?;
    if now.is_some_and(|now| last.get(name) != Some(now)) {
        return None;
    }
    last.insert(name.to_owned(), wanted.clone());
    (now != Some(&wanted)).then_some(wanted)
}

/// The person's own themes by these names. One is a list of colours, and one
/// that holds anything else stays outside.
fn theme_files<'a>(folder: &Path, names: impl Iterator<Item = &'a str>) -> Values {
    const LARGEST: usize = 64 * 1024;
    let files = names.filter(|name| is_file_name(name)).filter_map(|name| {
        let text = keep::read(&folder.join(format!("{name}.json"))).ok()??;
        let theme = json::parse(&text).ok().filter(|_| text.len() <= LARGEST)?.value();
        (theme.is_object() && is_all_plain(&theme)).then(|| (name.to_owned(), theme))
    });
    files.collect()
}

fn put_themes(folder: &Path, seen: &Values, last: &mut Values) -> Result<()> {
    for (name, theme) in seen.get(THEMES).and_then(Value::as_object).into_iter().flatten() {
        if !is_file_name(name) || !is_all_plain(theme) {
            continue;
        }
        let file = folder.join(format!("{name}.json"));
        let now = read(&file, false);
        if let Some(theme) = take(now.as_ref(), &format!("theme {name}"), Some(theme.clone()), last)
        {
            keep::write(&file, &format!("{theme:#}"))?;
        }
    }
    Ok(())
}

/// The settings in a file, or nothing when it is not there or cannot be read.
fn read(file: &Path, is_toml: bool) -> Option<Value> {
    let text = keep::read(file).ok()??;
    if is_toml { toml::whole(&text).ok() } else { Some(json::parse(&text).ok()?.value()) }
}

fn object(file: &Path) -> Option<Values> {
    if let Value::Object(all) = read(file, false)? { Some(all) } else { None }
}

fn at<'a>(all: &'a Value, name: &str) -> Option<&'a Value> {
    name.split('.').try_fold(all, |value, name| value.get(name))
}

/// A few ordinary words, as in the name of a model or a colour.
fn is_words(text: &str) -> bool {
    let is_usual = |c: char| c.is_ascii_alphanumeric() || " ._:/()[]#@+%,-".contains(c);
    !text.trim().is_empty() && text.len() <= 100 && text.chars().all(is_usual)
}

fn is_plain(value: &Value) -> bool {
    match value {
        Value::Bool(_) | Value::Number(_) => true,
        Value::String(text) => is_words(text),
        Value::Array(all) => {
            all.len() <= 40 && all.iter().all(|v| v.as_str().is_some_and(is_words))
        }
        Value::Null | Value::Object(_) => false,
    }
}

fn is_all_plain(value: &Value) -> bool {
    match value {
        Value::Object(all) => all.iter().all(|(name, value)| is_words(name) && is_all_plain(value)),
        Value::String(text) if text.is_empty() => true,
        _ => is_plain(value),
    }
}

fn is_file_name(name: &str) -> bool {
    let is_usual = |c: char| c.is_ascii_alphanumeric() || "-_.".contains(c);
    !name.starts_with('.') && !name.is_empty() && name.len() <= 64 && name.chars().all(is_usual)
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::PathBuf;

    use super::*;

    /// Two homes: the person's own and the one in the box.
    struct Homes {
        outside: tempfile::TempDir,
        inside: tempfile::TempDir,
    }

    impl Homes {
        fn new() -> Self {
            Self { outside: tempfile::tempdir().unwrap(), inside: tempfile::tempdir().unwrap() }
        }

        fn write(home: &tempfile::TempDir, file: &str, text: &str) {
            let file = home.path().join(file);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, text).unwrap();
        }

        fn seen(&self, host: Host) -> Option<Value> {
            let home = self.outside.path();
            let seen = look(host, &Paths::at(home.join(".rv"), home))?;
            Some(serde_json::from_slice(&seen).unwrap())
        }

        /// The start of a box.
        fn start(&self, host: Host) -> Option<String> {
            self.begin(host).word
        }

        fn begin(&self, host: Host) -> InBox {
            let home = self.inside.path();
            let seen = self.seen(host).map(|seen| seen.to_string().into_bytes());
            look_in_box(host, &Paths::at(home.join(".rv"), home), seen.as_deref()).unwrap()
        }

        fn boxed(&self, file: &str) -> PathBuf {
            self.inside.path().join(file)
        }
    }

    #[test]
    fn claude_looks_as_it_does_outside() {
        const FILE: &str = ".claude/settings.json";
        let homes = Homes::new();
        let now = |name: &str| read(&homes.boxed(FILE), false).unwrap()[name].clone();
        // Nobody chose anything: the whole screen.
        assert_eq!(homes.seen(Host::Claude), None);
        homes.start(Host::Claude);
        assert_eq!((now("tui"), now("theme")), (json!("fullscreen"), Value::Null));

        // Only looks and the model go in.
        let text = r#"{"tui": "default", "theme": "light", "apiKeyHelper": "/x", "editorMode":
                       "$(x)", "prefersReducedMotion": true, "env": {"KEY": "secret"},
                       "model": "opus[1m]", "effortLevel": "high"}"#;
        Homes::write(&homes.outside, FILE, text);
        let own = json!({"tui": "default", "theme": "light", "prefersReducedMotion": true,
                         "model": "opus[1m]", "effortLevel": "high"});
        assert_eq!(homes.seen(Host::Claude).unwrap(), json!({"settings": own}));
        assert_eq!(homes.start(Host::Claude), None);
        assert_eq!((now("tui"), now("model")), (json!("default"), json!("opus[1m]")));

        // What was chosen in the box stays, and the rest follows.
        Homes::write(&homes.inside, FILE, r#"{"tui": "default", "theme": "dark"}"#);
        Homes::write(&homes.outside, FILE, r#"{"tui": "fullscreen", "theme": "auto"}"#);
        homes.start(Host::Claude);
        assert_eq!((now("tui"), now("theme")), (json!("fullscreen"), json!("dark")));
    }

    #[test]
    fn a_model_of_another_provider_is_named() {
        let homes = Homes::new();
        for (host, file, text, model) in [
            (
                Host::Claude,
                ".claude/settings.json",
                r#"{"model": "us.anthropic.claude-opus-4-8"}"#,
                "us.anthropic.claude-opus-4-8",
            ),
            (
                Host::Codex,
                ".codex/config.toml",
                "model = \"big\"\nmodel_provider = \"azure\"\n",
                "big",
            ),
            (
                Host::Antigravity,
                ".gemini/antigravity-cli/settings.json",
                r#"{"model": "Mine", "modelProvider": "gemini"}"#,
                "Mine",
            ),
        ] {
            Homes::write(&homes.outside, file, text);
            assert_eq!(homes.seen(host).unwrap(), json!({MODEL_ELSEWHERE: model}));
            let said = homes.start(host).unwrap();
            assert!(said.starts_with(&format!("Your model {model} ")), "{said}");
            let inside = read(&homes.boxed(file), host == Host::Codex).unwrap_or_default();
            assert_eq!(inside.get("model"), None);
        }
    }

    #[test]
    fn codex_keeps_the_lines_that_are_there() {
        const FILE: &str = ".codex/config.toml";
        let homes = Homes::new();
        let own = "model = \"gpt-6\" # good\nmodel_reasoning_effort = \"high\"\n\
                   model_provider = \"openai\"\nnotify = [\"x\"]\n\n[tui]\n\
                   status_line = [\"current-dir\", \"git-branch\"]\n\n\
                   [mcp_servers.a.env]\nA_KEY = \"secret\"\n";
        Homes::write(&homes.outside, FILE, own);
        let settings = json!({"model": "gpt-6", "model_reasoning_effort": "high",
                              "tui.status_line": ["current-dir", "git-branch"]});
        assert_eq!(homes.seen(Host::Codex).unwrap(), json!({"settings": settings}));
        let boxed = "[projects.\"/work\"]\ntrust_level = \"trusted\"\n";
        Homes::write(&homes.inside, FILE, boxed);
        assert_eq!(homes.start(Host::Codex), None);
        let text = fs::read_to_string(homes.boxed(FILE)).unwrap();
        assert!(text.contains(boxed), "{text}");
        let now = toml::whole(&text).unwrap();
        assert_eq!(
            (&now["model"], &now["model_reasoning_effort"]),
            (&json!("gpt-6"), &json!("high"))
        );
        assert_eq!(now["tui"], json!({"status_line": ["current-dir", "git-branch"]}));
        homes.start(Host::Codex);
        assert_eq!(fs::read_to_string(homes.boxed(FILE)).unwrap(), text);
    }

    #[test]
    fn pi_says_when_the_model_is_not_there() {
        const FILE: &str = ".pi/agent/settings.json";
        const PART: &str = ".pi/agent/extensions/rv-home.js";
        let homes = Homes::new();
        homes.start(Host::Pi);
        assert!(!homes.boxed(".pi").exists());
        let own = r#"{"theme": "sea", "defaultProvider": "xai", "defaultModel": "grok",
                      "packages": ["npm:x"], "httpProxy": "http://a:b@c"}"#;
        Homes::write(&homes.outside, FILE, own);
        let theme =
            r##"{"name": "sea", "vars": {"a": "okhsl(1 2% 3%)"}, "colors": {"b": "#fff"}}"##;
        Homes::write(&homes.outside, ".pi/agent/themes/sea.json", theme);
        homes.start(Host::Pi);
        let now = read(&homes.boxed(FILE), false).unwrap();
        let own = json!({"theme": "sea", "defaultProvider": "xai", "defaultModel": "grok",
                         "packages": ["npm:x"]});
        assert_eq!(now, own);
        let theme: Value = serde_json::from_str(theme).unwrap();
        assert_eq!(read(&homes.boxed(".pi/agent/themes/sea.json"), false).unwrap(), theme);
        let part = || fs::read_to_string(homes.boxed(PART)).unwrap();
        assert!(part().starts_with(r#"const OUTSIDE = {"model":"grok","provider":"xai"};"#));
        let own = r#"{"defaultProvider": "xai", "defaultModel": "grok",
                      "defaultThinkingLevel": "high"}"#;
        Homes::write(&homes.outside, FILE, own);
        homes.start(Host::Pi);
        let first = r#"const OUTSIDE = {"model":"grok","provider":"xai","thinking":"high"};"#;
        assert!(part().starts_with(first), "{}", part());
        // Another one was chosen in the box: nothing more to say.
        let other = r#"{"defaultProvider": "openai", "defaultModel": "gpt"}"#;
        Homes::write(&homes.inside, FILE, other);
        homes.start(Host::Pi);
        assert!(part().starts_with("const OUTSIDE = {};"));
        assert_eq!(read(&homes.boxed(FILE), false).unwrap()["defaultModel"], "gpt");
    }

    #[test]
    fn pi_installs_the_person_s_packages_in_the_box() {
        const FILE: &str = ".pi/agent/settings.json";
        let homes = Homes::new();
        let packages = || read(&homes.boxed(FILE), false).unwrap()["packages"].clone();
        Homes::write(&homes.outside, FILE, r#"{"packages": ["./mine", "npm:a"]}"#);
        homes.start(Host::Pi);
        assert_eq!(packages(), json!(["npm:a"]));
        // A new one outside follows.
        Homes::write(&homes.outside, FILE, r#"{"packages": ["npm:a", "npm:b"]}"#);
        homes.start(Host::Pi);
        assert_eq!(packages(), json!(["npm:a", "npm:b"]));
        // Packages chosen in the box stay.
        Homes::write(&homes.inside, FILE, r#"{"packages": ["npm:c"]}"#);
        Homes::write(&homes.outside, FILE, r#"{"packages": ["npm:d"]}"#);
        homes.start(Host::Pi);
        assert_eq!(packages(), json!(["npm:c"]));
    }

    #[test]
    fn only_plain_words_go_in() {
        for text in ["", " ", "a\nb", "$(id)", "`id`", "a\"b", "\u{1b}[31m", &"a".repeat(101)] {
            assert!(!is_words(text), "{text:?}");
        }
        for text in ["Gemini 4 Hydrogen (High)", "claude-fable-5-2[1m]", "okhsl(1 2% 3%)", "#fff"] {
            assert!(is_words(text), "{text:?}");
        }
        for name in ["", ".x", "../x", "a/b", "a b"] {
            assert!(!is_file_name(name), "{name:?}");
        }
    }

    /// OpenCode has models that run through Claude Code.
    #[test]
    fn a_model_that_needs_another_agent_is_told() {
        const SETTINGS: &str = ".config/opencode/opencode.json";
        let homes = Homes::new();
        let through = || homes.begin(Host::Opencode).through;
        assert_eq!(through(), None);
        Homes::write(&homes.outside, SETTINGS, r#"{"model": "claude-agent/opus#high"}"#);
        let opus = Some((Host::Claude, "claude-agent/opus".to_owned()));
        assert_eq!((through(), through()), (opus.clone(), opus));
        // Somebody picks another one in the box.
        let own = r#"{"recent": [{"providerID": "opencode", "modelID": "free"}]}"#;
        Homes::write(&homes.inside, ".local/state/opencode/model.json", own);
        assert_eq!(through(), None);
        // Here it is only one of those used before.
        let homes = Homes::new();
        Homes::write(&homes.outside, SETTINGS, r#"{"model": "xai/grok"}"#);
        let known = r#"{"recent": [{"providerID": "claude-agent", "modelID": "opus"}]}"#;
        Homes::write(&homes.outside, ".local/state/opencode/model.json", known);
        assert_eq!(homes.begin(Host::Opencode).through, None);
    }
}
