/// What `rv-microvm prepare` tells rv while it gets the box's files: one
/// line per event on its stderr, `rv-prepare 1 <event> <fields…>`, written
/// only when rv asked for them (`RV_MICROVM_PROGRESS=1`). rv draws its own
/// line from them (a spinner with the bytes, then a ✓ or one plain ✕), so
/// no raw helper text reaches a person.
///
/// This file is compiled into two modules: `RVMicroVMCore/MicroVMPrepareWire.swift`
/// in `Packages/rv-microvm` is a symlink to it. Keep it pure: no imports,
/// no I/O.

/// What is being fetched.
package enum MicroVMPrepareAsset: String, Equatable, Sendable, CaseIterable {
    /// The guest Linux kernel (a ~700 MB archive, once per kernel pin).
    case kernel
    /// The guest init filesystem (small, once per pin).
    case initfs
    /// rv's agent image (about 1 GB, once per image version).
    case image
}

/// Why a prepare stopped, in the words rv can say plainly.
package enum MicroVMPrepareFailure: String, Equatable, Sendable, CaseIterable {
    /// The connection dropped and the retries ran out. What arrived is kept.
    case network
    /// The Mac's disk is full or could not be written.
    case disk
    /// A file did not match its pinned digest; it was thrown away.
    case verify
    /// Anything else (the helper's own words stay behind `--verbose`).
    case other
}

package enum MicroVMPrepareEvent: Equatable, Sendable {
    /// `done` of `total` bytes are here (`total` 0 when not known yet).
    case downloading(MicroVMPrepareAsset, done: Int64, total: Int64)
    /// The connection dropped; trying again (`attempt` of `limit`), from
    /// `done` bytes, not from the start.
    case retrying(MicroVMPrepareAsset, attempt: Int, limit: Int, done: Int64, total: Int64)
    /// `done` of the image's `total` layers are here.
    case layers(done: Int, total: Int)
    /// Everything is downloaded; the image is being unpacked into a disk.
    case unpacking(MicroVMPrepareAsset)
    /// Another rv is getting the same files; this one waits for it. The
    /// `downloading` events that follow are that one's.
    case waiting
    /// Stopped. What arrived stays on disk for the next try.
    case failed(MicroVMPrepareFailure, done: Int64, total: Int64)
    /// Everything this launch needs is ready.
    case ready

    package static let prefix = "rv-prepare 1 "
    /// The environment variable that asks `prepare` for these lines.
    package static let environmentKey = "RV_MICROVM_PROGRESS"

    /// The line, without its newline.
    package var line: String {
        switch self {
        case .downloading(let asset, let done, let total):
            return Self.prefix + "downloading \(asset.rawValue) \(done) \(total)"
        case .retrying(let asset, let attempt, let limit, let done, let total):
            return Self.prefix + "retrying \(asset.rawValue) \(attempt) \(limit) \(done) \(total)"
        case .layers(let done, let total):
            return Self.prefix + "layers \(done) \(total)"
        case .unpacking(let asset):
            return Self.prefix + "unpacking \(asset.rawValue)"
        case .waiting:
            return Self.prefix + "waiting"
        case .failed(let why, let done, let total):
            return Self.prefix + "failed \(why.rawValue) \(done) \(total)"
        case .ready:
            return Self.prefix + "ready"
        }
    }

    /// The event a line carries, or nil for any other line (the helper's
    /// own words, which rv keeps for `--verbose`).
    package init?(line raw: String) {
        var text = Substring(raw)
        while let last = text.last, last == "\n" || last == "\r" { text = text.dropLast() }
        guard text.hasPrefix(Self.prefix) else { return nil }
        let words = text.dropFirst(Self.prefix.count).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let kind = words.first else { return nil }
        let rest = Array(words.dropFirst())
        func bytes(_ word: String) -> Int64? {
            guard word.isEmpty == false, word.count <= 19, word.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int64(word)
        }
        func count(_ word: String) -> Int? {
            guard word.isEmpty == false, word.count <= 4, word.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(word)
        }
        switch kind {
        case "downloading":
            guard rest.count == 3, let asset = MicroVMPrepareAsset(rawValue: rest[0]),
                let done = bytes(rest[1]), let total = bytes(rest[2])
            else { return nil }
            self = .downloading(asset, done: done, total: total)
        case "retrying":
            guard rest.count == 5, let asset = MicroVMPrepareAsset(rawValue: rest[0]),
                let attempt = count(rest[1]), let limit = count(rest[2]),
                let done = bytes(rest[3]), let total = bytes(rest[4])
            else { return nil }
            self = .retrying(asset, attempt: attempt, limit: limit, done: done, total: total)
        case "layers":
            guard rest.count == 2, let done = count(rest[0]), let total = count(rest[1]), done <= total else { return nil }
            self = .layers(done: done, total: total)
        case "unpacking":
            guard rest.count == 1, let asset = MicroVMPrepareAsset(rawValue: rest[0]) else { return nil }
            self = .unpacking(asset)
        case "waiting":
            guard rest.isEmpty else { return nil }
            self = .waiting
        case "failed":
            guard rest.count == 3, let why = MicroVMPrepareFailure(rawValue: rest[0]),
                let done = bytes(rest[1]), let total = bytes(rest[2])
            else { return nil }
            self = .failed(why, done: done, total: total)
        case "ready":
            guard rest.isEmpty else { return nil }
            self = .ready
        default:
            return nil
        }
    }
}

/// How `prepare` retries a dropped download: up to `limit` tries in a row
/// that bring no new bytes, waiting longer each time. A try that brought
/// bytes starts the count again, so a slow but working link never gives up.
package struct MicroVMDownloadRetry: Equatable, Sendable {
    package var limit: Int
    package var baseSeconds: Double
    package var capSeconds: Double

    package static let standard = MicroVMDownloadRetry(limit: 8, baseSeconds: 1, capSeconds: 30)

    package init(limit: Int, baseSeconds: Double, capSeconds: Double) {
        self.limit = limit
        self.baseSeconds = baseSeconds
        self.capSeconds = capSeconds
    }

    /// Seconds to wait before try `attempt` (2 is the first retry).
    package func delay(beforeAttempt attempt: Int) -> Double {
        guard attempt > 1 else { return 0 }
        var seconds = baseSeconds
        for _ in 2..<attempt { seconds *= 2 }
        return min(seconds, capSeconds)
    }
}

/// The `Range` request header that picks a download up after `have`
/// bytes, or nil when there is nothing to pick up.
package func microVMResumeRange(have: Int64) -> String? {
    have > 0 ? "bytes=\(have)-" : nil
}

/// A bearer challenge from a registry (`WWW-Authenticate: Bearer realm="…",
/// service="…",scope="…"`), read without Foundation.
package struct MicroVMBearerChallenge: Equatable, Sendable {
    package var realm: String
    package var service: String?
    package var scope: String?

    package init(realm: String, service: String? = nil, scope: String? = nil) {
        self.realm = realm
        self.service = service
        self.scope = scope
    }

    package init?(header: String) {
        var text = Substring(header)
        while text.first == " " { text = text.dropFirst() }
        guard text.lowercased().hasPrefix("bearer ") else { return nil }
        text = text.dropFirst("bearer ".count)
        var values: [String: String] = [:]
        while text.isEmpty == false {
            while let first = text.first, first == " " || first == "," { text = text.dropFirst() }
            guard let equals = text.firstIndex(of: "=") else { break }
            let key = text[..<equals].trimmingSpaces().lowercased()
            text = text[text.index(after: equals)...]
            var value = ""
            if text.first == "\"" {
                text = text.dropFirst()
                guard let close = text.firstIndex(of: "\"") else { return nil }
                value = String(text[..<close])
                text = text[text.index(after: close)...]
            } else {
                let end = text.firstIndex(of: ",") ?? text.endIndex
                value = text[..<end].trimmingSpaces()
                text = text[end...]
            }
            values[key] = value
        }
        guard let realm = values["realm"], realm.hasPrefix("https://") else { return nil }
        self.init(realm: realm, service: values["service"], scope: values["scope"])
    }
}

extension Substring {
    fileprivate func trimmingSpaces() -> String {
        var text = self
        while text.first == " " { text = text.dropFirst() }
        while text.last == " " { text = text.dropLast() }
        return String(text)
    }
}
