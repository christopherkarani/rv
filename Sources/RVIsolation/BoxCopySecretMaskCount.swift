import Foundation
import Synchronization

extension BoxCopySecretMask {
    /// How many keys the box copy of `project` gets as placeholders: the
    /// same files and rules ``maskTree(root:mint:maximumBytes:)`` uses, read
    /// from the real folder and changed nowhere (`rv claude`'s start line).
    /// The values are only held in memory for the count. Nil when the tree
    /// cannot be read the way the mask reads it (the box then says why).
    package static func keyCount(project: URL, maximumBytes: Int = maximumFileBytes) -> Int? {
        guard case .success(let listed) = scan(project.path) else { return nil }
        var files: [(path: String, text: String)] = []
        for path in candidates(listed) {
            guard let data = read(path, in: project.path, limit: maximumBytes),
                let text = String(data: data, encoding: .utf8)
            else { return nil }
            files.append((path, text))
        }
        return mask(files: files, mint: BoxMaskMint.standard).manifest.swaps.count
    }
}

/// The project's masked keys, counted off the launch's critical path: the
/// count runs on a background queue while the box starts, and the line
/// takes whatever is known when the box is up (nothing yet: no count).
package final class BoxKeyCount: Sendable, Equatable {
    /// nil: still counting; `.some(nil)`: the tree could not be read.
    private let state = Mutex<Int??>(nil)

    package static func == (lhs: BoxKeyCount, rhs: BoxKeyCount) -> Bool { lhs === rhs }

    /// Starts counting `project`'s keys now.
    package static func start(project: String) -> BoxKeyCount {
        let count = BoxKeyCount()
        DispatchQueue.global(qos: .userInitiated).async {
            let counted = BoxCopySecretMask.keyCount(project: URL(fileURLWithPath: project, isDirectory: true))
            count.state.withLock { $0 = .some(counted) }
        }
        return count
    }

    /// Already known (for tests and callers that counted themselves).
    package static func known(_ value: Int) -> BoxKeyCount {
        let count = BoxKeyCount()
        count.state.withLock { $0 = .some(value) }
        return count
    }

    /// The count, waiting at most `milliseconds`; nil when it is not done
    /// (or the tree could not be read).
    package func value(waitingMilliseconds milliseconds: Int) -> Int? {
        var waited = 0
        while true {
            if let finished = state.withLock({ $0 }) { return finished }
            guard waited < milliseconds else { return nil }
            Thread.sleep(forTimeInterval: 0.01)
            waited += 10
        }
    }
}
