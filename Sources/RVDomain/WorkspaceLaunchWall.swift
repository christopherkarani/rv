import Foundation

/// Which wall an authorized launch runs behind, as the proposal names it.
///
/// Wire vocabulary (raw values are the strings on the operator wire).
/// Unknown strings fail decode: a newer CLI that asks for a wall this host
/// does not know is refused, never silently caged.
public enum WorkspaceLaunchWallKind: String, Hashable, Sendable, Equatable, Codable, CaseIterable {
    /// The Seatbelt cage on the host. The original identity-launch shape.
    case cage
    /// A network-less Linux micro-VM booted from rv's agent image.
    case linuxVM
}

/// The resolved VM a named agent runs in: the image rv boots and the
/// executable inside that image. Both come from rv's agent image manifest
/// on the host, never from the proposal.
///
/// Validated at construction, so an intent can only bind a usable value:
/// - `image`: 1...512 printable ASCII bytes, not starting with `-`. The
///   helper (`rv-microvm`) runs the full reference grammar; a release image
///   is bound by digest (`...@sha256:<64 hex>`), see ``isDigestPinned``.
/// - `guestExecutable`: a strict absolute path inside the image (same rules
///   as host executables: no empty, `.` or `..` segments, no NUL/CR/LF).
public struct WorkspaceLaunchVM: Hashable, Sendable, Equatable {
    public let image: String
    public let guestExecutable: String

    public init?(image: String, guestExecutable: String) {
        guard let first = image.unicodeScalars.first, first != "-",
            image.utf8.count <= 512,
            image.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }),
            WorkspaceLaunchLimits.isStrictAbsolutePath(guestExecutable)
        else { return nil }
        self.image = image
        self.guestExecutable = guestExecutable
    }

    /// True when the image is named by content (`@sha256:` and 64 lowercase
    /// hex digits): the bytes the owner approved are the bytes that boot.
    public var isDigestPinned: Bool {
        guard let at = image.range(of: "@sha256:", options: .backwards) else { return false }
        return WorkspaceLaunchLimits.isSHA256HexDigest(String(image[at.upperBound...]))
    }
}

/// The wall an intent binds. Part of what the owner reviews and the permit
/// authorizes: the same agent with the same argv in the cage and in a VM
/// are two different intents with two different digests.
public enum WorkspaceLaunchWall: Hashable, Sendable, Equatable {
    case cage
    case linuxVM(WorkspaceLaunchVM)

    public var kind: WorkspaceLaunchWallKind {
        switch self {
        case .cage: .cage
        case .linuxVM: .linuxVM
        }
    }

    /// The environment contract this wall's spawn honours. The cage projects
    /// a filtered host environment; a guest starts from the image's own
    /// environment and receives only rv's forwarded values.
    var environmentPolicy: WorkspaceLaunchEnvironmentPolicy {
        switch self {
        case .cage: .containedProjectionV1
        case .linuxVM: .guestProjectionV1
        }
    }
}
