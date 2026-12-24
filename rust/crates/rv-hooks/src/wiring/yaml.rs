//! Hermes' `config.yaml`: the names under `plugins: enabled:`.
//!
//! Only the plain way of writing it is edited. For anything else rv says
//! which command of Hermes does it, and leaves the file alone.

/// Whether a plugin is on.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum State {
    On,
    Off,
    /// Under `disabled:`, which wins.
    Disabled,
}

struct Found<'a> {
    lines: Vec<&'a str>,
    /// The line with `plugins:`.
    plugins: Option<usize>,
    /// The line with `enabled:`, the space before it, and what follows it.
    enabled: Option<(usize, &'a str, &'a str)>,
    disabled: Option<(usize, &'a str, &'a str)>,
    /// How far what is under `plugins:` is indented.
    indent: Option<&'a str>,
}

fn indent(line: &str) -> &str {
    line.get(..line.len() - line.trim_start_matches(' ').len()).unwrap_or("")
}

/// Without a comment at its end.
fn bare(text: &str) -> &str {
    let text = text.trim();
    if text.starts_with('#') {
        return "";
    }
    text.find(" #").and_then(|at| text.get(..at)).unwrap_or(text).trim_end()
}

fn is_blank(line: &str) -> bool {
    bare(line).is_empty()
}

fn find(text: &str) -> Result<Found<'_>, String> {
    let lines: Vec<&str> = text.split_inclusive('\n').collect();
    let mut found = Found { lines, plugins: None, enabled: None, disabled: None, indent: None };
    for (at, line) in found.lines.iter().enumerate() {
        if is_blank(line) {
            continue;
        }
        let space = indent(line);
        let Some((name, value)) = line.trim().split_once(':') else { continue };
        if space.is_empty() {
            if found.plugins.is_some() && !line.starts_with("- ") {
                break;
            }
            if name.trim_matches(['"', '\'']) == "plugins" {
                if !bare(value).is_empty() {
                    return Err("its plugins are written in a way rv does not edit".to_owned());
                }
                found.plugins = Some(at);
            }
        } else if found.plugins.is_some() {
            let own = *found.indent.get_or_insert(space);
            match name {
                "enabled" if own == space => found.enabled = Some((at, space, value)),
                "disabled" if own == space => found.disabled = Some((at, space, value)),
                _ => {}
            }
        }
    }
    Ok(found)
}

/// The names in a list, and the line after its last one. `None` for a list
/// written in a way this module does not know.
fn names<'a>(
    found: &Found<'a>,
    list: (usize, &'a str, &'a str),
) -> Option<(Vec<&'a str>, usize, &'a str)> {
    let (at, space, value) = list;
    let value = bare(value);
    let name = |text: &'a str| bare(text).trim_matches(['"', '\'']);
    if !value.is_empty() {
        let inside = value.strip_prefix('[')?.strip_suffix(']')?;
        let all = inside.split(',').map(name).filter(|name| !name.is_empty()).collect();
        return Some((all, at, ""));
    }
    let (mut all, mut end, mut own) = (Vec::new(), at + 1, None);
    for (at, line) in found.lines.iter().enumerate().skip(at + 1) {
        if is_blank(line) {
            continue;
        }
        let Some(item) = line.trim_start().strip_prefix("- ") else { break };
        if indent(line).len() < space.len() || own.is_some_and(|own| own != indent(line)) {
            break;
        }
        own = Some(indent(line));
        all.push(name(item));
        end = at + 1;
    }
    Some((all, end, own.unwrap_or("")))
}

pub(super) fn state(text: &str, plugin: &str) -> Result<State, String> {
    let found = find(text)?;
    let holds = |list: Option<(usize, &str, &str)>| match list {
        None => Ok(false),
        Some(list) => match names(&found, list) {
            Some((all, ..)) => Ok(all.contains(&plugin)),
            None => Err("its plugins are written in a way rv does not edit".to_owned()),
        },
    };
    Ok(if holds(found.disabled)? {
        State::Disabled
    } else if holds(found.enabled)? {
        State::On
    } else {
        State::Off
    })
}

/// The text with a plugin turned on.
pub(super) fn add(text: &str, plugin: &str) -> Result<String, String> {
    let found = find(text)?;
    let newline = if text.contains("\r\n") { "\r\n" } else { "\n" };
    let mut lines: Vec<String> = found.lines.iter().map(|line| (*line).to_owned()).collect();
    if let Some(last) = lines.last_mut().filter(|last| !last.ends_with('\n')) {
        last.push_str(newline);
    }
    let Some(plugins) = found.plugins else {
        lines.push(format!("plugins:{newline}  enabled:{newline}    - {plugin}{newline}"));
        return Ok(lines.concat());
    };
    let Some(enabled) = found.enabled else {
        let space = found.indent.unwrap_or("  ");
        lines.insert(
            plugins + 1,
            format!("{space}enabled:{newline}{space}{space}- {plugin}{newline}"),
        );
        return Ok(lines.concat());
    };
    let Some((all, end, own)) = names(&found, enabled) else {
        return Err("its plugins are written in a way rv does not edit".to_owned());
    };
    let (at, space, value) = enabled;
    if bare(value).is_empty() {
        let own = if all.is_empty() { format!("{space}  ") } else { own.to_owned() };
        lines.insert(end, format!("{own}- {plugin}{newline}"));
    } else if let Some(line) = lines.get_mut(at) {
        let more = if all.is_empty() { plugin.to_owned() } else { format!(", {plugin}") };
        if let Some(close) = line.rfind(']') {
            line.insert_str(close, &more);
        }
    }
    Ok(lines.concat())
}

/// The text without a plugin among the ones turned on.
pub(super) fn cut(text: &str, plugin: &str) -> Result<String, String> {
    let found = find(text)?;
    let Some(enabled) = found.enabled else { return Ok(text.to_owned()) };
    let Some((all, end, _)) = names(&found, enabled) else {
        return Err("its plugins are written in a way rv does not edit".to_owned());
    };
    if !all.contains(&plugin) {
        return Ok(text.to_owned());
    }
    let mut lines: Vec<String> = found.lines.iter().map(|line| (*line).to_owned()).collect();
    let (at, _, value) = enabled;
    if bare(value).is_empty() {
        let is_ours = |line: &String| {
            let item = line.trim_start().strip_prefix("- ").unwrap_or("");
            bare(item).trim_matches(['"', '\'']) == plugin
        };
        let ours = (at + 1..end).find(|at| lines.get(*at).is_some_and(is_ours));
        ours.map(|at| lines.remove(at));
    } else if let Some(line) = lines.get_mut(at) {
        for written in [format!(", {plugin}"), format!("{plugin}, "), plugin.to_owned()] {
            if let Some(start) = line.rfind(&written) {
                line.replace_range(start..start + written.len(), "");
                break;
            }
        }
    }
    Ok(lines.concat())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_name_goes_in_and_out() {
        for text in [
            "model: x\nplugins:\n  enabled:\n    - a\n    - b # two\n  entries: {}\nz: 1\n",
            "plugins:\n  enabled:\n  - a\n  - b\n",
            "plugins:\n    enabled: [a, b] # both\n    disabled: []\n",
            "# mine\nplugins:\n  enabled: []\n",
            "plugins:\n  # none yet\n  disabled:\n    - c\n  enabled:\n    - a\n\n# end\nz:\n  - 1\n",
        ] {
            assert_eq!(state(text, "rv").unwrap(), State::Off, "{text}");
            let added = add(text, "rv").unwrap();
            assert_eq!(state(&added, "rv").unwrap(), State::On, "{added}");
            assert_eq!(cut(&added, "rv").unwrap(), text);
        }
    }

    #[test]
    fn what_is_missing_is_made() {
        assert_eq!(add("a: 1", "rv").unwrap(), "a: 1\nplugins:\n  enabled:\n    - rv\n");
        assert_eq!(add("", "rv").unwrap(), "plugins:\n  enabled:\n    - rv\n");
        assert_eq!(
            add("plugins:\n  entries:\n    x: 1\n", "rv").unwrap(),
            "plugins:\n  enabled:\n    - rv\n  entries:\n    x: 1\n"
        );
    }

    #[test]
    fn switched_off_is_seen() {
        let text = "plugins:\n  enabled: [rv]\n  disabled:\n    - rv\n";
        assert_eq!(state(text, "rv").unwrap(), State::Disabled);
        for text in ["plugins: {enabled: [a]}\n", "plugins:\n  enabled: *names\n"] {
            assert!(add(text, "rv").is_err(), "{text}");
        }
    }
}
