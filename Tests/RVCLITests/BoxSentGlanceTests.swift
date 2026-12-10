import Foundation
import RVHistory
import Testing
@testable import RVCLI

/// `rv box sent`: what the box sent out, from the audit rows rv keeps.
@Suite("rv box sent")
struct BoxSentGlanceTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let project = "/Users/me/app"
    static let session = "8D3F0000-0000-0000-0000-000000000001"
    static let older = "8D3F0000-0000-0000-0000-000000000002"

    static func at(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }

    static func lifecycle(_ phase: String, _ workspace: String, project: String = project, minutesAgo: Double)
        -> AuditEvent
    {
        AuditEvent(
            time: at(minutesAgo), kind: .workspace(phase), decision: .info, subject: project, workspace: workspace,
            source: "workspace-sessions.jsonl")
    }

    static func request(
        _ secret: String, upstream: String?, path: String = "/v1/chat", decision: AuditDecision = .allowed,
        refusal: String? = nil, reason: String? = nil, workspace: String = session, minutesAgo: Double,
        event: String = "request"
    ) -> AuditEvent {
        var detail = ["event": event, "method": "POST", "path": path]
        if let upstream { detail["upstream"] = upstream }
        if let refusal { detail["refusal"] = refusal }
        return AuditEvent(
            time: at(minutesAgo), kind: .secretUse, decision: decision, subject: secret, reason: reason,
            workspace: workspace.lowercased(), runtime: "R1", source: "secret-gateway", detail: detail)
    }

    static func upload(
        _ site: String, stage: String, bytes: Int?, decision: AuditDecision, workspace: String? = session,
        minutesAgo: Double
    ) -> AuditEvent {
        var detail = ["stage": stage]
        if let bytes { detail["bytes"] = String(bytes) }
        return AuditEvent(
            time: at(minutesAgo), kind: .egressUpload, decision: decision, subject: site, workspace: workspace,
            source: "upload-meter", detail: detail)
    }

    static func denied(_ host: String, minutesAgo: Double) -> AuditEvent {
        AuditEvent(
            time: at(minutesAgo), kind: .egressDenied, decision: .denied, subject: host,
            source: "egress-denials.jsonl")
    }

    static var events: [AuditEvent] {
        [
            // An older, closed session of the same project.
            lifecycle("created", older, minutesAgo: 600),
            request("OPENAI_API_KEY", upstream: "api.openai.com", workspace: older, minutesAgo: 590),
            denied("old.example:443", minutesAgo: 580),
            lifecycle("closed", older, minutesAgo: 570),
            // Another project's session, open now.
            lifecycle("created", "FFFF0000-0000-0000-0000-000000000009", project: "/Users/me/other", minutesAgo: 70),
            request("OPENAI_API_KEY", upstream: "api.openai.com", workspace: "FFFF0000-0000-0000-0000-000000000009",
                minutesAgo: 65),
            // This project's last session, still open.
            lifecycle("created", session, minutesAgo: 60),
            request("OPENAI_API_KEY", upstream: "api.openai.com", minutesAgo: 50),
            request("OPENAI_API_KEY", upstream: "api.openai.com", minutesAgo: 50, event: "forward"),
            request("OPENAI_API_KEY", upstream: "api.openai.com", decision: .denied, refusal: "outsideAllowRules",
                minutesAgo: 45),
            request("ANTHROPIC_API_KEY", upstream: "api.anthropic.com", decision: .failed, minutesAgo: 40),
            request("RV_GIT_GITHUB", upstream: "github.com", path: "/s/RV_GIT_GITHUB/acme/app.git/git-receive-pack",
                reason: "edge pass: push update refs/heads/feature in acme/app 1a2b3c4..5d6e7f8", minutesAgo: 30),
            request("RV_GIT_GITHUB", upstream: nil, path: "/acme/app.git/git-receive-pack", decision: .denied,
                refusal: "edgeStopped", reason: "rv stops this: the push rewrites main in acme/app (force-push)",
                minutesAgo: 20),
            request("RV_GH_GITHUB", upstream: "api.github.com", path: "/graphql",
                reason: "edge pass: graphql createCommitOnBranch abc", minutesAgo: 15),
            upload("paste.example", stage: "counting", bytes: 4096, decision: .info, minutesAgo: 35),
            upload("paste.example", stage: "asked", bytes: 300_000, decision: .pending, minutesAgo: 34),
            upload("paste.example", stage: "allowed", bytes: nil, decision: .allowed, minutesAgo: 33),
            upload("files.example", stage: "counting", bytes: 900, decision: .info, minutesAgo: 10),
            denied("evil.example:443", minutesAgo: 25),
            denied("evil.example:443", minutesAgo: 5),
        ]
    }

    @Test func lastSessionGroupsByKindNewestFirst() {
        let report = BoxSentGlance.report(project: Self.project, events: Self.events, scope: .lastSession, now: Self.now)
        #expect(report.sessions == 1 && report.since == Self.at(60) && report.until == nil)
        #expect(report.uploads == [
            .init(site: "files.example", bytes: 900, state: "passed", last: Self.at(10)),
            .init(site: "paste.example", bytes: 300_000, state: "allowed", last: Self.at(33)),
        ])
        // The forward row is not a second call; the other project's call is not here.
        #expect(report.calls == [
            .init(service: "api.github.com", calls: 1, refused: 0, failed: 0, keys: ["RV_GH_GITHUB"], lastRefusal: nil,
                last: Self.at(15)),
            .init(service: "api.anthropic.com", calls: 1, refused: 0, failed: 1, keys: ["ANTHROPIC_API_KEY"],
                lastRefusal: nil, last: Self.at(40)),
            .init(service: "api.openai.com", calls: 2, refused: 1, failed: 0, keys: ["OPENAI_API_KEY"],
                lastRefusal: "outsideAllowRules", last: Self.at(45)),
        ])
        #expect(report.pushes == [
            .init(repository: "acme/app", ref: "main", outcome: "refused",
                reason: "rv stops this: the push rewrites main in acme/app (force-push)", time: Self.at(20)),
            .init(repository: "acme/app", ref: "refs/heads/feature", outcome: "pushed", reason: nil, time: Self.at(30)),
        ])
        // Untagged denials inside the session's window only, apart: they
        // may be another box's.
        #expect(report.blocked.isEmpty)
        #expect(report.blockedUntagged == [.init(host: "evil.example:443", times: 2, last: Self.at(5))])
    }

    @Test func allCoversEverySessionOfTheProject() {
        let report = BoxSentGlance.report(project: Self.project, events: Self.events, scope: .all, now: Self.now)
        #expect(report.sessions == 2)
        #expect(report.calls.first { $0.service == "api.openai.com" }?.calls == 3)
        #expect(report.blockedUntagged.map(\.host) == ["evil.example:443", "old.example:443"])
    }

    @Test func noSessionSaysSo() {
        let report = BoxSentGlance.report(project: "/Users/me/none", events: Self.events, scope: .lastSession, now: Self.now)
        #expect(report.sessions == 0 && report.uploads.isEmpty && report.calls.isEmpty && report.blocked.isEmpty)
        #expect(BoxSentGlance.text(report).contains("No box session for this project"))
    }

    @Test func textShowsEachGroupAndNoValues() {
        let report = BoxSentGlance.report(project: Self.project, events: Self.events, scope: .lastSession, now: Self.now)
        let text = BoxSentGlance.text(report, timeZone: TimeZone(identifier: "UTC")!)
        for heading in ["Uploads to new sites", "API calls", "Pushes", "may be another box"] {
            #expect(text.contains(heading))
        }
        #expect(text.contains("≥ 292 KB"))
        #expect(text.contains("2 calls, 1 refused (outsideAllowRules)"))
        #expect(text.contains("feature") && text.contains("pushed"))
        #expect(text.contains("evil.example:443") && text.contains("2 times"))
        #expect(text.contains("/s/RV_GIT_GITHUB") == false)
    }

    /// Rows that name no workspace are never credited to this session by
    /// their time: another box may have run then.
    @Test func untaggedUploadsAndCallsAreNotCreditedByTime() {
        let events = [
            Self.lifecycle("created", Self.session, minutesAgo: 30),
            Self.upload("other-box.example", stage: "counting", bytes: 10, decision: .info, workspace: nil, minutesAgo: 20),
            AuditEvent(
                time: Self.at(15), kind: .secretUse, decision: .allowed, subject: "OPENAI_API_KEY", source: "secret-gateway",
                detail: ["event": "request", "upstream": "api.openai.com"]),
            Self.upload("mine.example", stage: "counting", bytes: 10, decision: .info, workspace: Self.session.lowercased(),
                minutesAgo: 10),
        ]
        let report = BoxSentGlance.report(project: Self.project, events: events, scope: .lastSession, now: Self.now)
        #expect(report.uploads.map(\.site) == ["mine.example"])
        #expect(report.calls.isEmpty)
    }

    @Test func quietSessionSaysNothingWentOut() {
        let events = [Self.lifecycle("created", Self.session, minutesAgo: 5)]
        let report = BoxSentGlance.report(project: Self.project, events: events, scope: .lastSession, now: Self.now)
        #expect(BoxSentGlance.text(report).contains("Nothing went out"))
    }

    @Test func agentTextIsEscaped() {
        let events = [
            Self.lifecycle("created", Self.session, minutesAgo: 5),
            Self.upload("x\u{1b}[2Jy.example", stage: "counting", bytes: 10, decision: .info, minutesAgo: 1),
        ]
        let report = BoxSentGlance.report(project: Self.project, events: events, scope: .lastSession, now: Self.now)
        #expect(BoxSentGlance.text(report).contains("\u{1b}") == false)
    }

    @Test func refAndRepoReading() {
        #expect(BoxSentGlance.repository(path: "/s/X/acme/app.git/git-receive-pack") == "acme/app")
        #expect(BoxSentGlance.repository(path: "/acme/app/git-receive-pack") == "acme/app")
        #expect(BoxSentGlance.repository(path: "/git-receive-pack") == nil)
        #expect(BoxSentGlance.pushedRef("waiting for your OK: push to main in acme/app (1a..2b). Approve it")?.ref == "main")
        #expect(BoxSentGlance.pushedRef("edge pass: push delete refs/heads/x in a/b 1..2")! == ("refs/heads/x", "a/b"))
        #expect(BoxSentGlance.pushedRef("upstream exited") == nil)
        #expect(BoxSentGlance.pushedRef(nil) == nil)
    }

    @Test func sentWordsParse() {
        #expect(BoxPlan.target(["sent"]) == .success(.sent([])))
        #expect(BoxPlan.target(["sent", "--all", "--json"]) == .success(.sent(["--all", "--json"])))
        #expect((try? BoxPlan.target(["sent", "--linux"]).get()) == nil)
        #expect((try? BoxPlan.target(["sent", "now"]).get()) == nil)
    }
}
