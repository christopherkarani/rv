import Foundation
import Testing
import RVDomain
@testable import RVPolicy

/// Pins the redacted bytes a `ReviewRequest` encodes (REQ-007 / CON-001).
///
/// Compile-level guarantee (cannot be a runtime test): `ReviewSanitizer` returns
/// `RedactedAction`, a type distinct from `ProposedAction`. Hard policy
/// (`ActionPolicyEngine.evaluate(action:context:policy:)`) takes a
/// `ProposedAction`, and `ReviewRequest` carries only the `RedactedAction`, so
/// evaluating hard policy on redacted input does not compile:
///
///     #if false
///     let request = ReviewRequest(action: action, context: context)
///     _ = ActionPolicyEngine.evaluate(action: request.action, context: request.context)
///     // error: cannot convert value of type 'RedactedAction' to expected
///     // argument type 'ProposedAction'
///     _ = ActionPolicyEngine.evaluate(request)   // no such overload
///     #endif
///
/// Redaction can delete the very text a deny rule matches, so policy must run
/// on the real action only.
struct ReviewRequestGoldenTests {
    private let context = ReviewContext(
        repository: RepositoryReviewContext(name: "rv", currentBranch: "main"),
        environment: EnvironmentReviewContext(labels: ["development"], isCI: false)
    )

    @Test func reviewRequest_encodedBytes_withCredential() throws {
        let action = ProposedAction.file(
            FileAction(
                fingerprint: ActionFingerprint(rawValue: "file:write:/tmp/ghp_exampletoken"),
                file: FileToolAction(kind: .write, path: FileToolPath(rawValue: "/tmp/ghp_exampletoken")),
                scope: ActionScope(workingDirectory: WorkingDirectory(validating: "/tmp/ws"))
            )
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let request = ReviewRequest(action: action, context: context)
        let data = try encoder.encode(request)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json == #"{"action":{"file":{"_0":{"effects":{"kinds":[]},"file":{"kind":"write","path":"[redacted]"},"fingerprint":"[redacted]","resources":{"filesystemScope":{"unknown":{}},"path":"[redacted]","resourceKind":"unknown"},"scope":{"workingDirectory":"\/tmp\/ws"}}}},"context":{"environment":{"isCI":false,"labels":["development"]},"metadata":{},"repository":{"currentBranch":"main","name":"rv"}}}"#)
        // Decoding re-sanitizes; that must be idempotent so round trips never drift.
        let decoded = try JSONDecoder().decode(ReviewRequest.self, from: data)
        #expect(decoded == request)
        #expect(try encoder.encode(decoded) == data)
    }
}
