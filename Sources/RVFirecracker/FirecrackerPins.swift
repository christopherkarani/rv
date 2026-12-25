import Foundation
import RVMicroVMCore

/// A file rv downloads, named by its SHA-256.
package struct PinnedFile: Equatable, Sendable {
    package var url: URL
    package var sha256: String
    package var bytes: Int64

    package init(url: URL, sha256: String, bytes: Int64) {
        self.url = url
        self.sha256 = sha256
        self.bytes = bytes
    }

    /// Nil for anything but an https address, a SHA-256 and a size: a
    /// mistyped pin must not become a download nobody checks.
    package init?(_ download: BoxAgentImage.Download) {
        guard let url = URL(string: download.url), url.scheme == "https", url.host?.isEmpty == false,
            MicroVMDigest.hex("sha256:\(download.sha256)") != nil, download.bytes > 0
        else { return nil }
        self.init(url: url, sha256: download.sha256, bytes: download.bytes)
    }
}

/// The Firecracker rv runs, and the kernel its guests boot, by host
/// architecture. The same pins as `Packages/rv-microvm/image/linux-assets.tsv`,
/// which the image build and the boot proof read (`FirecrackerPinsTests`).
///
/// Always this Firecracker, never one from `PATH`: its command line, its
/// configuration file and the limits rv puts on it are proved together.
package struct FirecrackerPins: Equatable, Sendable {
    package static let version = "1.16.1"
    /// Where the box was booted under real Firecracker. Elsewhere rv starts
    /// none, though the files exist.
    package static let provedArchitectures: Set<String> = ["x86_64"]

    /// Firecracker's own release.
    package let archive: PinnedFile
    /// The program inside it.
    package let member: String
    package let binarySHA256: String
    package let kernelSHA256: String

    /// The architecture this rv was built for.
    package static var hostArchitecture: String {
        #if arch(arm64)
        "aarch64"
        #else
        "x86_64"
        #endif
    }

    package static func pins(for architecture: String) -> FirecrackerPins? {
        switch architecture {
        case "x86_64":
            FirecrackerPins(
                architecture,
                archiveSHA256: "382a02a869e4d6d5cb14c40577f9545e8458021ea8b0b2d3fc10ec14d9c242e6", bytes: 7_486_686,
                binarySHA256: "2fd0171309af7e24cf8dafc8a6f921c1434c49b5f9349bb996b7ed0a4deb8aa7",
                kernelSHA256: "43701715ae2885f936bbe5c66a2de7c14dc51de7d19412d04833e4bbcf205bd0")
        case "aarch64":
            FirecrackerPins(
                architecture,
                archiveSHA256: "8d0e69f6d6f9a1724551f607f18504052c16c1828ee3d4d7b6e6c73380871e0e", bytes: 7_310_680,
                binarySHA256: "71ca0733576579a75cef268a8fd0ae0629b761b9844559c611f144132ac6038a",
                kernelSHA256: "fb2cfb79eb1ae19447a85d75682d7fa5cfec97e24beb2609a492b806e8072c8d")
        default: nil
        }
    }

    /// For tests, whose files are not Firecracker's.
    init(archive: PinnedFile, member: String, binarySHA256: String, kernelSHA256: String) {
        self.archive = archive
        self.member = member
        self.binarySHA256 = binarySHA256
        self.kernelSHA256 = kernelSHA256
    }

    private init?(
        _ architecture: String, archiveSHA256: String, bytes: Int64, binarySHA256: String, kernelSHA256: String
    ) {
        let name = "v\(Self.version)-\(architecture)"
        guard let url = URL(
            string: "https://github.com/firecracker-microvm/firecracker/releases/download/v\(Self.version)/firecracker-\(name).tgz")
        else { return nil }
        self.init(
            archive: PinnedFile(url: url, sha256: archiveSHA256, bytes: bytes),
            member: "release-\(name)/firecracker-\(name)", binarySHA256: binarySHA256, kernelSHA256: kernelSHA256)
    }
}
