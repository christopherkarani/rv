#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import Synchronization

/// Records how large a single xattr get or set was. A user attribute is
/// transferred in `chunkBytes` windows. One `fgetxattr` or `fsetxattr` of
/// the whole value is not a chunked copy.
final class XattrCopyTrace: Sendable {
    private struct State {
        var largestRead = 0
        var largestWrite = 0
        var forkBytesWritten = 0
    }

    private let state = Mutex(State())

    init() {}

    var largestRead: Int { state.withLock { $0.largestRead } }
    var largestWrite: Int { state.withLock { $0.largestWrite } }
    var forkBytesWritten: Int { state.withLock { $0.forkBytesWritten } }

    func noteRead(_ count: Int) {
        state.withLock { $0.largestRead = max($0.largestRead, count) }
    }

    func noteWrite(_ count: Int) {
        state.withLock { $0.largestWrite = max($0.largestWrite, count) }
    }

    func noteFork(_ count: Int) {
        state.withLock { $0.forkBytesWritten = max($0.forkBytesWritten, count) }
    }
}

/// Copy extended attributes in slices that keep checking the clock.
/// A false return stops before the detach reserve is spent. A name other
/// than `com.apple.ResourceFork` is read and written in `chunkBytes`
/// windows, not one get and one set of the whole value. A Darwin resource
/// fork is read in 64KB slices.
func copyXattrsObservingClock(
    from source: Int32,
    to destination: Int32,
    chunkBytes: Int = 64 * 1024,
    trace: XattrCopyTrace = XattrCopyTrace(),
    mayContinue: () -> Bool
) -> Bool {
    if mayContinue() == false { return false }
    #if canImport(Darwin)
    if copyResourceForkObservingClock(from: source, to: destination, mayContinue: mayContinue) == false {
        return false
    }
    #endif
    guard let names = listXattrNames(source) else { return false }
    for name in names where name != "com.apple.ResourceFork" {
        if copyOneXattrObservingClock(
            from: source,
            to: destination,
            name: name,
            chunkBytes: chunkBytes,
            trace: trace,
            mayContinue: mayContinue
        ) == false {
            return false
        }
    }
    // The destination is an existing saved inode on the publish path.
    // An attribute the source no longer has must not survive there.
    guard let destinationNames = listXattrNames(destination) else { return false }
    let sourceNames = Set(names)
    for name in destinationNames
    where name != "com.apple.ResourceFork" && sourceNames.contains(name) == false {
        if mayContinue() == false { return false }
        if removeXattr(destination, name) == false { return false }
    }
    return true
}

func removeXattr(_ fd: Int32, _ name: String) -> Bool {
    let label = name
    let ok = diskImagePerformWithinCopyClock(duplicating: fd) { copy in
        label.withCString { xattrRemove(copy, $0) == 0 }
    }
    return ok == true
}

/// One user attribute. A value that fits the window is got and set in
/// that window. A larger value is got and set whole: Darwin's position
/// argument serves only the resource fork, so a windowed get of a plain
/// attribute cannot advance. The whole-value get and set still run on
/// clocked workers and the detach reserve is rechecked between them.
func copyOneXattrObservingClock(
    from source: Int32,
    to destination: Int32,
    name: String,
    chunkBytes: Int,
    trace: XattrCopyTrace,
    mayContinue: () -> Bool
) -> Bool {
    let needed: Int
    switch xattrByteCountWithinCopyClock(source, name) {
    case .stopped:
        return false
    case .bytes(let count):
        needed = count
    }
    guard needed >= 0 else { return false }
    let step = max(1, chunkBytes)
    var gathered = [UInt8]()
    if needed > step {
        if mayContinue() == false { return false }
        guard let whole = readXattr(source, name), whole.count == needed else { return false }
        trace.noteRead(whole.count)
        gathered = whole
    } else if needed > 0 {
        gathered.reserveCapacity(needed)
        if mayContinue() == false { return false }
        guard let window = readXattrWindow(source, name, offset: 0, length: needed) else {
            return false
        }
        if window.count != needed { return false }
        trace.noteRead(window.count)
        gathered.append(contentsOf: window)
    }
    if mayContinue() == false { return false }
    // The get can finish inside the budget. That is not the set.
    if mayContinue() == false { return false }
    // Immediately before `fsetxattr`. The detach reserve can be gone
    // even though the get finished inside the budget.
    if xattrSetKeepsDetachReserve(mayContinue: mayContinue) == false { return false }
    trace.noteWrite(gathered.count)
    return writeXattr(destination, name, gathered)
}

/// The clock read that sits on the set itself. A true result from the
/// post-get check does not skip this one.
func xattrSetKeepsDetachReserve(mayContinue: () -> Bool) -> Bool {
    mayContinue()
}

/// Gets at most `length` bytes and only from `offset` zero. A larger value
/// returns nil instead of one `fgetxattr` of the whole attribute. Darwin's
/// position argument is not used for names other than the resource fork.
func readXattrWindow(_ fd: Int32, _ name: String, offset: Int, length: Int) -> [UInt8]? {
    if offset != 0 || length <= 0 { return nil }
    let label = name
    let limit = length
    // Inner nil: a finished failure. Outer nil: the copy clock.
    let bytes = diskImageValueWithinCopyClock(duplicating: fd) { copy -> [UInt8]? in
        let needed = label.withCString { xattrValueSize(copy, $0) }
        if needed < 0 || needed > limit { return nil }
        if needed == 0 { return [] }
        var buffer = [UInt8](repeating: 0, count: limit)
        let got = buffer.withUnsafeMutableBytes { raw in
            label.withCString { item in
                xattrValue(copy, item, raw.baseAddress, limit)
            }
        }
        guard got == needed, got >= 0 else { return nil }
        return Array(buffer.prefix(got))
    }
    return bytes ?? nil
}

func listXattrNames(_ fd: Int32) -> [String]? {
    let sized = diskImageValueWithinCopyClock(duplicating: fd) { xattrListSize($0) }
    guard let needed = sized else { return nil }
    guard needed > 0 else { return [] }
    // Inner nil: a finished failure. Outer nil: the copy clock.
    let listed = diskImageValueWithinCopyClock(duplicating: fd) { copy -> [String]? in
        var buffer = [CChar](repeating: 0, count: needed)
        let count = buffer.withUnsafeMutableBufferPointer { raw in
            xattrList(copy, raw.baseAddress, needed)
        }
        guard count > 0 else { return count == 0 ? [] : nil }
        let bytes = buffer.map { UInt8(bitPattern: $0) }
        let limit = min(count, bytes.count)
        var names: [String] = []
        var start = 0
        var index = 0
        while index < limit {
            if bytes[index] == 0 {
                if index > start {
                    names.append(String(decoding: bytes[start..<index], as: UTF8.self))
                }
                start = index + 1
            }
            index += 1
        }
        return names
    }
    return listed ?? nil
}

func readXattr(_ fd: Int32, _ name: String) -> [UInt8]? {
    let label = name
    // Inner nil: a finished failure. Outer nil: the copy clock.
    let bytes = diskImageValueWithinCopyClock(duplicating: fd) { copy -> [UInt8]? in
        let needed = label.withCString { xattrValueSize(copy, $0) }
        if needed < 0 { return nil }
        if needed == 0 { return [] }
        var buffer = [UInt8](repeating: 0, count: needed)
        let read = buffer.withUnsafeMutableBytes { raw in
            label.withCString { item in
                xattrValue(copy, item, raw.baseAddress, needed)
            }
        }
        guard read == needed else { return nil }
        return buffer
    }
    return bytes ?? nil
}

func writeXattr(_ fd: Int32, _ name: String, _ value: [UInt8]) -> Bool {
    let label = name
    // An empty value still needs an address: the empty attribute is set, so
    // an older value on the destination does not survive.
    let payload = value.isEmpty ? [0] : value
    let count = value.count
    let ok = diskImagePerformWithinCopyClock(duplicating: fd) { copy in
        payload.withUnsafeBytes { raw in
            label.withCString { item in
                xattrWrite(copy, item, raw.baseAddress, count) == 0
            }
        }
    }
    return ok == true
}

/// Size of one attribute. The name bytes live in the worker. `.stopped` is
/// not "no such attribute": a finished `fgetxattr` of `-1` is `.bytes(-1)`.
private enum ClockedXattrSize {
    case bytes(Int)
    case stopped
}

private func xattrByteCountWithinCopyClock(_ fd: Int32, _ name: String) -> ClockedXattrSize {
    let label = name
    // A failed duplicate is a finished failure (-1), not a stop.
    let count = diskImageValueWithinCopyClock(duplicating: fd, duplicateFailed: -1) { copy -> Int in
        label.withCString { xattrValueSize(copy, $0) }
    }
    return count.map(ClockedXattrSize.bytes) ?? .stopped
}

#if canImport(Darwin)
func copyResourceForkObservingClock(
    from source: Int32,
    to destination: Int32,
    trace: XattrCopyTrace = XattrCopyTrace(),
    mayContinue: () -> Bool
) -> Bool {
    // A failed path lookup stops the copy. Skipping the named fork instead
    // would publish a file without it.
    guard let sourcePath = pathForFileDescriptor(source),
        let destinationPath = pathForFileDescriptor(destination)
    else { return false }
    let sourceFork = sourcePath + "/..namedfork/rsrc"
    let destinationFork = destinationPath + "/..namedfork/rsrc"
    let sourceFile: OwnedDescriptor
    switch diskImageOpenPathWithinCopyClock(sourceFork, O_RDONLY | O_CLOEXEC) {
    case .opened(let fork):
        sourceFile = fork
    case .failed:
        // No source fork. The destination is an existing saved inode on
        // the publish path: clear its fork instead of resurrecting it.
        switch diskImageOpenPathWithinCopyClock(destinationFork, O_RDWR | O_CLOEXEC) {
        case .failed: return true
        case .stopped: return false
        case .opened(let stale):
            guard let staleSize = descriptorSize(stale.raw) else { return false }
            if staleSize == 0 { return true }
            return diskImageFtruncateWithinCopyClock(stale.raw, 0) == true
        }
    case .stopped:
        return false
    }
    guard let destinationFile = diskImageOpenPathWithinCopyClock(
        destinationFork,
        O_RDWR | O_CREAT | O_CLOEXEC,
        mode_t(0o600)
    ).descriptor() else { return false }
    // A shrunk fork must not keep its stale tail bytes.
    guard diskImageFtruncateWithinCopyClock(destinationFile.raw, 0) == true else { return false }
    let copied = copyFileLeavingDetachReserve(
        from: sourceFile.raw,
        to: destinationFile.raw,
        mayContinue: { _ in mayContinue() },
        copyXattr: { _, _ in true }
    )
    if let size = descriptorSize(destinationFile.raw) {
        trace.noteFork(Int(size))
    }
    return copied
}

func pathForFileDescriptor(_ fd: Int32) -> String? {
    // Inner nil: a finished failure. Outer nil: the copy clock.
    let path = diskImageValueWithinCopyClock(duplicating: fd) { copy -> String? in
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        // Darwin's pointer overlay. The variadic C `fcntl` is unavailable in Swift.
        let got = fcntl(copy, F_GETPATH, &buffer) == 0
        guard got else { return nil }
        let count = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    return path ?? nil
}

private func xattrListSize(_ fd: Int32) -> Int {
    flistxattr(fd, nil, 0, 0)
}

private func xattrList(_ fd: Int32, _ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int {
    flistxattr(fd, buffer, size, 0)
}

private func xattrValueSize(_ fd: Int32, _ name: UnsafePointer<CChar>) -> Int {
    fgetxattr(fd, name, nil, 0, 0, 0)
}

private func xattrValue(
    _ fd: Int32,
    _ name: UnsafePointer<CChar>,
    _ buffer: UnsafeMutableRawPointer?,
    _ size: Int
) -> Int {
    fgetxattr(fd, name, buffer, size, 0, 0)
}

private func xattrWrite(
    _ fd: Int32,
    _ name: UnsafePointer<CChar>,
    _ buffer: UnsafeRawPointer?,
    _ size: Int
) -> Int32 {
    fsetxattr(fd, name, buffer, size, 0, 0)
}

private func xattrRemove(_ fd: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
    fremovexattr(fd, name, 0)
}
#else
@_silgen_name("flistxattr")
private func rv_flistxattr(_ fd: Int32, _ list: UnsafeMutableRawPointer?, _ size: Int) -> Int

@_silgen_name("fgetxattr")
private func rv_fgetxattr(
    _ fd: Int32,
    _ name: UnsafePointer<CChar>,
    _ value: UnsafeMutableRawPointer?,
    _ size: Int
) -> Int

@_silgen_name("fsetxattr")
private func rv_fsetxattr(
    _ fd: Int32,
    _ name: UnsafePointer<CChar>,
    _ value: UnsafeRawPointer?,
    _ size: Int,
    _ flags: Int32
) -> Int32

private func xattrListSize(_ fd: Int32) -> Int {
    rv_flistxattr(fd, nil, 0)
}

private func xattrList(_ fd: Int32, _ buffer: UnsafeMutablePointer<CChar>?, _ size: Int) -> Int {
    guard let buffer else { return rv_flistxattr(fd, nil, size) }
    return buffer.withMemoryRebound(to: UInt8.self, capacity: size) { raw in
        rv_flistxattr(fd, raw, size)
    }
}

private func xattrValueSize(_ fd: Int32, _ name: UnsafePointer<CChar>) -> Int {
    rv_fgetxattr(fd, name, nil, 0)
}

private func xattrValue(
    _ fd: Int32,
    _ name: UnsafePointer<CChar>,
    _ buffer: UnsafeMutableRawPointer?,
    _ size: Int
) -> Int {
    rv_fgetxattr(fd, name, buffer, size)
}

private func xattrWrite(
    _ fd: Int32,
    _ name: UnsafePointer<CChar>,
    _ buffer: UnsafeRawPointer?,
    _ size: Int
) -> Int32 {
    rv_fsetxattr(fd, name, buffer, size, 0)
}

@_silgen_name("fremovexattr")
private func rv_fremovexattr(_ fd: Int32, _ name: UnsafePointer<CChar>) -> Int32

private func xattrRemove(_ fd: Int32, _ name: UnsafePointer<CChar>) -> Int32 {
    rv_fremovexattr(fd, name)
}
#endif
