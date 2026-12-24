import Foundation
import Synchronization
import Testing
import RVDomain
@testable import RVHooks

@Test func piDecode_hostAskSpendIsIgnoredShellCase() {
    // Step 8B: the host spend attestation is ignored; legacy spend
    // envelopes decode as ordinary shell requests.
    let stdin = """
    {"toolName":"bash","cwd":"/tmp/ws","input":{"command":"git reset --hard"},"hostAsk":"spend"}
    """
    let outcome = PiHostCodec().decode(stdin)
    #expect(
        outcome == .request(
            .shell(
                host: .pi,
                command: ShellCommand(rawValue: "git reset --hard"),
                cwd: wd("/tmp/ws"),
                session: nil
            )
        )
    )
    guard case .request(let request) = outcome else {
        Issue.record("expected .request for Pi spend envelope")
        return
    }
    switch request {
    case .shell(_, let command, let cwd, _):
        #expect(command.rawValue == "git reset --hard")
        #expect(cwd == wd("/tmp/ws"))
    case .file:
        Issue.record("expected .shell, not a file request")
    }
}
