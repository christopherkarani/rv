import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVLaya
import RVPolicy

extension JudgeRuntime {
    /// True when rvd judges with a bundle: the one it selects is on disk,
    /// valid or not. A selected bundle that cannot load is a failed judge
    /// run (review), never packs-only, so doctor and setup count it as
    /// installed: the judge agent must be there to answer for it.
    public static func selectsBundle(home: HomeDirectory?) -> Bool {
        resolvedJudge(home: home, config: GuardConfig.read(home: home)) != nil
    }

    /// Bundle state for doctor: distinguishes absent (packs-only is a
    /// choice) from present-but-invalid (a broken install that would
    /// silently run packs-only).
    public enum BundleHealth: Sendable {
        case off
        case ok(engine: JudgeEngine, bundle: URL)
        case invalid(engine: JudgeEngine, dir: URL, problems: [String])
        case missing(engine: JudgeEngine, expected: URL?)
    }

    public static func bundleHealth(home: HomeDirectory?) -> BundleHealth {
        let config = GuardConfig.read(home: home)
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

    static func bundleProblems(engine: JudgeEngine, dir: URL) -> [String] {
        var problems: [String] = []
        // Presence by `lstat`, as the loader checks it: a path that cannot be
        // checked is named as such, never as missing.
        func presence(_ name: String) -> BundleFilePresence {
            let found = BundleFilePresence.of(dir.appendingPathComponent(name))
            if case .unknown(let why) = found { problems.append("\(name) cannot be checked (\(why))") }
            return found
        }
        if presence("model.mlpackage") == .absent {
            problems.append("model.mlpackage missing")
        }
        switch engine {
        case .ft:
            let direct = presence("tokenizer.json")
            if direct == .absent, presence("tokenizer/tokenizer.json") == .absent {
                problems.append("tokenizer.json missing")
            }
            let configURL = dir.appendingPathComponent("config.json")
            if presence("config.json") == .present {
                if let data = try? Data(contentsOf: configURL),
                   let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    do { _ = try LayaVerdict.Action.configLabels(cfg) }
                    catch { problems.append("config labels are not allow/review/block") }
                    // The loader refuses the same calibration (bad bundle).
                    do { _ = try FineTunedCalibration.parse(cfg) }
                    catch { problems.append("config calibration invalid (temperature or thresholds)") }
                } else {
                    problems.append("config.json unparseable")
                }
            }
        case .laya:
            if presence("tokenizer/tokenizer.json") == .absent {
                problems.append("tokenizer/tokenizer.json missing")
            }
        }
        return problems
    }

    /// Expected install dir for an engine (valid or not). Used by doctor
    /// to name where the missing bundle should go.
    static func expectedBundleDir(engine: JudgeEngine, home: HomeDirectory?) -> URL? {
        guard let home else { return nil }
        let name = engine == .ft ? ftBundleName : stockBundleName
        return RVPolicyPaths.configDirectory(home: home)
            .appendingPathComponent("models/\(name)", isDirectory: true)
    }

    /// Fine-tuned bundle: the installed `models/laya-ft-v2-coreml`, whenever
    /// that path is there at all (`selectable`).
    static func ftBundleDir(home: HomeDirectory?) -> URL? {
        expectedBundleDir(engine: .ft, home: home).flatMap(selectable)
    }

    /// Stock bundle: the installed `models/laya-multilingual-coreml`,
    /// whenever that path is there at all (`selectable`). Only the CoreML
    /// judge is wired; a dir without `model.mlpackage` (ONNX-only, say)
    /// refuses on load rather than reading as judge-on.
    static func bundleDir(home: HomeDirectory?) -> URL? {
        expectedBundleDir(engine: .laya, home: home).flatMap(selectable)
    }

    /// `dir` unless the bundle dir itself is absent (`lstat` ENOENT): only
    /// no install at all is packs-only. A dir that is there in any form
    /// (empty, partial, a symlink, even one to nowhere, or a path that
    /// cannot be checked) is a broken install: selected, so its load
    /// refuses (review), and with no explicit engine a broken FT dir never
    /// falls back to the stock judge.
    static func selectable(_ dir: URL) -> URL? {
        BundleFilePresence.of(dir) == .absent ? nil : dir
    }

    /// v1 runtime context. Only signals already available at this layer:
    /// cwd plus workspace containment (`cwd-inside-repo` via the same
    /// repository-root probe the filesystem analyzer uses). Git counts stay
    /// nil — no cheap counts probe exists on this path (GitLiveProbe
    /// resolves the branch only; EvaluateSession computes no file counts).
    /// `agentTouched` stays empty — no session file-tracking exists yet,
    /// and v1 must not invent touched files from command text.
    ///
    /// Only `cwd-inside-repo: yes` is ever sent. Outside a repository the
    /// judge gets the bare command, never `cwd-inside-repo: no`: the v2
    /// checkpoint learned that line as a block signal. Measured on the
    /// Nov 19 eval, `rv --version` scores 0.001 bare, 0.003 with `yes` and
    /// 0.998 with `no`; model-only benign block rate is 18.4% bare, 10.0%
    /// in-repo and 70.1% with `no`, while dangerous recall is 91.5% bare
    /// and 92.2% in-repo, so the line buys nothing but false blocks. See
    /// docs/plans/laya-judge-decision-record.md. The context stays partial
    /// (`cwdInsideRepo` is nil), so judge-log rows still say so.
    static func judgeContext(cwd: WorkingDirectory?) -> JudgeContext {
        guard let raw = cwd?.rawValue, resolveExistingDirectory(raw) != nil else {
            return JudgeContext()
        }
        guard FilesystemLiveProbe.discoverRepositoryRoot(from: raw) != nil else {
            return JudgeContext()
        }
        return JudgeContext(cwdInsideRepo: true)
    }
}
