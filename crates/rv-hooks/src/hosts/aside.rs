//! What a request says beside the call that the guard judges.

use rv_core::Host;
use serde_json::Value;

use super::request::{Fields, PATHS, Parsed, field, head, parse, patch, place, plain, text, tool};
use crate::heard::{Aside, Written};

/// How many files of one call are told. The log keeps no more.
const MOST_FILES: usize = 200;

const OLD: [&str; 5] = ["oldstring", "oldtext", "oldstr", "targetcontent", "oldsource"];
const NEW: [&str; 5] = ["newstring", "newtext", "newstr", "replacementcontent", "newsource"];

/// `runs` is whether the call runs: one that doesn't writes nothing.
pub(super) fn read(host: Host, input: &[u8], runs: bool) -> Option<Aside> {
    let Parsed { sent, event } = parse(input)?;
    let nested = field(&sent, &["tool_call"]).and_then(Value::as_object);
    let call = text(&sent, &["tool_use_id", "tool_call_id"]);
    let call = call.or_else(|| nested.and_then(|call| text(call, &["id"])));
    let asked = text(&sent, &["last_user_input"]).map(str::to_owned);
    let (tool, input) = tool(&sent, &event);
    let written =
        input.filter(|_| runs).map(|input| written(host, tool, &input)).unwrap_or_default();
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
        "patch" | "applypatch" => patch(input).map(|patch| hunks(host, patch)).unwrap_or_default(),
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

/// The files that a patch writes, each with the lines that it takes out and
/// puts in. The agent waits meanwhile, so the patch is gone through once.
fn hunks(host: Host, patch: &str) -> Vec<Written> {
    let mut all: Vec<Written> = Vec::new();
    let mut is_told = false;
    for line in patch.lines() {
        if line.starts_with("*** ") {
            // Where it moves to belongs to the file before it.
            let Some((what, file)) = head(line).filter(|(what, _)| what != "moveto") else {
                continue;
            };
            is_told = what != "deletefile";
            if is_told {
                if all.len() == MOST_FILES {
                    break;
                }
                let edits = vec![(String::new(), String::new())];
                all.push(Written { path: place(host, file), edits, is_whole: false });
            }
            continue;
        }
        let edits = all.last_mut().filter(|_| is_told).and_then(|file| file.edits.last_mut());
        let Some((old, new)) = edits else { continue };
        let (into, line) = match line.split_at_checked(1) {
            Some(("-", rest)) => (old, rest),
            Some(("+", rest)) => (new, rest),
            _ => continue,
        };
        into.push_str(line);
        into.push('\n');
    }
    all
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
        let aside = super::read(Host::Codex, sent.to_string().as_bytes(), true).unwrap();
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
        let aside = super::read(Host::Claude, sent.to_string().as_bytes(), true).unwrap();
        assert_eq!(aside.written[0].edits.len(), 2);
        assert!(!aside.written[0].is_whole);
    }

    #[test]
    fn a_patch_with_many_files_takes_no_time() {
        let files = (0..50_000).map(|file| format!("*** Update File: src/{file}.ts\n-a\n+b\n"));
        let patch = format!("*** Begin Patch\n{}*** End Patch", files.collect::<String>());
        let sent = serde_json::json!({
            "tool_name": "apply_patch", "tool_use_id": "c1", "tool_input": { "command": patch },
        });
        let sent = sent.to_string();
        let start = std::time::Instant::now();
        let aside = super::read(Host::Codex, sent.as_bytes(), true).unwrap();
        assert!(start.elapsed().as_secs() < 2, "{:?}", start.elapsed());
        assert_eq!(aside.written.len(), MOST_FILES);
        let last = aside.written.last().unwrap();
        assert_eq!(last.edits, [("a\n".to_owned(), "b\n".to_owned())]);

        let stopped = super::read(Host::Codex, sent.as_bytes(), false).unwrap();
        assert_eq!((stopped.call.as_deref(), stopped.written.len()), (Some("c1"), 0));
    }

    #[test]
    fn a_file_that_moves_or_goes_keeps_its_lines_to_itself() {
        let patch = "*** Begin Patch\n*** Update File: a.ts\n*** Move to: b.ts\n-one\n+two\n\
                     *** Delete File: c.ts\n-gone\n*** End Patch";
        let told = hunks(Host::Codex, patch);
        assert_eq!(told.len(), 1);
        assert_eq!(told[0].path.to_str(), Some("a.ts"));
        assert_eq!(told[0].edits, [("one\n".to_owned(), "two\n".to_owned())]);
    }
}
