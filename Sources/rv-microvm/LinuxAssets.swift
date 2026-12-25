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
    /// Starts Firecracker behind rv's limits.
    static let isolationHelper = "rv-isolation-exec"

    let layout: MicroVMLayout

    func prepare(image reference: String?, built: URL?, reporter: PrepareReporter) async throws {
        let store = try store()
        let image = try reference.map { try known($0, store) }
        try await store.prepare(image, built: built, reporter: reporter)
    }

    /// Problems that would stop `run`, empty when ready.
    func problems(image reference: String?) -> [String] {
        do {
            try requireInstalled()
            let store = try store()
            guard let reference else { return [] }
            let image = try known(reference, store)
            if image.isAddon { _ = try store.imageFile(image) } else { _ = try store.bootFiles(image) }
            return []
        } catch {
            return ["\(error)"]
        }
    }

    private func requireInstalled() throws {
        for part in [Self.guestInit, Self.isolationHelper]
        where FileManager.default.isReadableFile(atPath: siblingExecutable(part).path) == false {
            throw SetupError("\(part) is not installed beside rv-microvm")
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

extension LinuxAssets {
    /// What `options`' box starts from, each file checked again. An add-on
    /// that was never downloaded is only a line for the owner: the box
    /// starts without it, and says why when it is used.
    func parts(_ options: BoxHoldOptions, note: (String) -> Void) throws -> FirecrackerBox.Parts {
        try requireInstalled()
        let store = try store()
        let files: BoxBootFiles
        do {
            files = try store.bootFiles(known(options.image, store))
        } catch {
            throw SetupError("\(error); run `rv-microvm prepare --image \(options.image)`")
        }
        var addons: [(mount: String, file: String)] = []
        for addon in options.addons {
            if let file = try? store.imageFile(known(addon.image, store)) {
                addons.append((addon.mount, file))
            } else {
                note("the \(addon.name) add-on is not on this computer; the box starts without it")
            }
        }
        return FirecrackerBox.Parts(
            files: files, addons: addons,
            guestInit: siblingExecutable(Self.guestInit).path, helper: siblingExecutable(Self.isolationHelper).path)
    }
}

enum BoxMachine {
    /// The project's box, as the shared holder boots it.
    static let start: BoxBoot = { options, request, activity, note in
        try await FirecrackerBox.boot(
            options, request, parts: LinuxAssets(layout: options.layout).parts(options, note: note),
            activity: activity, note: note)
    }
}
#endif
