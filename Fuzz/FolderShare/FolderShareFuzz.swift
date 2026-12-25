// libFuzzer harness: the FUSE messages a box's guest sends for the folder
// with Claude's login (`FuseRequest`, `SharedFolder`). Build and run:
// docs/fuzzing.md.
// In-suite twin: FolderShareFuzzTests, which holds the same properties, so a
// crash file replays there through `violations(_:base:)`.
import Foundation
import Glibc
@testable import RVFirecracker

private let base: String = {
    let path = NSTemporaryDirectory() + "rv-fuzz-share-\(getpid())"
    FolderShareProperties.prepare(path)
    return path
}()

@_cdecl("LLVMFuzzerTestOneInput")
public func rvFuzzFolderShare(_ data: UnsafePointer<UInt8>, _ size: Int) -> CInt {
    let broken = FolderShareProperties.violations(Array(UnsafeBufferPointer(start: data, count: size)), base: base)
    precondition(broken.isEmpty, "\(broken)")
    return 0
}

/// Identical in FolderShareFuzzTests.
enum FolderShareProperties {
    static let limits = FolderShare.Limits(entries: 4, fileBytes: 200, nodes: 6, open: 3)

    /// What went wrong when a guest sent `bytes`, after its first words, to
    /// a share of the empty folder `base`/share.
    static func violations(_ bytes: [UInt8], base: String) -> [String] {
        let path = base + "/share"
        guard case .success(let folder) = SharedFolder.open(path, limits: limits, owner: .init(user: 1000, group: 1000))
        else { return ["the folder did not open"] }
        var server = FolderShareServer(folder: folder)
        var broken: [String] = []
        var rest = hello + bytes
        while let length = try? FuseRequest.length(rest.prefix(4)), length <= rest.count {
            guard let request = try? FuseRequest(Array(rest.prefix(length))),
                let answer = try? server.answer(request)
            else {
                // Nothing to say, or the end of the share.
                rest.removeFirst(length)
                continue
            }
            let says = answer.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
            if says != answer.count || answer.count > 16 + FuseWire.maximumData { broken.append("a length of \(says)") }
            let unique = answer[8..<16].reversed().reduce(0 as UInt64) { $0 << 8 | UInt64($1) }
            if unique != request.unique { broken.append("an answer to \(unique)") }
            rest.removeFirst(length)
        }
        broken += left(in: path)
        if names(base) != ["secret", "share"] || contents(base + "/secret") != "secret" {
            broken.append("something beside the folder changed")
        }
        return broken
    }

    /// INIT, version 7.45.
    static let hello: [UInt8] = [56, 0, 0, 0, 26, 0, 0, 0] + [UInt8](repeating: 0, count: 32)
        + [7, 0, 0, 0, 45, 0, 0, 0] + [UInt8](repeating: 0, count: 8)

    static func prepare(_ base: String) {
        let files = FileManager.default
        try? files.createDirectory(
            atPath: base + "/share", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = files.createFile(atPath: base + "/secret", contents: Data("secret".utf8))
    }

    private static func names(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    private static func contents(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    /// Checks what the guest left in the folder, and empties it.
    private static func left(in path: String) -> [String] {
        let names = names(path)
        var broken = names.count > limits.entries ? ["\(names.count) entries"] : []
        for name in names {
            var info = stat()
            _ = lstat(path + "/" + name, &info)
            let kind = info.st_mode & S_IFMT
            if kind != S_IFREG, kind != S_IFDIR { broken.append("a file of kind \(kind)") }
            if kind == S_IFREG, info.st_size > Int(limits.fileBytes) { broken.append("\(info.st_size) bytes") }
            if remove(path + "/" + name) != 0 { broken.append("a folder with something in it") }
        }
        return broken
    }
}
