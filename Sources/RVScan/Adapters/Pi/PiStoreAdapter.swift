import Foundation
import RVDomain

/// Pi session store under `$HOME/.pi/agent/sessions/**/*.jsonl`.
/// Surface field: `message.content[].type == "toolCall"` with `name == "bash"`
/// and `arguments.command` (string).
public struct PiStoreAdapter: SessionStoreAdapter {
    public var host: ScanHostID { .pi }

    public init() {}

    public func roots(home: ScanHome) -> [URL] {
        [home.url.appendingPathComponent(".pi/agent/sessions", isDirectory: true)]
    }

    public func recognizes(fileURL: URL) -> Bool {
        fileURL.pathExtension.lowercased() == "jsonl"
    }

    /// Surface-extract bash `toolCall` rows from provided store bytes.
    /// `fileURL` is provenance only; missing or unreadable `data` throws.
    public func extract(fileURL: URL, data: Data) throws(ScanStoreError) -> [ExtractedEvent] {
        let sourcePath = fileURL.path
        var sessionID: SessionID?
        var sessionCwd: WorkingDirectory?
        var events: [ExtractedEvent] = []

        guard data.isEmpty == false else {
            throw ScanStoreError.unreadable(sourcePath: sourcePath)
        }
        guard let lines = ScanJSONLEngine.textLines(in: data) else {
            throw ScanStoreError.unreadable(sourcePath: sourcePath)
        }
        var sawJSON = false
        for line in lines {
            guard let object = ScanJSONLEngine.parseObject(line) else {
                continue
            }
            sawJSON = true
            let type = object["type"]?.string
            if type == "session" {
                if let id = object["id"]?.string, let parsed = SessionID(validating: id) {
                    sessionID = parsed
                }
                if let cwd = ScanStoreWorkingDirectory.fromEnvelope(object) {
                    sessionCwd = cwd
                }
            }
            guard type == "message",
                  let message = object["message"], message.asObject != nil,
                  message["role"]?.string == "assistant",
                  let content = message["content"]?.asArray,
                  content.allSatisfy({ $0.asObject != nil })
            else {
                continue
            }
            let occurredAt = Self.occurredAt(in: object)
            for item in content {
                guard item["type"]?.string == "toolCall",
                      let name = item["name"]?.string,
                      PiToolName(wireValue: name).looseMatch == .shell,
                      let arguments = item["arguments"], arguments.asObject != nil,
                      let command = arguments["command"]?.string,
                      command.isEmpty == false
                else {
                    continue
                }
                events.append(
                    ExtractedEvent(
                        host: .pi,
                        sessionID: sessionID,
                        sourcePath: sourcePath,
                        occurredAt: occurredAt,
                        command: ShellCommand(rawValue: command),
                        workingDirectory: ScanStoreWorkingDirectory.fromEnvelope(arguments)
                            ?? ScanStoreWorkingDirectory.fromEnvelope(item)
                            ?? sessionCwd
                    )
                )
            }
        }
        guard sawJSON else {
            throw ScanStoreError.unreadable(sourcePath: sourcePath)
        }
        return events
    }

    public func lastInstant(inTail tail: Data) -> ScanTailInstant {
        ScanJSONLEngine.lastInstant(inTail: tail, untimed: .unknown, instant: Self.occurredAt(in:))
    }

    private static func occurredAt(in line: JSONValue) -> Date? {
        ScanTimestamp.coerce(line["timestamp"], allowEpoch: true, requirePositive: false)
            ?? ScanTimestamp.coerce(line["message"]?["timestamp"], allowEpoch: true, requirePositive: false)
    }
}
