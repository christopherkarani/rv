import Foundation
import RVDomain
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `rv browser`'s line to the box: `rv-microvm browser`, whose stdin and
/// stdout carry the browser service's JSON lines (``BoxBrowser``). Lines
/// arrive on a thread of their own; when this process ends the helper's
/// stdin does too, and the box gives control back to the agent.
package final class BoxBrowserLink: Sendable {
    package enum Failure: Error, Equatable {
        /// No helper next to rv, or it did not start.
        case noHelper
    }

    private let process: Locked<Process>
    private let input: Mutex<FileHandle>

    /// `heard`: each line, without its newline. `ended`: the helper's exit
    /// status, once, after the last line.
    package init(
        arguments: [String], heard: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable (Int32) -> Void
    ) throws(Failure) {
        guard let executable = arguments.first else { throw .noHelper }
        // A box that ends while rv writes to it is an ending, not a crash.
        signal(SIGPIPE, SIG_IGN)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: executable)
        helper.arguments = Array(arguments.dropFirst())
        let (toBox, fromBox) = (Pipe(), Pipe())
        helper.standardInput = toBox
        helper.standardOutput = fromBox
        helper.standardError = FileHandle.nullDevice
        do { try helper.run() } catch { throw .noHelper }
        process = Locked(helper)
        input = Mutex(toBox.fileHandleForWriting)
        let output = fromBox.fileHandleForReading
        let running = process
        Thread.detachNewThread {
            var pending = Data()
            while true {
                let more = output.availableData
                guard more.isEmpty == false else { break }
                pending.append(more)
                while let end = pending.firstIndex(of: 0x0a) {
                    heard(Data(pending[..<end]))
                    pending = Data(pending[pending.index(after: end)...])
                }
                if pending.count > BoxBrowser.maximumLineBytes { break }
            }
            let helper = running.value
            if helper.isRunning { helper.terminate() }
            helper.waitUntilExit()
            ended(helper.terminationStatus)
        }
    }

    /// `do`, and the site it is about.
    package func say(_ does: String, site: String) {
        guard let line = try? JSONEncoder().encode(["do": does, "site": site]) else { return }
        say(line: line)
    }

    /// One message as the window sent it, already checked.
    package func say(line: Data) {
        input.withLock { try? $0.write(contentsOf: line + Data([0x0a])) }
    }

    /// Lets go of the box.
    package func close() { input.withLock { try? $0.close() } }
}
