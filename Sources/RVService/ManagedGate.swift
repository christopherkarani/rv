import Foundation
import RVDomain
import RVIsolation
import RVPacks
import RVPolicy
import Synchronization

/// Organization gate requirements (`gate` in the signed managed policy),
/// read by every evaluation door.
///
/// The installed bundle is verified (ownership chain, Ed25519 signature,
/// anti-rollback serial) on load. Hooks run on every tool call, so the
/// verified state is cached briefly; a policy change applies within
/// `cacheLifetime`.
public enum ManagedGate {
    /// The safety level evaluation actually uses: the user's and repo's
    /// setting, raised to strict by the organization gate. For display
    /// (`rv safety`, `rv doctor`), so they match what hooks enforce.
    public static func effectiveSafety(home: HomeDirectory?, workspace: URL?) -> SafetyLevel {
        safety(SafetyStore.loadEffective(home: home, workspace: workspace), home: home)
    }

    static let cacheLifetime: TimeInterval = 5

    /// Tests set this to evaluate under a given managed state without a
    /// root-owned bundle on disk.
    @TaskLocal static var override: ManagedPolicyState?

    private struct Cached {
        var state: ManagedPolicyState
        /// `gate.requirePacks` of the installed bundle when it is signed and
        /// root-owned but `state` is invalid (for example the user-owned
        /// anti-rollback serial file is corrupt or locked).
        var signedPacks: [PackID]
        /// `shell.rules` of that signed bundle, kept the same way (F5).
        var signedShellRules: [TypedRule]
        var configDirectory: String
        var loadedAt: Date
    }

    private static let cache = Mutex<Cached?>(nil)

    static func state(home: HomeDirectory?, now: Date = Date()) -> ManagedPolicyState {
        loaded(home: home, now: now).state
    }

    private static func loaded(home: HomeDirectory?, now: Date = Date())
        -> (state: ManagedPolicyState, signedPacks: [PackID], signedShellRules: [TypedRule])
    {
        if let override {
            return (override, override.policy?.gate.requirePacks ?? [], override.policy?.shell.typedRules ?? [])
        }
        let configDirectory = home.map { RVPolicyPaths.configDirectory(home: $0) }
        let key = configDirectory?.path ?? ""
        if let cached = cache.withLock({ $0 }),
           cached.configDirectory == key,
           now.timeIntervalSince(cached.loadedAt) < cacheLifetime,
           now >= cached.loadedAt {
            return (cached.state, cached.signedPacks, cached.signedShellRules)
        }
        let state = configDirectory.map { ManagedPolicyLocation.installed.load(serialsIn: $0) }
            ?? ManagedPolicyLocation.installed.load()
        if let configDirectory { ManagedGateAudit.observe(state, configDirectory: configDirectory) }
        let signedPacks: [PackID]
        let signedShellRules: [TypedRule]
        switch state {
        case .active(let bundle):
            signedPacks = bundle.policy.gate.requirePacks
            signedShellRules = bundle.policy.shell.typedRules
        case .none:
            signedPacks = []
            signedShellRules = []
        case .invalid:
            // The serial check reads a user-owned file, so a same-user
            // process can make it fail. That must not drop the packs or
            // the shell rules a signed, root-owned bundle requires.
            let signed = ManagedPolicyLocation.installed.load().policy
            signedPacks = signed?.gate.requirePacks ?? []
            signedShellRules = signed?.shell.typedRules ?? []
        }
        cache.withLock {
            $0 = Cached(
                state: state, signedPacks: signedPacks, signedShellRules: signedShellRules, configDirectory: key,
                loadedAt: now)
        }
        return (state, signedPacks, signedShellRules)
    }

    /// Packs the organization requires on every door. An invalid bundle
    /// still contributes the packs its signed policy names when only the
    /// user-owned serial check failed; it also forces strict safety (see
    /// `safety`).
    public static func requiredPacks(home: HomeDirectory?) -> [PackID] {
        loaded(home: home).signedPacks
    }

    /// The organization's shell rules (`shell.rules`, F5), which every door
    /// merges last, restrict-only. Like `requiredPacks`, an invalid bundle
    /// still contributes the rules of its signed policy when only the
    /// user-owned serial check failed.
    public static func requiredShellRules(home: HomeDirectory?) -> [TypedRule] {
        loaded(home: home).signedShellRules
    }

    /// Required pack IDs that name no bundled pack. The policy parser checks
    /// only their syntax, so a typo (`cloud.aw`) or a category name
    /// (`cloud`) would read as enforced while nothing compiles for it.
    public static func unknownRequiredPacks(_ ids: [PackID]) -> [PackID] {
        guard ids.isEmpty == false, let index = try? PackRegistry.loadIndex() else { return [] }
        let known = Set(index.packIDs)
        return ids.filter { known.contains($0) == false }
    }

    /// `mode` forced to `.enforce` while an organization gate applies (or a
    /// managed bundle is present but untrustworthy): observe mode, which a
    /// same-user process can turn on through the environment or
    /// `config.json`, would otherwise switch every gate requirement off.
    static func guardMode(_ mode: GuardMode, home: HomeDirectory?) -> GuardMode {
        switch state(home: home) {
        case .none:
            return mode
        case .invalid:
            return .enforce
        case .active(let bundle):
            let gate = bundle.policy.gate
            let organizationRules = bundle.policy.shell.rules.isEmpty == false
            return gate.requireStrictSafety || gate.requirePacks.isEmpty == false || organizationRules ? .enforce : mode
        }
    }

    /// True while the organization pins enforce: observe mode, global or
    /// per host, has no effect on evaluation then (`rv host list`).
    public static func pinsEnforce(home: HomeDirectory?) -> Bool {
        guardMode(.observe, home: home) == .enforce
    }

    /// `level` raised to strict when the organization requires it, or when
    /// a managed bundle is present but cannot be trusted (fail closed).
    static func safety(_ level: SafetyLevel, home: HomeDirectory?) -> SafetyLevel {
        switch state(home: home) {
        case .none:
            return level
        case .invalid:
            return .strict
        case .active(let bundle):
            return bundle.policy.gate.requireStrictSafety ? .strict : level
        }
    }
}
