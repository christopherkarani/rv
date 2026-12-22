import Foundation
import RVDomain
import RVIsolation
import RVIsolationCore
import RVPolicy

/// The judge's weights as the installer fetches them: one pinned Hugging
/// Face revision, every file's size and SHA-256. The same values live in
/// `Scripts/laya/distribution-manifest.json` (engine `ft`) and `install.sh`;
/// `AutoCommandTests` keeps this copy equal to the manifest.
enum JudgeModelPins {
    struct File: Equatable, Sendable {
        let path: String
        let sha256: String
        let bytes: Int64
    }

    static let repository = "karc14/rv-laya-ft-v2-coreml"
    static let revision = "a71b1ce7cba9e795334ec60017a23c6488171ce8"
    /// The bundle dir under `~/.config/rv/models` (`JudgeRuntime.ftBundleName`).
    static let bundleDirectory = "laya-ft-v2-coreml"
    /// What `rv auto` calls the model.
    static let displayName = "laya-ft-v2"

    static let files: [File] = [
        File(path: "model.mlpackage/Manifest.json",
             sha256: "3c713c254fee9e6914355e82f4c3e9adc4dbca667a956b284d38f5a18393a1d5", bytes: 617),
        File(path: "model.mlpackage/Data/com.apple.CoreML/model.mlmodel",
             sha256: "fd60b8928154754362d660163a4a15e203337ae4cb2ccf98b461233db366bce4", bytes: 356_877),
        File(path: "model.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
             sha256: "5abb590e28cef8c312b3afc2f28046f186f1127893989bda6a880f352261377b", bytes: 613_899_008),
        File(path: "tokenizer.json",
             sha256: "609d8f4c067cd3950f88594c5a802616cea245823836ef5848ee4fc40aab5b6f", bytes: 34_363_188),
        File(path: "config.json",
             sha256: "c0099d659944d44cb3d711b55c25482819f2e8f5e17f2d0b37d6d7cb1b22aba5", bytes: 423),
    ]

    static var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    static func url(_ file: File) -> URL? {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")
    }
}

/// `rv auto on`'s fetch of a missing (or partial) model: every pinned file
/// into a staging dir beside the bundle, each checked against its size and
/// SHA-256, then the staging dir renamed into place. Any failure removes
/// the staging dir and leaves the bundle dir as it was, so a failed fetch
/// changes nothing.
struct JudgeModelFetch {
    enum Outcome: Equatable, Sendable {
        case installed(bytes: Int64)
        /// The download of `path` failed (network, HTTP error, no curl).
        case downloadFailed(path: String)
        /// `path` arrived but its size or hash is not the pinned one.
        case verificationFailed(path: String)
        /// The models dir could not be made, or the bundle not moved in.
        case installFailed
    }

    /// Downloads `url` to `destination`, reporting bytes on disk so far.
    /// True when the whole file arrived.
    typealias Download = @Sendable (_ url: URL, _ destination: URL, _ progress: (Int64) -> Void) async -> Bool

    let modelsDirectory: URL
    let download: Download
    let fileManager: FileManager

    init(home: HomeDirectory, download: @escaping Download = JudgeModelFetch.curl, fileManager: FileManager = .default) {
        modelsDirectory = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("models", isDirectory: true)
        self.download = download
        self.fileManager = fileManager
    }

    var bundle: URL { modelsDirectory.appendingPathComponent(JudgeModelPins.bundleDirectory, isDirectory: true) }
    var staging: URL { modelsDirectory.appendingPathComponent(".\(JudgeModelPins.bundleDirectory).download", isDirectory: true) }

    /// Fetches, verifies and installs. `progress` gets the bytes fetched
    /// across every file, out of `JudgeModelPins.totalBytes`.
    func run(progress: (Int64) -> Void) async -> Outcome {
        do {
            try fileManager.createDirectory(at: modelsDirectory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            try? fileManager.removeItem(at: staging)
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        } catch {
            return .installFailed
        }
        var done: Int64 = 0
        for file in JudgeModelPins.files {
            let target = staging.appendingPathComponent(file.path, isDirectory: false)
            guard let url = JudgeModelPins.url(file),
                  (try? fileManager.createDirectory(
                      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil
            else { return fail(.installFailed) }
            let before = done
            let arrived = await download(url, target) { bytes in progress(before + min(bytes, file.bytes)) }
            guard arrived else { return fail(.downloadFailed(path: file.path)) }
            guard Self.verify(target, file) else { return fail(.verificationFailed(path: file.path)) }
            done += file.bytes
            progress(done)
        }
        // A partial bundle (the reason for this fetch, perhaps) goes; the
        // checked one takes its place in one rename.
        if fileManager.fileExists(atPath: bundle.path) {
            guard (try? fileManager.removeItem(at: bundle)) != nil else { return fail(.installFailed) }
        }
        guard (try? fileManager.moveItem(at: staging, to: bundle)) != nil else { return fail(.installFailed) }
        return .installed(bytes: done)
    }

    private func fail(_ outcome: Outcome) -> Outcome {
        try? fileManager.removeItem(at: staging)
        return outcome
    }

    /// The pinned size, then the pinned SHA-256 (read no further than the size).
    static func verify(_ url: URL, _ file: JudgeModelPins.File) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.int64Value == file.bytes
        else { return false }
        return RVFileDigest.sha256HexOfFile(atPath: url.path, maxBytes: UInt64(file.bytes)) == file.sha256
    }

    /// The installer's download: curl with its flags, the file's size on
    /// disk read every 100 ms for the progress bar.
    static let curl: Download = { url, destination, progress in
        let curl = "/usr/bin/curl"
        guard FileManager.default.isExecutableFile(atPath: curl) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: curl)
        process.arguments = [
            "-fsSL", "--connect-timeout", "15", "--speed-limit", "1000", "--speed-time", "60",
            url.absoluteString, "-o", destination.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        while process.isRunning {
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber
            progress(size?.int64Value ?? 0)
            try? await Task.sleep(for: .milliseconds(100))
        }
        return process.terminationStatus == 0
    }
}
