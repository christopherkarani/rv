public enum OutputMode: Equatable, Sendable {
    case robot
    case pretty

    /// Resolves pretty / robot from a probe and a requested mode.
    /// Probe `forbid.json` / `forbid.robot` covers flags and env even when `requested` is `.automatic`.
    public init(probe: ThemeProbe, requested: RequestedMode) {
        if probe.forbid.json || probe.forbid.robot {
            self = .robot
            return
        }
        switch requested {
        case .robot:
            self = .robot
        case .pretty:
            self = .pretty
        case .automatic:
            // The one look (2026-12-20): a pipe, a script and an agent get
            // the same words a person sees, without colour. JSON only with
            // --json / --robot.
            self = .pretty
        }
    }
}

public enum RequestedMode: Equatable, Sendable {
    case automatic
    case robot
    case pretty
}

/// Spec name. Prefer `OutputMode(probe:requested:)`.
@available(*, deprecated, renamed: "OutputMode.init(probe:requested:)")
public func resolveOutputMode(probe: ThemeProbe, requested: RequestedMode) -> OutputMode {
    OutputMode(probe: probe, requested: requested)
}
