#if os(Linux)
import Foundation
import RVBoxHost
import RVFirecracker
import RVMicroVMCore

/// What a box on Linux starts from: the files ``BoxFileStore`` keeps, and
/// the VM's startup program, which is installed beside this executable.
struct LinuxAssets {
    /// `rv-guest-init`'s initial RAM disk (`Scripts/build-guest-init.sh`).
    static let guestInit = "rv-guest-init.cpio"

    let layout: MicroVMLayout

    func prepare(image reference: String?, built: URL?, reporter: PrepareReporter) async throws {
        let store = try store()
        let image = try reference.map { try known($0, store) }
        try await store.prepare(image, built: built, reporter: reporter)
    }

    /// Problems that would stop `run`, empty when ready.
    func problems(image reference: String?) -> [String] {
        guard FileManager.default.isReadableFile(atPath: siblingExecutable(Self.guestInit).path) else {
            return ["\(Self.guestInit) is not installed beside rv-microvm"]
        }
        do {
            let store = try store()
            guard let reference else { return [] }
            let image = try known(reference, store)
            if image.isAddon { _ = try store.imageFile(image) } else { _ = try store.bootFiles(image) }
            return []
        } catch {
            return ["\(error)"]
        }
    }

    private func store() throws -> BoxFileStore {
        guard FirecrackerPins.provedArchitectures.contains(FirecrackerPins.hostArchitecture),
            let store = BoxFileStore(layout: layout)
        else { throw SetupError("boxes on \(FirecrackerPins.hostArchitecture) Linux are not proved yet") }
        return store
    }

    private func known(_ reference: String, _ store: BoxFileStore) throws -> BoxImage {
        guard let image = BoxImage.named(reference, architecture: store.architecture) else {
            throw SetupError("on Linux a box is made of rv's own agent image, not \(reference)")
        }
        return image
    }
}

enum BoxMachine {
    /// Step B5 of the Linux port boots the box here.
    static func start(
        _ options: BoxHoldOptions, _ request: BoxAttachRequest, _ activity: BoxActivity,
        _ note: @escaping @Sendable (String) -> Void
    ) async throws -> any BoxGuestMachine {
        throw SetupError("this rv cannot start a box on Linux yet")
    }
}
#endif
