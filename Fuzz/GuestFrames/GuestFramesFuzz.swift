// libFuzzer harness: what a box's guest sends the host (`GuestFrameDecoder`,
// `GuestCommandState`). Build and run: docs/fuzzing.md.
// In-suite twin: GuestFramesFuzzTests, which holds the same properties, so a
// crash file replays there through `violations(_:)`.
@testable import RVFirecracker

@_cdecl("LLVMFuzzerTestOneInput")
public func rvFuzzGuestFrames(_ data: UnsafePointer<UInt8>, _ size: Int) -> CInt {
    let broken = GuestFrameProperties.violations(Array(UnsafeBufferPointer(start: data, count: size)))
    precondition(broken.isEmpty, "\(broken)")
    return 0
}

/// Identical in GuestFramesFuzzTests.
enum GuestFrameProperties {
    /// Everything one command's connection makes of `bytes`, read `size`
    /// at a time.
    static func run(_ bytes: [UInt8], size: Int) -> (frames: [GuestFrame], error: GuestChannelError?, broken: [String]) {
        var decoder = GuestFrameDecoder()
        var state = GuestCommandState()
        var frames: [GuestFrame] = []
        var broken: [String] = []
        for start in stride(from: 0, to: bytes.count, by: size) {
            let chunk = bytes[start..<min(start + size, bytes.count)]
            decoder.feed(chunk)
            do {
                while let frame = try decoder.next() {
                    _ = state.send(3)
                    let before = state.phase
                    try state.take(frame)
                    if case .output = frame, before != .running { broken.append("output before the command ran") }
                    if before == .over { broken.append("a frame after the end") }
                    frames.append(frame)
                }
            } catch {
                return (frames, error, broken)
            }
            if decoder.held > GuestWire.maxPayload + 5 + size { broken.append("held \(decoder.held) bytes") }
            if (0...GuestWire.stdinWindow).contains(state.outstanding) == false { broken.append("window \(state.outstanding)") }
        }
        return (frames, nil, broken)
    }

    static func violations(_ bytes: [UInt8]) -> [String] {
        let whole = run(bytes, size: max(1, bytes.count))
        let split = run(bytes, size: 3)
        var broken = whole.broken + split.broken
        if whole.frames != split.frames || whole.error != split.error { broken.append("the split changed the frames") }
        return broken
    }
}
