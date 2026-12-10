import Foundation

/// Runs `rv-microvm turn` for `rv undo` (``BoxTurns/helperArguments``):
/// its status and output, both read to the end so neither pipe fills.
package enum BoxTurnHelper {
    /// Runs the helper; its output capped at 1 MiB each way.
    package static func run(_ arguments: [String]) -> (status: Int32, stdout: String, stderr: String)? {
        guard let executable = arguments.first else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(arguments.dropFirst())
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return nil }
        let errors = LockedData()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            errors.set(err.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let output = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        let cap = 1 << 20
        return (
            process.terminationStatus, String(decoding: output.prefix(cap), as: UTF8.self),
            String(decoding: errors.get().prefix(cap), as: UTF8.self)
        )
    }

    // Safe: every access to `data` holds `lock`.
    private final class LockedData: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }
}
