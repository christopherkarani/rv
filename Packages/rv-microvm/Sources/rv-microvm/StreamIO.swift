import Containerization
import Foundation
import RVBoxHost

/// Guest output to a host descriptor.
struct DescriptorWriter: Writer {
    let handle: FileHandle

    func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
    }

    func close() throws {}
}

/// Host stdin (not a terminal) to the guest process.
struct DescriptorReader: ReaderStream {
    let handle: FileHandle

    func stream() -> AsyncStream<Data> {
        AsyncStream { continuation in
            handle.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
    }
}

/// A shared sink (``BoxOutputSink``) as Containerization takes one.
struct SinkWriter: Writer {
    let sink: any BoxOutputSink

    func write(_ data: Data) throws { try sink.write(data) }
    func close() throws { try sink.close() }
}

/// A stream of input as Containerization takes one.
struct StreamReader: ReaderStream {
    let input: AsyncStream<Data>

    func stream() -> AsyncStream<Data> { input }
}
