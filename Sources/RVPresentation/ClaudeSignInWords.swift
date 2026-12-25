/// What rv says about Claude's own sign-in in boxes. How often Claude asks
/// depends on where boxes keep the login on this host.
package enum ClaudeSignInWords: Sendable {
    /// One login serves every box on a Mac.
    case onceForEveryBox
    /// Each project's box has a login of its own.
    case oncePerProject

    /// The `→` line under the ready line when Claude will ask to sign in.
    package var hint: String {
        switch self {
        case .onceForEveryBox: "Claude will ask you to sign in, once. Every box on this Mac shares it."
        case .oncePerProject: "Claude will ask you to sign in, once for this project."
        }
    }

    /// Why `rv auth claude login` takes nothing.
    package var loginRefusal: String {
        let often =
            switch self {
            case .onceForEveryBox: "once for every box on this Mac"
            case .oncePerProject: "once for each project"
            }
        return "Claude signs in inside the box: run rv claude and sign in when Claude asks, \(often). "
            + "rv never holds Claude logins"
    }

    package static let nothingThere = "No Claude login was in rv's boxes."

    package var signedOut: String {
        switch self {
        case .onceForEveryBox: "Signed out of Claude in every box (rv deleted the login without opening it)."
        case .oncePerProject: "Signed out of Claude in every box (rv deleted the disks with the logins without opening them)."
        }
    }

    /// `count` boxes run and did not say that their login is gone.
    package static func stillRunning(_ count: Int) -> String {
        let boxes = count == 1 ? "1 box is running and did not" : "\(count) boxes are running and did not"
        return "\(boxes) confirm that Claude's login is gone. Run rv box close, then sign out again. "
            + "Every other box is signed out"
    }
}
