import Foundation
import RVIsolation
import RVPolicy

/// The kind of computer a box opens on: which walls it has, and the words
/// that name it.
enum BoxHost: Equatable, Sendable, CaseIterable {
    /// Three walls. A box is the cage unless a flag or an agent takes a VM.
    case mac
    /// One wall, the VM, and only rv's own image boots in it. Without the VM
    /// no box starts: rv never takes a weaker wall unasked.
    case linux

    static var here: Self {
        #if os(macOS)
        .mac
        #else
        .linux
        #endif
    }

    /// The wall of a box when no flag asks for one.
    var wall: BoxWall {
        switch self {
        case .mac: .cage
        case .linux: .linux
        }
    }

    /// `this Mac`, `this machine`.
    var this: String {
        switch self {
        case .mac: "this Mac"
        case .linux: "this machine"
        }
    }

    /// `This Mac`, `This machine`: `this` at the start of a sentence.
    var thisFirst: String {
        switch self {
        case .mac: "This Mac"
        case .linux: "This machine"
        }
    }

    /// `your Mac`, `your machine`.
    var yours: String {
        switch self {
        case .mac: "your Mac"
        case .linux: "your machine"
        }
    }

    /// How the owner confirms a change while a box starts.
    var confirmOnce: String {
        switch self {
        case .mac: "confirm once in the window that opens"
        case .linux: "confirm once with your password"
        }
    }

    /// Whether that question comes up in this terminal, where a line that
    /// redraws itself would write over it.
    var asksInTerminal: Bool { self == .linux }

    /// The start's row for the check of the computer itself.
    var row: String {
        switch self {
        case .mac: "Mac"
        case .linux: "Machine"
        }
    }

    /// What that row says: `Apple Silicon · macOS 26 · ready for boxes`,
    /// `Linux 6.8 · KVM · ready for boxes`.
    var detail: String {
        // On Linux this is the kernel's version.
        let version = ProcessInfo.processInfo.operatingSystemVersion
        switch self {
        case .mac:
            #if arch(arm64)
            let chip = "Apple Silicon · "
            #else
            let chip = ""
            #endif
            return "\(chip)macOS \(version.majorVersion) · ready for boxes"
        case .linux:
            return "Linux \(version.majorVersion).\(version.minorVersion) · KVM · ready for boxes"
        }
    }

    /// `rv box --mac` and `rv box setup mac` anywhere else.
    static let macBoxNeedsAMac = BoxRefusal(why: "Mac boxes need a Mac.", fix: "rv box --help", exitCode: 64)
}

extension BoxPlan {
    /// A Linux machine that can't run the box's VM.
    static func noBoxHere(_ preflight: BoxAgentPreflightResult) -> BoxRefusal {
        BoxRefusal(why: "No box can start here: \(preflight.reason).", fix: preflight.fix ?? "rv doctor")
    }
}

extension BoxRun {
    /// Linux: refuses a start this machine can't run the VM for, before
    /// anything is downloaded or copied.
    static func requireMachine(project: String, agent: String) throws {
        guard let home = passwdHome() else { try refuse(BoxPlan.missingFolder) }
        let preflight = BoxAgentPreflight.check(
            project: project, configDirectory: RVPolicyPaths.configDirectory(home: home),
            helperInstalled: MicroVMHelper.locate(workspace: project) != nil, agent: agent)
        if preflight.microVM == false { try refuse(BoxPlan.noBoxHere(preflight)) }
    }
}
