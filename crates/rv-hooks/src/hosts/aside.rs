//! What a request says beside the call that the guard judges.

use rv_core::Host;
use serde_json::Value;

use super::request::{
    Fields, PATHS, Parsed, field, parse, patch, patched, place, plain, text, tool,
};
use crate::heard::{Aside, Written};

const OLD: [&str; 5] = ["oldstring", "oldtext", "oldstr", "targetcontent", "oldsource"];
const NEW: [&str; 5] = ["newstring", "newtext", "newstr", "replacementcontent", "newsource"];

pub(super) fn read(host: Host, input: &[u8]) -> Option<Aside> {
    let Parsed { sent, event } = parse(input)?;
    let nested = field(&sent, &["tool_call"]).and_then(Value::as_object);
    let call = text(&sent, &["tool_use_id", "tool_call_id"]);
    let call = call.or_else(|| nested.and_then(|call| text(call, &["id"])));
    let asked = text(&sent, &["last_user_input"]).map(str::to_owned);
    let (tool, input) = tool(&sent, &event);
    let written = input.map(|input| written(host, tool, &input)).unwrap_or_default();
    Some(Aside { call: call.map(str::to_owned), written, asked })
}

fn written(host: Host, tool: &str, input: &Fields) -> Vec<Written> {
    let path = || text(input, &PATHS).map(|path| place(host, path));
    match plain(tool).as_str() {
        "write" | "writefile" | "writetofile" | "createfile" => {
            let new = text(input, &["content", "contents", "code_content", "file_text"]);
            let edits = vec![(String::new(), new.unwrap_or_default().to_owned())];
            path().map(|path| Written { path, edits, is_whole: true }).into_iter().collect()
        }
        "edit"
        | "editfile"
        | "multiedit"
        | "strreplace"
        | "searchreplace"
        | "notebookedit"
        | "editnotebook"
        | "replacefilecontent"
        | "multireplacefilecontent" => {
            let mut edits = Vec::new();
            edits_in(input, &mut edits);
            path().map(|path| Written { path, edits, is_whole: false }).into_iter().collect()
        }
        "patch" | "applypatch" => {
            let Some(patch) = patch(input) else { return Vec::new() };
            let named =
                patched(patch).filter(|(what, _)| what == "addfile" || what == "updatefile");
            let one = |(_, file): (String, &str)| Written {
                path: place(host, file),
                edits: hunks(patch, file),
                is_whole: false,
            };
            named.map(one).collect()
        }
        _ => Vec::new(),
    }
}

fn edits_in(fields: &Fields, found: &mut Vec<(String, String)>) {
    let of = |names: &[&str]| {
        fields.iter().find(|(name, _)| names.contains(&plain(name).as_str()))?.1.as_str()
    };
    let (old, new) = (of(&OLD), of(&NEW));
    if old.is_some() || new.is_some() {
        found.push((old.unwrap_or_default().to_owned(), new.unwrap_or_default().to_owned()));
    }
    for value in fields.values().filter_map(Value::as_array).flatten() {
        if let Value::Object(fields) = value {
            edits_in(fields, found);
        }
    }
}

/// The lines that a patch takes out of a file and puts in.
fn hunks(patch: &str, file: &str) -> Vec<(String, String)> {
    let is_head = |line: &&str| line.starts_with("*** ");
    let is_ours = |line: &&str| {
        is_head(line) && line.split_once(':').is_some_and(|(_, name)| name.trim() == file)
    };
    let lines = patch.lines().skip_while(|line| !is_ours(line)).skip(1);
    let (mut old, mut new) = (String::new(), String::new());
    for line in lines.take_while(|line| !is_head(line)) {
        let (into, line) = match line.split_at_checked(1) {
            Some(("-", rest)) => (&mut old, rest),
            Some(("+", rest)) => (&mut new, rest),
            _ => continue,
        };
        into.push_str(line);
        into.push('\n');
    }
    vec![(old, new)]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_patch_and_an_edit_name_their_lines() {
        let patch = "*** Begin Patch\n*** Update File: a.ts\n@@\n one\n-two\n+2\n+3\n\
                     *** Add File: b.ts\n+x\n*** Delete File: c.ts\n*** End Patch";
        let sent = serde_json::json!({
            "tool_name": "apply_patch", "tool_use_id": "c1", "tool_input": { "command": patch },
        });
        let aside = super::read(Host::Codex, sent.to_string().as_bytes()).unwrap();
        assert_eq!(aside.call.as_deref(), Some("c1"));
        let edits: Vec<_> =
            aside.written.iter().map(|one| (one.path.to_str(), &one.edits)).collect();
        assert_eq!(
            edits,
            [
                (Some("a.ts"), &vec![("two\n".to_owned(), "2\n3\n".to_owned())]),
                (Some("b.ts"), &vec![(String::new(), "x\n".to_owned())]),
            ]
        );
        let sent = serde_json::json!({
            "tool_name": "MultiEdit",
            "tool_input": { "file_path": "/w/a", "edits": [
                { "old_string": "a", "new_string": "b" }, { "old_string": "c", "new_string": "" },
            ] },
        });
        let aside = super::read(Host::Claude, sent.to_string().as_bytes()).unwrap();
        assert_eq!(aside.written[0].edits.len(), 2);
        assert!(!aside.written[0].is_whole);
    }
}
