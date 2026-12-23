import Foundation
import RVDomain

/// The operator-facing detail that travels with `workspaceControlCode`.
func workspaceControlDetail(_ error: WorkspaceSessionError) -> String? {
    if case .publishRejected(let image, let reason) = error {
        return reason.isEmpty ? image : image + workspacePublishRejectedSeparator + reason
    }
    // What the host could not do, for `rv box --verbose`: a generic
    // "invalid request" otherwise hides which step refused.
    switch error {
    // A fixed word, not the error's text: rv box reads it back
    // (`BoxStartFailure.neverCheckedIn`).
    case .apply(.seatbeltNotEstablished):
        return "apply(seatbeltNotEstablished)"
    case .apply, .cleanupFailed, .preparationFailed, .notAcceptingRuntime:
        return String(String(describing: error).prefix(240))
    default:
        return nil
    }
}

/// Joins the retained image path and the reason in a `publishRejected`
/// detail. Control characters are stripped on the wire, so it is printable;
/// the image path is generated under the temp directory and never holds it.
/// The image comes first so the wire bound truncates only the reason.
let workspacePublishRejectedSeparator = " :: "

/// Splits a `publishRejected` detail into the image path and the reason.
func workspacePublishRejectedDetail(_ detail: String?) -> (image: String, reason: String) {
    guard let detail else { return ("", "") }
    guard let range = detail.range(of: workspacePublishRejectedSeparator) else { return (detail, "") }
    return (String(detail[..<range.lowerBound]), String(detail[range.upperBound...]))
}
