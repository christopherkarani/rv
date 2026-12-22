import Foundation
import RVDomain
import RVLaya
import RVPolicy

extension JudgeRuntime {
    /// Bundle state as `config` would find it: `rv auto on` asks with the
    /// judge on before it turns it on.
    public static func bundleHealth(home: HomeDirectory?, config: GuardConfig) -> BundleHealth {
        guard config.judgeRuns else { return .off }
        if let resolved = resolvedJudge(home: home, config: config) {
            let problems = bundleProblems(engine: resolved.engine, dir: resolved.bundle)
            return problems.isEmpty
                ? .ok(engine: resolved.engine, bundle: resolved.bundle)
                : .invalid(engine: resolved.engine, dir: resolved.bundle, problems: problems)
        }
        // No selected bundle. If an install dir exists at all, it is a
        // broken install, not an absence. Check the explicit engine,
        // else FT (production default) before stock.
        for engine in config.judgeEngine.map({ [$0] }) ?? [JudgeEngine.ft, .laya] {
            if let expected = expectedBundleDir(engine: engine, home: home),
               BundleFilePresence.of(expected) != .absent {
                return .invalid(
                    engine: engine, dir: expected,
                    problems: bundleProblems(engine: engine, dir: expected)
                )
            }
        }
        // Nothing installed: point at the production (FT) bundle unless
        // another engine was explicitly selected.
        let installEngine = config.judgeEngine ?? .ft
        return .missing(
            engine: installEngine,
            expected: expectedBundleDir(engine: installEngine, home: home)
        )
    }
}
