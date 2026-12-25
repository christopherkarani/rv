#if os(macOS) || os(Linux)
import Foundation
import RVDomain

/// What a landing is about to do to the project, on disk (`steps.json` in its
/// rollback folder) before the first step. rv needs nothing else to take a
/// landing back that was cut short: each step says what rv put under a name,
/// and the names in the project and the rollback folder show how far it got.
///
/// The file is there only between the first step and the last. Without it the
/// project is as the landing found it, or as the landing left it.
struct ProjectLandingRecord: Codable, Equatable {
    enum Step: Codable, Equatable {
        /// rv's own empty folder goes under a name that has nothing.
        case makeFolder(String, ours: UInt64)
        /// rv's file or link, from `new/<name>`, does.
        case add(String, ours: ProjectFileStamp)
        /// rv's file or link takes the place of one, which moves to `old/<name>`.
        case replace(String, ours: ProjectFileStamp)
        /// What is under the name moves to `old/<name>`.
        case take(String)
        case setMode(String, from: UInt32, to: UInt32, of: UInt64)

        var relative: String {
            switch self {
            case .makeFolder(let relative, _), .add(let relative, _), .replace(let relative, _), .take(let relative),
                .setMode(let relative, _, _, _):
                relative
            }
        }
    }

    static let fileName = "steps.json"

    var steps: [Step] = []

    /// Whether every name is one a landing writes: a path inside the project.
    var isSound: Bool {
        steps.allSatisfy { step in
            let parts = step.relative.split(separator: "/", omittingEmptySubsequences: false)
            return parts.allSatisfy { $0.isEmpty == false && $0 != "." && $0 != ".." && $0.contains("\0") == false }
        }
    }

    var data: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }

    /// Nil for anything but a whole and sound record.
    init?(_ data: Data) {
        guard let read = try? JSONDecoder().decode(Self.self, from: data), read.isSound else { return nil }
        self = read
    }

    init(steps: [Step] = []) {
        self.steps = steps
    }
}
#endif
