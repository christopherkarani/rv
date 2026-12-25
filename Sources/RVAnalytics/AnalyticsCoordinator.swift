import Foundation
import RVDomain

public enum AnalyticsDecisionKind: String, Sendable, Equatable {
    case allow
    case deny
    case indeterminate
}

struct AnalyticsCounterState: Sendable, Equatable, Codable {
    var allowCount: Int
    var denyCount: Int
    var indeterminateCount: Int
    var lastFlushDay: String
    var enabledPackIDs: [String]
    var hosts: [String: String]
    /// Command counts drained from the CLI's file, waiting for the next
    /// daily send. Optional so a counters file from before it still loads.
    var commands: [String: Int]?

    static let empty = AnalyticsCounterState(
        allowCount: 0,
        denyCount: 0,
        indeterminateCount: 0,
        lastFlushDay: "",
        enabledPackIDs: [],
        hosts: [:],
        commands: nil
    )
}

public actor AnalyticsCoordinator {
    private let paths: AnalyticsPaths
    private let preferences: AnalyticsPreferences
    private let identity: AnalyticsIdentity
    private let sink: any AnalyticsSink
    private let productVersion: String
    private let platform: PlatformSnapshot
    private var state: AnalyticsCounterState
    private var installSent: Bool
    private var firstStopSent: Bool
    private let persistDelay: Duration
    /// The deferred counters write, while it is scheduled and has not run.
    private var pendingPersist: Task<Void, Never>?
    /// Tells a deferred write that woke late (after `persistPendingNow`
    /// took its place) that it is no longer the pending one.
    private var pendingPersistGeneration: UInt64 = 0

    /// How long decision counts may sit in memory before the counters file
    /// is rewritten. rvd records every decision, and writing the file (an
    /// atomic replace with fsync, ~2 ms on Linux) per decision kept the disk
    /// busy and queued work on this actor at a few hundred decisions a second.
    public static let defaultPersistDelay: Duration = .seconds(1)

    public init(
        paths: AnalyticsPaths,
        preferences: AnalyticsPreferences,
        identity: AnalyticsIdentity,
        sink: any AnalyticsSink,
        productVersion: String,
        platform: PlatformSnapshot,
        persistDelay: Duration = AnalyticsCoordinator.defaultPersistDelay
    ) {
        self.paths = paths
        self.persistDelay = persistDelay
        self.preferences = preferences
        self.identity = identity
        self.sink = sink
        self.productVersion = productVersion
        self.platform = platform
        self.state = Self.loadState(paths: paths)
        self.installSent = FileManager.default.fileExists(atPath: paths.installSentFile.path)
        self.firstStopSent = FileManager.default.fileExists(atPath: paths.firstStopSentFile.path)
        if state.hosts.isEmpty {
            state.hosts = Self.loadHosts(paths: paths)
        }
    }

    /// Read again each time: turning reports off in `config.json` takes
    /// effect at once, without restarting rvd.
    public var isEnabled: Bool { preferences.isEnabled && AnalyticsPreferences.load(from: paths).isEnabled }

    /// Whether a send may go now: rvd's start-up choice (environment and
    /// config) and the config file as it is now, so `rv analytics off`
    /// takes effect without restarting rvd. Read only where an event
    /// would go out, never per decision.
    private var sendsNow: Bool {
        preferences.isEnabled && AnalyticsPreferences.load(from: paths).isEnabled
    }

    public func recordDecision(_ kind: AnalyticsDecisionKind) {
        guard isEnabled else { return }
        switch kind {
        case .allow: state.allowCount += 1
        case .deny: state.denyCount += 1
        case .indeterminate: state.indeterminateCount += 1
        }
        schedulePersist()
    }

    /// Adds decisions counted elsewhere (the hook-local evaluator's spool)
    /// with one persist.
    public func recordDecisions(_ counts: [AnalyticsDecisionKind: Int]) {
        guard isEnabled, counts.isEmpty == false else { return }
        for (kind, count) in counts where count > 0 {
            switch kind {
            case .allow: state.allowCount += count
            case .deny: state.denyCount += count
            case .indeterminate: state.indeterminateCount += count
            }
        }
        persistState()
    }

    /// Records enabled pack identifiers for the next daily flush.
    ///
    /// - Parameter packIDs: Pack identifier strings (`PackID.rawValue`); this
    ///   stays `[String]` to keep the analytics boundary free of domain types.
    public func noteEnabledPacks(_ packIDs: [String]) {
        guard isEnabled else { return }
        let sorted = packIDs.sorted()
        // rvd notes the packs after every decision; they rarely change.
        guard sorted != state.enabledPackIDs else { return }
        state.enabledPackIDs = sorted
        persistState()
    }

    public func noteHosts(_ hosts: [String: String]) {
        guard isEnabled else { return }
        state.hosts = hosts
        persistHosts(hosts)
        persistState()
    }

    public func captureInstall(hosts: [String: String]) async {
        guard sendsNow else { return }
        guard installSent == false else {
            noteHosts(hosts)
            return
        }
        noteHosts(hosts)
        // Set before the send: a call that arrives meanwhile sends no second one.
        installSent = true
        let delivery = await sink.capture(
            makePayload(event: AnalyticsPayload.installEvent, extra: [:])
        )
        guard delivery == .accepted else {
            installSent = false
            return
        }
        try? Data("1".utf8).write(to: paths.installSentFile, options: .atomic)
    }

    /// Sends one product event (`AnalyticsEvent`). False when analytics is
    /// off or the send did not land.
    @discardableResult
    public func capture(_ event: AnalyticsEvent) async -> Bool {
        guard sendsNow else { return false }
        let delivery = await sink.capture(makePayload(event: event.name, extra: event.properties))
        return delivery == .accepted
    }

    /// Sends `first_stop` once per install: the first deny that was not a
    /// proof. `rule` is a built-in rule id or `custom`. Marked sent only when
    /// the send lands, so a failed send tries again on the next stop.
    public func captureFirstStopIfNeeded(rule: String, now: Date = Date()) async {
        guard firstStopSent == false, sendsNow else { return }
        firstStopSent = true
        let minutes = installedAt.map { Int(now.timeIntervalSince($0) / 60) }
        let landed = await capture(.firstStop(rule: rule, minutesSinceInstall: minutes))
        guard landed else {
            firstStopSent = false
            return
        }
        try? Data("1".utf8).write(to: paths.firstStopSentFile, options: .atomic)
    }

    /// When `install` was first sent (the marker's date): the start of
    /// "since install" counts. Nil before setup sent it.
    public var installedAt: Date? {
        (try? FileManager.default.attributesOfItem(atPath: paths.installSentFile.path))?[.creationDate] as? Date
            ?? (try? FileManager.default.attributesOfItem(atPath: paths.installSentFile.path))?[.modificationDate] as? Date
    }

    /// `rv uninstall`'s one-key reason (bold pass B7): the digit only,
    /// nothing else of the person's. False when analytics is off or the
    /// send did not land, so the screen never claims it was sent.
    public func captureLeaveReason(_ digit: Int) async -> Bool {
        guard (1...4).contains(digit), sendsNow else { return false }
        let delivery = await sink.capture(
            makePayload(event: AnalyticsPayload.leaveEvent, extra: ["reason": .int(digit)]))
        return delivery == .accepted
    }

    /// Emits `daily_active` at most once per calendar day (local), then takes what it
    /// sent off the counters. The day is stamped before the send, so a decision that
    /// arrives while it is under way does not send again; its count stays for next time.
    /// On transport failure, counters are kept and the day is still stamped so rvd does
    /// not retry on every evaluate; residual counts ride the next successful flush day.
    public func flushDailyIfNeeded(now: Date = Date()) async {
        guard isEnabled else { return }
        let day = Self.dayString(now)
        guard state.lastFlushDay != day else { return }
        guard sendsNow else {
            // Turned off since rvd started: today's counts are dropped,
            // never kept to go out later.
            _ = AnalyticsCommandCounts.drain(paths: paths)
            state.allowCount = 0
            state.denyCount = 0
            state.indeterminateCount = 0
            state.commands = nil
            state.lastFlushDay = day
            persistState()
            return
        }
        let sent = state
        state.lastFlushDay = day
        persistState()
        var extra: [String: AnalyticsPropertyValue] = [
            "allow_count": .int(sent.allowCount),
            "deny_count": .int(sent.denyCount),
            "indeterminate_count": .int(sent.indeterminateCount),
            "enabled_packs": .strings(sent.enabledPackIDs),
        ]
        for (host, status) in sent.hosts {
            extra["host_\(host)"] = .string(status)
        }
        // What the CLI counted since the last send joins what is waiting.
        let drained = AnalyticsCommandCounts.drain(paths: paths)
        if drained.isEmpty == false {
            state.commands = AnalyticsCommandCounts.merged(state.commands ?? [:], drained)
            persistState()
        }
        for (key, value) in AnalyticsCommandCounts.properties(state.commands ?? [:]) {
            extra[key] = value
        }
        let delivery = await sink.capture(
            makePayload(event: AnalyticsPayload.dailyActiveEvent, extra: extra)
        )
        guard delivery == .accepted else { return }
        state.allowCount -= sent.allowCount
        state.denyCount -= sent.denyCount
        state.indeterminateCount -= sent.indeterminateCount
        state.commands = nil
        persistState()
    }

    private func makePayload(
        event: String,
        extra: [String: AnalyticsPropertyValue]
    ) -> AnalyticsPayload {
        var properties: [String: AnalyticsPropertyValue] = [
            "rv_version": .string(productVersion),
            "macos_version": .string(platform.osVersion),
            "macos_build": .string(platform.osBuild),
        ]
        for (key, value) in extra {
            properties[key] = value
        }
        return AnalyticsPayload(
            event: event,
            distinctID: identity.distinctID,
            properties: properties
        )
    }

    /// Writes decision counts still waiting for the deferred write now, and
    /// cancels that write. rvd calls this before an orderly exit (idle, or
    /// its binary replaced on disk). No-op when nothing is pending.
    public func persistPendingNow() {
        guard let pending = pendingPersist else { return }
        pending.cancel()
        pendingPersist = nil
        pendingPersistGeneration &+= 1
        persistPendingState()
    }

    /// Coalesces decision-count writes: at most one per `persistDelay`. A
    /// crash or kill (including SIGTERM, which rvd does not handle) loses at
    /// most that long's counts, the same kind of loss the best-effort writes
    /// (`try?`) and rvd's detached per-decision task already accept. The
    /// daily flush and every other change write at once.
    private func schedulePersist() {
        guard persistDelay > .zero else {
            persistState()
            return
        }
        guard pendingPersist == nil else { return }
        pendingPersistGeneration &+= 1
        let generation = pendingPersistGeneration
        let delay = persistDelay
        pendingPersist = Task {
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            self.runScheduledPersist(generation: generation)
        }
    }

    private func runScheduledPersist(generation: UInt64) {
        guard pendingPersist != nil, generation == pendingPersistGeneration else { return }
        pendingPersist = nil
        persistPendingState()
    }

    /// A deferred write never creates the config directory: if it is gone
    /// (removed while rvd ran, or a test's temporary root), the counts stay
    /// in memory for the next write that does.
    private func persistPendingState() {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: paths.configDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return }
        persistState()
    }

    private func persistState() {
        try? FileManager.default.createDirectory(at: paths.configDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: paths.countersFile, options: .atomic)
    }

    private func persistHosts(_ hosts: [String: String]) {
        try? FileManager.default.createDirectory(at: paths.configDirectory, withIntermediateDirectories: true)
        guard JSONSerialization.isValidJSONObject(hosts),
              let data = try? JSONSerialization.data(withJSONObject: hosts)
        else { return }
        try? data.write(to: paths.hostsFile, options: .atomic)
    }

    private static func loadState(paths: AnalyticsPaths) -> AnalyticsCounterState {
        guard let data = FileManager.default.contents(atPath: paths.countersFile.path),
              let decoded = try? JSONDecoder().decode(AnalyticsCounterState.self, from: data)
        else {
            return .empty
        }
        return decoded
    }

    private static func loadHosts(paths: AnalyticsPaths) -> [String: String] {
        guard let data = FileManager.default.contents(atPath: paths.hostsFile.path),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = root.asObject
        else {
            return [:]
        }
        var hosts: [String: String] = [:]
        for (key, value) in object {
            guard let string = value.string else {
                return [:]
            }
            hosts[key] = string
        }
        return hosts
    }

    private static func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

public enum AnalyticsBootstrap {
    /// Creates a coordinator for setup / rvd using the live filesystem and identity store.
    ///
    /// Returns `nil` when `HOME` is missing or analytics is opted out.
    /// `createsIdentity` false never writes: with no id on this machine it
    /// is nil too (`rv uninstall`, which must leave nothing behind).
    public static func makeLive(
        productVersion: String,
        sink: (any AnalyticsSink)? = nil,
        createsIdentity: Bool = true,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AnalyticsCoordinator? {
        guard let paths = AnalyticsPaths.makeFromEnvironment(environment: environment) else {
            return nil
        }
        let preferences = AnalyticsPreferences.load(from: paths, environment: environment)
        guard preferences.isEnabled else {
            return nil
        }
        let identity: AnalyticsIdentity
        if createsIdentity {
            do {
                identity = try AnalyticsIdentity.loadOrCreate(in: paths, environment: environment)
            } catch {
                return nil
            }
        } else {
            guard let existing = AnalyticsIdentity.load(in: paths) else { return nil }
            identity = existing
        }
        let resolvedSink: any AnalyticsSink
        if let sink {
            resolvedSink = sink
        } else {
            let key = AnalyticsCredentials.apiKey(environment: environment)
            if key.isEmpty {
                resolvedSink = NoOpAnalyticsSink()
            } else {
                resolvedSink = PostHogSink(
                    apiKey: key,
                    host: AnalyticsCredentials.host(environment: environment),
                    poster: URLSessionHTTPPoster()
                )
            }
        }
        return AnalyticsCoordinator(
            paths: paths,
            preferences: preferences,
            identity: identity,
            sink: resolvedSink,
            productVersion: productVersion,
            platform: .makeLive()
        )
    }
}
