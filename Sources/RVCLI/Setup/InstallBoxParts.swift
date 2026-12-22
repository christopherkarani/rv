import Foundation

/// The box parts install.sh fetches in the background while rv proves the
/// guard (bold pass B2). install.sh names a directory in
/// `RV_INSTALL_BOX_PARTS`; its job keeps `progress` ("<bytes> <total>")
/// current and writes `status` last: "ok <bytes> <ms>" or "failed".
struct InstallBoxParts: Sendable {
    let directory: URL

    enum Status: Equatable, Sendable {
        case ready(bytes: Int64, seconds: Double)
        case failed
    }

    static func fromEnvironment(_ environment: [String: String]) -> InstallBoxParts? {
        guard let path = environment["RV_INSTALL_BOX_PARTS"], path.hasPrefix("/") else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return InstallBoxParts(directory: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Bytes so far and in all, or nil before the job says.
    func progress() -> (done: Int64, total: Int64)? {
        let fields = read("progress")
        guard fields.count == 2, let done = Int64(fields[0]), let total = Int64(fields[1]), total > 0 else { return nil }
        return (done, total)
    }

    /// nil while the job runs.
    func status() -> Status? {
        let fields = read("status")
        guard let word = fields.first else { return nil }
        if word == "ok", fields.count == 3, let bytes = Int64(fields[1]), let ms = Int64(fields[2]) {
            return .ready(bytes: bytes, seconds: Double(max(0, ms)) / 1000)
        }
        return .failed
    }

    private func read(_ name: String) -> [String] {
        guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path),
              data.count < 256, let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    }
}
