import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVCLI
import RVIPC

private func pendingProposalID(home: HomeDirectory) async throws -> String {
    let store = EgressReviewRun.store(home: home)
    let rule = try #require(LiveNetworkRule(host: "api.example.com", port: 443))
    let directory = try #require(WorkingDirectory(validating: "/tmp/rv-egress-run"))
    let request = try #require(EgressProposal.request(
        id: PendingApprovalStore.makeID(), rule: rule,
        workspaceSession: WorkspaceSessionID(), workspaceDirectory: directory
    ))
    return try await store.create(request, now: Date()).id.rawValue
}

struct EgressCommandRunTests {
    @Test func approve_requiresTTY() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: false, stdoutIsTTY: false, output: out) {
            let command = try EgressApprove.parse([id])
            await #expect(throws: ExitCode(77)) { try await command.run() }
        }
        #expect(out.stderr == "✕ Only a person at a terminal can do this (stdin and stdout), so an agent cannot approve itself. Run it in your own Terminal.\n")
    }

    @Test func approve_robotRefused() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, output: out) {
            let command = try EgressApprove.parse(["--robot", id])
            await #expect(throws: ExitCode(2)) { try await command.run() }
        }
        #expect(out.stderr == "✕ --json/--robot refused.\n")
    }

    @Test func approve_authFailed() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        let out = CLIOutputCapture()
        try await withCLIProcess(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .failed, output: out
        ) {
            let command = try EgressApprove.parse([id])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await command.run() }
        }
        #expect(out.stderr == "✕ Device-owner authentication required.\n")
    }

    @Test func deny_requiresTTY() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: false, stdoutIsTTY: false, output: out) {
            let command = try EgressDeny.parse([id, "--reason", "tracker"])
            await #expect(throws: ExitCode(77)) { try await command.run() }
        }
        #expect(out.stderr == "✕ Only a person at a terminal can do this (stdin and stdout), so an agent cannot approve itself. Run it in your own Terminal.\n")
    }

    @Test func deny_robotRefused() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, output: out) {
            let command = try EgressDeny.parse(["--json", id, "--reason", "tracker"])
            await #expect(throws: ExitCode(2)) { try await command.run() }
        }
        #expect(out.stderr == "✕ --json/--robot refused.\n")
    }

    @Test func deny_authFailed() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        let out = CLIOutputCapture()
        try await withCLIProcess(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .failed, output: out
        ) {
            let command = try EgressDeny.parse([id, "--reason", "tracker"])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await command.run() }
        }
        #expect(out.stderr == "✕ Device-owner authentication required.\n")
    }

    /// No owner answer given at all: refused, and the request stays pending.
    @Test func approveAndDenyRefusedWithoutOwnerAuth() async throws {
        let home = try isolatedHome()
        let id = try await pendingProposalID(home: home)
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true) {
            await #expect(throws: ExitCode(EX_NOPERM)) { try await EgressApprove.parse([id]).run() }
            await #expect(throws: ExitCode(EX_NOPERM)) {
                try await EgressDeny.parse([id, "--reason", "nope"]).run()
            }
        }
        let pending = try await EgressReviewRun.store(home: home).list(now: Date())
        #expect(pending.map(\.id.rawValue) == [id])
    }

    @Test func approve_missingHomeStillExit1() async throws {
        let out = CLIOutputCapture()
        try await withCLIProcess(environment: [:], stdinIsTTY: true, stdoutIsTTY: true, output: out) {
            let command = try EgressApprove.parse(["abc"])
            await #expect(throws: ExitCode(1)) { try await command.run() }
        }
        #expect(out.stderr == "✕ HOME is not set, so rv cannot find its folder.\n")
    }
}
