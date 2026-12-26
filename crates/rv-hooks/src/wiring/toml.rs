//! Edits a TOML file, and leaves all other lines.

use serde_json::Value;
use toml_edit::{Array, DocumentMut, InlineTable, Item, Table, TableLike};

fn read(text: &str) -> Result<DocumentMut, String> {
    text.parse().map_err(|why: toml_edit::TomlError| {
        let start = why.span().map_or(0, |span| span.start);
        let line = text.get(..start).unwrap_or("").matches('\n').count() + 1;
        format!("line {line} is not TOML")
    })
}

/// Every `[table.name]`, as JSON says it.
pub(super) fn list(text: &str, table: &str) -> Result<Vec<(String, Value)>, String> {
    read(text)?;
    let all: toml::Table = text.parse().map_err(|_| "it is not TOML".to_owned())?;
    let Some(toml::Value::Table(list)) = all.get(table) else { return Ok(Vec::new()) };
    let entries = list
        .iter()
        .map(|(name, entry)| (name.clone(), serde_json::to_value(entry).unwrap_or(Value::Null)));
    Ok(entries.collect())
}

/// The text with `[table.name]` in it, in the place of an older one.
pub(super) fn add(text: &str, table: &str, name: &str, entry: &Value) -> Result<String, String> {
    let mut all = read(text)?;
    let list = all.entry(table).or_insert_with(|| {
        // Without a line of its own: `[table.name]` says it all.
        let mut table = Table::new();
        table.set_implicit(true);
        Item::Table(table)
    });
    let list = list.as_table_like_mut().ok_or_else(|| format!("{table} is not a table"))?;
    let mut new = Table::new();
    for (name, value) in entry.as_object().into_iter().flatten() {
        if let Some(value) = plain(value) {
            new.insert(name, Item::Value(value));
        }
    }
    if text.trim().is_empty() {
        new.decor_mut().set_prefix("");
    }
    list.insert(name, Item::Table(new));
    Ok(all.to_string())
}

/// The text without `[table.name]` and everything under it.
pub(super) fn cut(text: &str, table: &str, name: &str) -> Result<String, String> {
    let mut all = read(text)?;
    let Some(list) = all.get_mut(table).and_then(Item::as_table_like_mut) else {
        return Ok(text.to_owned());
    };
    // Bytes that nothing was taken out of stay as they are.
    Ok(if list.remove(name).is_some() { all.to_string() } else { text.to_owned() })
}

/// Everything in the file, as JSON says it.
pub(super) fn whole(text: &str) -> Result<Value, String> {
    read(text)?;
    let all: toml::Table = text.parse().map_err(|_| "it is not TOML".to_owned())?;
    serde_json::to_value(all).map_err(|why| why.to_string())
}

/// The text with a value under a name, or under a name in a table.
pub(super) fn set(text: &str, names: &[&str], value: &Value) -> Result<String, String> {
    let mut all = read(text)?;
    let (Some((name, tables)), Some(value)) = (names.split_last(), plain(value)) else {
        return Ok(text.to_owned());
    };
    let mut at: &mut dyn TableLike = all.as_table_mut();
    for table in tables {
        let there = at.entry(table).or_insert_with(|| Item::Table(Table::new()));
        at = there.as_table_like_mut().ok_or_else(|| format!("{table} is not a table"))?;
    }
    match at.get_mut(name).and_then(Item::as_value_mut) {
        Some(there) => {
            let around = there.decor().clone();
            *there = value;
            *there.decor_mut() = around;
        }
        None => {
            at.insert(name, Item::Value(value));
        }
    }
    Ok(all.to_string())
}

fn plain(value: &Value) -> Option<toml_edit::Value> {
    Some(match value {
        Value::Null => return None,
        Value::Bool(yes) => (*yes).into(),
        Value::Number(number) => match number.as_i64() {
            Some(whole) => whole.into(),
            None => number.as_f64()?.into(),
        },
        Value::String(text) => text.as_str().into(),
        Value::Array(all) => all.iter().filter_map(plain).collect::<Array>().into(),
        Value::Object(all) => {
            let pairs = all.iter().filter_map(|(name, value)| Some((name.as_str(), plain(value)?)));
            pairs.collect::<InlineTable>().into()
        }
    })
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    const THEIRS: &str = "# mine\nmodel = 'x'   # the good one\n\n[mcp_servers.tasks]\n\
        url = \"http://127.0.0.1:3000/mcp\"\n\n[mcp_servers.docs]\ncommand = \"npx\"\n\
        args = [\"-y\", \"docs\"]\n[mcp_servers.docs.env]\nDOCS_KEY = \"a\"\n\n[tui]\ntheme = \"dark\"\n";

    fn ours() -> Value {
        json!({"command": "/x/rv", "args": ["mcp", "serve", "codex"], "tool_timeout_sec": 600})
    }

    #[test]
    fn what_goes_in_comes_out_again() {
        for text in [THEIRS, "", "model = \"x\"", "[mcp_servers]\n", "[a]\nb = 1\n# end\n"] {
            let with = add(text, "mcp_servers", "rv2", &ours()).unwrap();
            let there = list(&with, "mcp_servers").unwrap();
            assert_eq!(there.iter().find(|(name, _)| name == "rv2").unwrap().1, ours(), "{with}");
            assert_eq!(there.len(), list(text, "mcp_servers").unwrap().len() + 1);
            // Twice is once.
            assert_eq!(add(&with, "mcp_servers", "rv2", &ours()).unwrap(), with);
            let without = cut(&with, "mcp_servers", "rv2").unwrap();
            assert_eq!(without.trim_end(), text.trim_end());
        }
    }

    #[test]
    fn a_server_goes_with_all_its_tables() {
        let docs = list(THEIRS, "mcp_servers").unwrap().remove(0);
        let entry = json!({"command": "npx", "args": ["-y", "docs"], "env": {"DOCS_KEY": "a"}});
        assert_eq!(docs, ("docs".to_owned(), entry.clone()));
        let without = cut(THEIRS, "mcp_servers", "docs").unwrap();
        assert!(!without.contains("DOCS_KEY") && without.contains("model = 'x'   # the good one"));
        assert!(without.contains("[mcp_servers.tasks]") && without.contains("[tui]"));
        let again = add(&without, "mcp_servers", "docs", &entry).unwrap();
        assert_eq!(list(&again, "mcp_servers").unwrap().len(), 2);
        assert!(list(&again, "mcp_servers").unwrap().contains(&docs));
        assert_eq!(cut(THEIRS, "mcp_servers", "nobody").unwrap(), THEIRS);
    }

    #[test]
    fn other_ways_to_write_it() {
        let inline = "mcp_servers = { tasks = { url = \"http://127.0.0.1:3000\" } }\n";
        let with = add(inline, "mcp_servers", "rv2", &ours()).unwrap();
        assert_eq!(list(&with, "mcp_servers").unwrap().len(), 2, "{with}");
        assert_eq!(
            list(&cut(&with, "mcp_servers", "rv2").unwrap(), "mcp_servers").unwrap().len(),
            1
        );
        assert!(add("mcp_servers = 1", "mcp_servers", "rv2", &ours()).is_err());
        assert_eq!(list("a = 1\nb =\n", "mcp_servers").unwrap_err(), "line 2 is not TOML");
    }
}
