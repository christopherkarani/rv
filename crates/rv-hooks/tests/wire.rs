//! Every recorded request in `rv-testkit/fixtures/hooks`, and the names the
//! agents use today.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

use std::path::PathBuf;

use rv_core::{CallKind, Deed, Host, RuleId, Stop, Takes, ToolCall};
use rv_hooks::{Request, codec};
use serde_json::{Value, json};

fn call(host: Host, sent: &Value) -> ToolCall {
    match codec(host).read(sent.to_string().as_bytes()) {
        Request::Call(call) => call,
        other => panic!("{host}: {other:?} for {sent}"),
    }
}

fn kind(host: Host, sent: &Value) -> CallKind {
    call(host, sent).kind
}

/// The name of a recorded request says what is in it.
#[test]
fn recorded_requests_are_read() {
    for host in Host::ALL {
        let cases = rv_testkit::wire_cases(host);
        assert!(cases.len() >= 3, "{host}");
        for case in cases {
            let request = codec(host).read(&case.input);
            let kind = match &request {
                Request::Call(call) => Some(&call.kind),
                _ => None,
            };
            let good = match case.name.as_str() {
                "malformed" | "deny-empty-command" => request == Request::Unreadable,
                "allow-empty-command" => kind == Some(&CallKind::Shell(String::new())),
                "ignore-passive-session-start" => request == Request::NotForUs,
                "ignore-other-tool" | "allow-non-shell-mcp" => {
                    matches!(kind, Some(CallKind::Other(_)))
                }
                "allow-non-shell-write" | "allow-non-shell-edit" => {
                    matches!(kind, Some(CallKind::WriteText { .. } | CallKind::Write(_)))
                }
                "deny-file-env" | "deny-file-ssh" | "read-secret-file" | "allow-non-shell-read" => {
                    matches!(kind, Some(CallKind::Read(_)))
                }
                "deny-git-reset-hard" | "deny-reason-is-one-line" => {
                    kind == Some(&CallKind::Shell("git reset --hard".to_owned()))
                }
                "deny-indeterminate-oversize" => matches!(kind, Some(CallKind::Shell(_))),
                "allow-medium-stash-drop" => {
                    kind == Some(&CallKind::Shell("git stash drop".to_owned()))
                }
                "allow-git-status" | "allow-legacy-run-terminal-cmd" => {
                    kind == Some(&CallKind::Shell("git status".to_owned()))
                }
                other => panic!("{host}: a new recorded request: {other}"),
            };
            assert!(good, "{host}: {}: {request:?}", case.name);
        }
    }
}

/// What lets a call run is recorded byte for byte, and a stop has the same
/// words and the same exit code.
#[test]
fn recorded_answers_are_given() {
    let stop = Stop {
        rule: Some(RuleId::fixed("git/discard-changes")),
        reason: "throws away changes you haven't committed".into(),
        instead: None,
        instead_note: None,
        yours_to_run: true,
        excerpt: "git reset --hard".into(),
        deed: Deed::Run,
        names: Vec::new(),
    };
    for host in Host::ALL {
        for case in rv_testkit::wire_cases(host) {
            let Some(stdout) = &case.stdout else { continue };
            let runs = case.name.starts_with("allow") || case.name.starts_with("ignore");
            let reply = if runs { codec(host).run() } else { codec(host).stop(&stop, None) };
            assert_eq!(i32::from(reply.exit), case.exit.unwrap(), "{host}: {}", case.name);
            if runs {
                assert_eq!(reply.stdout, stdout.trim_end(), "{host}: {}", case.name);
            } else if case.name == "deny-git-reset-hard" {
                assert_eq!(said(&reply.stdout), said(stdout), "{host}: {}", case.name);
                assert_eq!(reply.stderr, case.stderr.unwrap_or_default().trim_end(), "{host}");
            }
        }
    }
}

/// What the model is told.
fn said(answer: &str) -> String {
    let answer: Value = serde_json::from_str(answer).unwrap();
    let nested = answer.pointer("/hookSpecificOutput/permissionDecisionReason");
    let text = nested.or(answer.get("reason")).or(answer.get("agent_message"));
    text.unwrap().as_str().unwrap().to_owned()
}

/// The formats as the agents send them today, where the recordings are older.
#[test]
fn todays_names() {
    let shell = |command: &str| CallKind::Shell(command.to_owned());
    let read = |path: &str| CallKind::Read(PathBuf::from(path));

    // Antigravity renamed its file tools and their arguments.
    let agy = |name: &str, args: Value| json!({"toolCall": {"name": name, "args": args}});
    assert_eq!(
        kind(Host::Antigravity, &agy("read_file", json!({"Path": "/w/.env"}))),
        read("/w/.env")
    );
    let edit = json!({"Path": "/w/a", "Target": "x", "Replacement": "y"});
    assert_eq!(
        kind(Host::Antigravity, &agy("edit_file", edit)),
        CallKind::WriteText { paths: vec!["/w/a".into()], text: "y\n".to_owned() }
    );

    // Cursor asks about files under a name of its own, and about shells twice.
    let event =
        json!({"hook_event_name": "beforeReadFile", "file_path": "/w/.env", "content": "x"});
    assert_eq!(kind(Host::Cursor, &event), read("/w/.env"));
    let tool = json!({"hook_event_name": "preToolUse", "tool_name": "Shell",
                      "tool_input": {"command": "ls"}, "workspace_roots": ["/w"]});
    assert_eq!(kind(Host::Cursor, &tool), shell("ls"));
    assert_eq!(call(Host::Cursor, &tool).cwd, Some("/w".into()));

    // Grok reads Claude's settings, and may ask through Claude's line.
    let grok = json!({"hookEventName": "pre_tool_use", "toolName": "run_terminal_command",
                      "toolInput": {"command": "ls"}, "cwd": "/w", "sessionId": "s"});
    assert_eq!(kind(Host::Claude, &grok), shell("ls"));

    // Hermes and OpenClaw type into a shell they started before.
    let process = |input: Value| json!({"tool_name": "process", "tool_input": input});
    let typed = process(json!({"action": "submit", "session_id": "1", "data": "git status"}));
    assert_eq!(kind(Host::Hermes, &typed), shell("git status"));
    let looks = process(json!({"action": "poll", "session_id": "1"}));
    assert_eq!(kind(Host::Openclaw, &looks), CallKind::Other("process".to_owned()));
    // Antigravity too.
    let task = |args: Value| json!({"toolCall": {"name": "manage_task", "args": args}});
    let typed = task(json!({"Action": "send_input", "TaskId": "1", "Input": "git status\n"}));
    assert_eq!(kind(Host::Antigravity, &typed), shell("git status\n"));
    let looks = task(json!({"Action": "status", "TaskId": "1"}));
    assert_eq!(kind(Host::Antigravity, &looks), CallKind::Other("manage_task".to_owned()));

    // Codex names every file in one patch.
    let patch = "*** Begin Patch\n*** Update File: a.rs\n*** Move to: b.rs\n@@\n-old\n+new\n\
                 *** Delete File: c.rs\n*** Add File: .env\n+K=1\n*** End Patch";
    let codex = json!({"tool_name": "apply_patch", "tool_input": {"command": patch}});
    assert_eq!(
        kind(Host::Codex, &codex),
        CallKind::WriteText {
            paths: ["a.rs", "b.rs", "c.rs", ".env"].map(PathBuf::from).to_vec(),
            text: "new\nK=1\n".to_owned(),
        }
    );

    // Hermes runs Python; OpenClaw sets variables beside the command.
    let python = json!({"toolName": "execute_code", "args": {"code": "print('hi')"}});
    assert_eq!(kind(Host::Hermes, &python), shell(r"python3 -c 'print('\''hi'\'')'"));
    let exec = json!({"toolName": "exec", "params": {"command": "ls", "env": {"A": "b c"}}});
    assert_eq!(kind(Host::Openclaw, &exec), shell("export A='b c'; ls"));
    let script = json!({"toolName": "exec", "toolKind": "code_mode_exec", "params": {"code": "1"}});
    assert_eq!(kind(Host::Openclaw, &script), CallKind::Other("exec".to_owned()));
}

/// What `rv undo` keeps for an agent's own file tools. An edit shows what it
/// changes, and the agent can take it back.
#[test]
fn files_that_go_as_a_whole() {
    let takes = |host: Host, tool: &str, input: Value| {
        call(host, &json!({"tool_name": tool, "tool_input": input, "cwd": "/w"})).takes
    };
    let of = |deleted: &[&str], replaced: &[&str]| Takes {
        deleted: deleted.iter().map(PathBuf::from).collect(),
        replaced: replaced.iter().map(PathBuf::from).collect(),
    };
    let write = json!({"file_path": "/w/a", "content": "x"});
    assert_eq!(takes(Host::Claude, "Write", write), of(&[], &["/w/a"]));
    let long = "x\n".repeat(30);
    for (host, tool, edit, cuts) in [
        (Host::Claude, "Edit", json!({"old_string": "x", "new_string": "y"}), false),
        (Host::Claude, "Edit", json!({"old_string": "x", "new_string": ""}), true),
        (Host::Claude, "Edit", json!({"old_string": long, "new_string": "y"}), true),
        (Host::Claude, "Edit", json!({"old_string": "x", "new_string": long}), false),
        (Host::Claude, "MultiEdit", json!({"edits": [{"old_string": "x"}]}), true),
        (Host::Opencode, "edit", json!({"oldString": "x", "newString": ""}), true),
        (Host::Pi, "edit", json!({"edits": [{"oldText": "x", "newText": "y"}]}), false),
    ] {
        let mut edit = edit;
        edit["file_path"] = "/w/a".into();
        let want = if cuts { of(&[], &["/w/a"]) } else { Takes::default() };
        assert_eq!(takes(host, tool, edit.clone()), want, "{tool} {edit}");
    }
    assert_eq!(takes(Host::Cursor, "Delete", json!({"path": "/w/a"})), of(&["/w/a"], &[]));
    assert_eq!(takes(Host::Claude, "Read", json!({"file_path": "/w/a"})), Takes::default());
    let patch = "*** Begin Patch\n*** Update File: a\n*** Move to: b\n@@\n-x\n+y\n\
                 *** Update File: c\n@@\n-x\n+y\n*** Delete File: d\n*** Add File: e\n+z\n";
    let patch = json!({"command": patch});
    assert_eq!(takes(Host::Codex, "apply_patch", patch), of(&["a", "d"], &["b", "e"]));
    for (gone, cuts) in [("-x\n", false), ("-x\n-x\n-x\n-x\n-x\n", true)] {
        let patch = format!("*** Begin Patch\n*** Update File: a\n@@\n y\n{gone}*** End Patch");
        let want = if cuts { of(&[], &["a"]) } else { Takes::default() };
        assert_eq!(takes(Host::Codex, "apply_patch", json!({"command": patch})), want);
    }
}

/// Claude asks before it takes up a project's changed settings.
#[test]
fn changed_settings() {
    let read = |source: &str, file: Option<&str>| {
        let sent = json!({
            "session_id": "s1", "cwd": "/w", "hook_event_name": "ConfigChange",
            "source": source, "file_path": file,
        });
        codec(Host::Claude).read(sent.to_string().as_bytes())
    };
    let file = |request: Request| match request {
        Request::Settings(ToolCall { cwd, kind: CallKind::Write(files), .. }) => {
            assert_eq!(cwd, Some("/w".into()));
            files
        }
        other => panic!("{other:?}"),
    };
    let project = "/w/.claude/settings.json";
    assert_eq!(file(read("project_settings", Some(project))), [PathBuf::from(project)]);
    let usual = PathBuf::from(".claude/settings.local.json");
    assert_eq!(file(read("local_settings", None)), [usual]);
    for source in ["user_settings", "policy_settings", "skills"] {
        assert_eq!(read(source, Some("/x")), Request::NotForUs);
    }
}

/// A search that prints lines is the `rg` that prints them. One that lists
/// names shows nothing.
#[test]
fn searches() {
    let ask = |host, tool: &str, input: Value| {
        kind(host, &json!({"tool_name": tool, "tool_input": input}))
    };
    let names = [
        ("Glob", json!({"pattern": "**/.env*"})),
        ("LS", json!({"path": "/home/ann/.ssh"})),
        ("Grep", json!({"pattern": "x", "path": "/w"})),
        ("Grep", json!({"pattern": "x", "output_mode": "count"})),
    ];
    for (tool, input) in names {
        assert_eq!(ask(Host::Claude, tool, input), CallKind::Other(tool.to_owned()));
    }
    let content =
        json!({"pattern": "it's", "glob": ".env*", "path": "~/a", "output_mode": "content"});
    assert_eq!(
        ask(Host::Claude, "Grep", content),
        CallKind::Shell(r"rg -n --hidden -g '.env*' -e 'it'\''s' -- ~'/a'".to_owned())
    );
    assert_eq!(
        ask(Host::Pi, "grep", json!({"pattern": "x"})),
        CallKind::Shell("rg -n --hidden -e 'x' -- '.'".to_owned())
    );
}

/// Models misspell tools and agents forgive it, so rv does too. A tool of an
/// MCP server is not the agent's own.
#[test]
fn spellings() {
    for name in ["bash", "BASH", "run_command", "RunCommand", "run-command"] {
        let sent = json!({"tool_name": name, "tool_input": {"command": "ls"}});
        assert_eq!(kind(Host::Claude, &sent), CallKind::Shell("ls".to_owned()), "{name}");
    }
    let mcp = json!({"tool_name": "mcp__shell__bash", "tool_input": {"command": "ls"}});
    assert!(matches!(kind(Host::Claude, &mcp), CallKind::Other(_)));
    let written_as_text = json!({"tool_name": "Bash", "tool_input": "{\"command\": \"ls\"}"});
    assert_eq!(kind(Host::Claude, &written_as_text), CallKind::Shell("ls".to_owned()));
    let words = json!({"tool_name": "shell", "tool_input": {"command": ["bash", "-c", "a b"]}});
    assert_eq!(kind(Host::Codex, &words), CallKind::Shell("'bash' '-c' 'a b'".to_owned()));
    for (path, wanted) in [("@.env", ".env"), ("file:///w/%2Eenv", "/w/.env"), ("@a%b", "a%b")] {
        let sent = json!({"toolName": "read", "params": {"path": path}});
        assert_eq!(kind(Host::Openclaw, &sent), CallKind::Read(wanted.into()), "{path}");
    }
}

/// Claude's skills hold commands, which it asks about under another name.
#[test]
fn a_command_in_a_skill() {
    let sent = json!({
        "session_id": "s1", "cwd": "/w", "hook_event_name": "PreSkillShellCommand",
        "command_name": "check", "command_source": "project", "invoked_by": "user",
        "tool_name": "Bash", "tool_input": {"command": "git status"},
    });
    assert_eq!(kind(Host::Claude, &sent), CallKind::Shell("git status".to_owned()));
}

/// The folder decides what counts as inside the project.
#[test]
fn folders() {
    let folder = |input: Value| {
        call(Host::Codex, &json!({"tool_name": "Bash", "tool_input": input, "cwd": "/w"})).cwd
    };
    assert_eq!(folder(json!({"command": "ls"})), Some("/w".into()));
    assert_eq!(folder(json!({"command": "ls", "workdir": "/x"})), Some("/x".into()));
    assert_eq!(folder(json!({"command": "ls", "workdir": "sub"})), Some("/w/sub".into()));
    assert_eq!(folder(json!({"command": "ls", "workdir": "~/x"})), None);
}

/// A call rv judges and cannot read stops; an event that is no call runs.
#[test]
fn unreadable() {
    for sent in [
        json!([]),
        json!({}),
        json!({"hook_event_name": "PreToolUse"}),
        json!({"hook_event_name": "PreSkillShellCommand"}),
        json!({"tool_name": "Bash", "tool_input": {}}),
        json!({"tool_name": "Bash", "tool_input": {"command": 7}}),
        json!({"tool_name": "Read", "tool_input": {"where": ".env"}}),
        json!({"tool_name": "apply_patch", "tool_input": {"command": "no files here"}}),
    ] {
        for host in Host::ALL {
            let request = codec(host).read(sent.to_string().as_bytes());
            assert_eq!(request, Request::Unreadable, "{host}: {sent}");
        }
    }
    for event in ["SessionStart", "session_start", "stop"] {
        let sent = json!({"hook_event_name": event, "cwd": "/w"});
        assert_eq!(codec(Host::Claude).read(sent.to_string().as_bytes()), Request::NotForUs);
    }
    let after = json!({"hook_event_name": "PostToolUse", "tool_name": "Bash",
                       "tool_input": {"command": "ls"}});
    assert_eq!(codec(Host::Claude).read(after.to_string().as_bytes()), Request::NotForUs);
}

/// The agent waits for rv, and not for ever.
#[test]
fn a_patch_with_many_files_is_read_in_time() {
    let files = (0..50_000).map(|file| format!("*** Update File: src/{file}.ts\n-a\n+b\n"));
    let patch = format!("*** Begin Patch\n{}*** End Patch", files.collect::<String>());
    let sent = json!({"tool_name": "apply_patch", "tool_input": {"command": patch}});
    let start = std::time::Instant::now();
    let call = call(Host::Codex, &sent);
    assert!(start.elapsed().as_secs() < 5, "{:?}", start.elapsed());
    assert_eq!(call.takes, Takes::default());
}

#[test]
fn each_part_of_a_patch_counts_for_its_own_file() {
    let gone = "-one\n-two\n-three\n-four\n-five\n-six\n";
    let patch = format!(
        "*** Begin Patch\n*** Update File: a.ts\n*** Update File: b.ts\n@@\n{gone}\
         *** Update File: c.ts\n@@\n-x\n+y\n*** Update File: c.ts\n@@\n{gone}*** End Patch"
    );
    let sent = json!({"tool_name": "apply_patch", "tool_input": {"command": patch}});
    let replaced = call(Host::Codex, &sent).takes.replaced;
    assert_eq!(replaced, [PathBuf::from("b.ts"), PathBuf::from("c.ts")]);
}

#[test]
fn a_file_ends_only_where_the_next_one_begins() {
    let gone = "-one\n-two\n-three\n-four\n-five\n-six\n";
    for before in [" ***bold***\n", " one\n-a\n+b\n*** End of File\n@@\n"] {
        let patch =
            format!("*** Begin Patch\n*** Update File: a.md\n@@\n{before}{gone}*** End Patch");
        let sent = json!({"tool_name": "apply_patch", "tool_input": {"command": patch}});
        let replaced = call(Host::Codex, &sent).takes.replaced;
        assert_eq!(replaced, [PathBuf::from("a.md")], "{before}");
    }
}

/// Agents rename their tools. A new name with a command is told, and nothing
/// is made of one that is no shell.
#[test]
fn tools_that_rv_does_not_know() {
    let ask = |tool: &str, input: Value| {
        let sent = json!({"hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": input});
        rv_hooks::heard::unknown_tool(sent.to_string().as_bytes())
    };
    for (tool, input) in [
        ("NewShell", json!({"command": "ls"})),
        ("run_things", json!({"cmd": ["ls", "-l"]})),
        ("put", json!({"path": "a", "content": "x"})),
    ] {
        assert_eq!(ask(tool, input).as_deref(), Some(tool));
        assert!(!rv_hooks::heard::knows_tool(tool));
    }
    for (tool, input) in [
        ("Bash", json!({"command": "ls"})),
        ("apply_patch", json!({"command": "x"})),
        ("Glob", json!({"pattern": "*", "path": "a"})),
        ("WebFetch", json!({"url": "x", "prompt": "y"})),
        ("Skill", json!({"command": "pdf"})),
        ("Task", json!({"prompt": "x", "command": "/review"})),
        ("mcp__shell__start", json!({"command": "ls"})),
        ("rv_shell__start", json!({"command": "ls"})),
        ("New", json!({"command": {"a": 1}})),
    ] {
        assert_eq!(ask(tool, input), None, "{tool}");
    }
    let nested = json!({"toolCall": {"name": "do_it", "args": {"CommandLine": "ls"}}});
    let nested = rv_hooks::heard::unknown_tool(nested.to_string().as_bytes());
    assert_eq!(nested.as_deref(), Some("do_it"));
}
