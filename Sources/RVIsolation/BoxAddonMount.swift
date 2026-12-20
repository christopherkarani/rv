import Foundation

/// One add-on toolchain a box VM attaches read-only (``BoxAgentImage/Addon``):
/// the prepared image `rv-microvm` unpacked, cloned for this boot and
/// mounted at `mount`. On the command line it is one value,
/// `--addon <mount>=<image>`, so the pair can never come apart.
///
/// Shared with `Packages/rv-microvm` (RVMicroVMCore links this file).
package struct BoxAddonMount: Equatable, Sendable {
    /// Every add-on lives one folder down from here.
    package static let root = "/opt/rv"

    /// `/opt/rv/<name>`: absolute, one lowercase segment under ``root``.
    package let mount: String
    /// The add-on's OCI reference, as rv passed it.
    package let image: String

    package init?(mount: String, image: String) {
        guard Self.isMount(mount), Self.isImage(image) else { return nil }
        self.mount = mount
        self.image = image
    }

    /// `<mount>=<image>`, split at the first `=`; nil when either half is
    /// not acceptable.
    package init?(argument: String) {
        guard let equals = argument.firstIndex(of: "=") else { return nil }
        self.init(mount: String(argument[..<equals]), image: String(argument[argument.index(after: equals)...]))
    }

    package var argument: String { "\(mount)=\(image)" }

    /// The add-on's short name: the last path segment of ``mount``.
    package var name: String { String(mount.dropFirst(Self.root.count + 1)) }

    static func isMount(_ path: String) -> Bool {
        guard path.hasPrefix(root + "/") else { return false }
        let name = path.dropFirst(root.count + 1)
        return (1...32).contains(name.count)
            && name.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
            && name.first != "-"
    }

    /// Printable ASCII with no space or `=`, at most 512 bytes; the runner
    /// applies the full reference grammar.
    static func isImage(_ image: String) -> Bool {
        (1...512).contains(image.utf8.count)
            && image.first != "-"
            && image.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7f && $0 != "=" }
    }
}
