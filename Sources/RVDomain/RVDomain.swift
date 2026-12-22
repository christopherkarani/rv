#if os(macOS) && !arch(arm64)
#error("rv v1 is Apple Silicon only")
#endif

public enum RVDomain {}

public let dayOnePackIDs: [PackID] = [
    PackID(unchecked: "core.filesystem"),
    PackID(unchecked: "core.git"),
    PackID(unchecked: "system.disk"),
]
