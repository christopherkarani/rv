import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
import RVDomain
import RVIPC
import RVPolicy
import RVPresentation
@testable import RVCLI

struct PacksInfoTests {
    @Test func unknownPackNamesItOnStderr() async throws {
        let home = try isolatedHome()
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, output: out) {
            let command = try Packs.Info.parse(["nope"])
            await #expect(throws: ExitCode(1)) {
                try await command.run()
            }
        }
        #expect(out.stderr == "unknown pack id: nope (rv packs lists every pack)\n")
        #expect(out.stdout.isEmpty)
    }
}

/// Every owner-check refusal exits EX_NOPERM with one stderr line and no
/// usage banner.
struct OwnerRefusalExitTests {
    /// G6: adding protection asks nobody; turning a pack off still needs
    /// the owner and refuses with EX_NOPERM.
    @Test func packsDisableRefusesWithNoPerm_enableNeedsNoOwner() async throws {
        let home = try isolatedHome()
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, stdinIsTTY: true, stdoutIsTTY: true, output: out) {
            let enable = try Packs.Enable.parse(["core.git"])
            try await enable.run()
            let disable = try Packs.Disable.parse(["core.git"])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await disable.run() }
        }
        #expect(out.stderr == "✕ Disable packs core.git needs owner authentication, which was not given.\n")
        #expect(out.stderr.contains("Usage") == false)
    }

    @Test func safetyRefusesWithNoPerm() async throws {
        let home = try isolatedHome()
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, output: out) {
            let command = try Safety.parse(["strict"])
            await #expect(throws: ExitCode(EX_NOPERM)) { try await command.run() }
        }
        #expect(out.stderr == "✕ Set safety to strict needs owner authentication, which was not given.\n")
        #expect(SafetyStore(configDirectory: RVPolicyPaths.configDirectory(home: home)).loadMachine() == .normal)
    }

    @Test func checkThrowsTheRefusalForCallersThatWordItThemselves() async throws {
        try await withCLIProcess {
            await #expect(throws: OwnerConfirmation.Refused("x needs owner authentication, which was not given")) {
                try await OwnerConfirmation.check("x")
            }
        }
    }
}
