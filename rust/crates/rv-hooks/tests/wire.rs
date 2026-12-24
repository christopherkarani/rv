//! The recorded exchanges in `Tests/RVHooksTests/Fixtures`.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic)]

use rv_core::{CallKind, Host, RuleId, Severity, Stop};
use rv_hooks::{Request, codec};

#[test]
fn claude_requests_are_read() {
    let codec = codec(Host::Claude);
    for case in rv_testkit::wire_cases(Host::Claude) {
        let request = codec.read(&case.input);
        let good = match case.name.as_str() {
            "malformed" | "allow-empty-command" => request == Request::Unreadable,
            "deny-file-env" | "allow-non-shell-read" => {
                matches!(&request, Request::Call(c) if matches!(c.kind, CallKind::Read(_)))
            }
            "allow-non-shell-write" | "allow-non-shell-edit" => {
                matches!(&request, Request::Call(c) if matches!(c.kind, CallKind::Write(_)))
            }
            "allow-non-shell-mcp" => {
                matches!(&request, Request::Call(c) if matches!(c.kind, CallKind::Other(_)))
            }
            _ => matches!(&request, Request::Call(c) if matches!(c.kind, CallKind::Shell(_))),
        };
        assert!(good, "{}: {request:?}", case.name);
    }
}

/// The first recorded card.
#[test]
fn a_claude_stop_is_the_recorded_one() {
    let stop = Stop {
        rule: Some(RuleId::fixed("core.git:reset-hard")),
        severity: Severity::Critical,
        reason: "throws away changes you haven't committed".into(),
        instead: Some("git stash".into()),
        instead_note: Some("sets them aside; git stash pop brings them back".into()),
        yours_to_run: true,
        excerpt: "git reset --hard origin/main".into(),
    };
    let reply = codec(Host::Claude).stop(&stop, Some("Chris"));
    let recorded = rv_testkit::stop_shapes(Host::Claude).unwrap();
    let first = recorded.lines().find_map(|l| l.strip_prefix("stdout ")).unwrap();
    let parse = |text: &str| serde_json::from_str::<serde_json::Value>(text).unwrap();
    assert_eq!(parse(&reply.stdout), parse(first));
    assert_eq!(reply.exit, 0);
}
