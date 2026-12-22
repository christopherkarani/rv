import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVLaya
import RVPolicy

extension JudgeRuntime {
    /// Which result a judge-log row describes: the enforced verdict, or the
    /// observe-mode would-be verdict.
    enum LogSubject {
        case live(EvaluationResult)
        case wouldBe(EvaluationResult)
    }

    /// Hash-only row (never command text), laya-guard parity. The subject
    /// is the post-judge result and `action` is the threshold-resolved
    /// action, so would-block rates read correctly.
    static func logRow(
        guardMode: GuardMode,
        subject: LogSubject,
        verdict: LayaVerdict?,
        action: LayaVerdict.Action?,
        engine: JudgeEngine,
        note: String?,
        now: Date,
        isPeek: Bool,
        operatingPoint: LayaThresholds? = nil
    ) -> GatedEffect.JudgeLogRow {
        func kind(_ decision: Decision) -> GatedEffect.JudgeLogRow.Verdict {
            switch decision {
            case .allow: .allow
            case .deny: .deny
            case .indeterminate: .indeterminate
            }
        }
        let described: EvaluationResult
        let rowSubject: GatedEffect.JudgeLogRow.Subject
        switch subject {
        case .live(let live):
            described = live
            rowSubject = .live(kind(live.decision))
        case .wouldBe(let wouldBe):
            described = wouldBe
            let rule: String?
            if case .deny(let deny) = wouldBe.decision { rule = deny.ruleID.rawValue } else { rule = nil }
            rowSubject = .wouldBe(kind(wouldBe.decision), rule: rule)
        }
        return GatedEffect.JudgeLogRow(
            at: now,
            guardMode: guardMode,
            engine: engine,
            hash: String(RVDigest.sha256Hex([UInt8](described.matchingView.rawValue.utf8)).prefix(16)),
            subject: rowSubject,
            note: note,
            isPeek: isPeek,
            score: verdict.map { verdict in
                GatedEffect.JudgeLogRow.Score(
                    choice: verdict.choice.rawValue,
                    action: (action ?? verdict.action()).rawValue,
                    risk: (verdict.risk * 1000).rounded() / 1000,
                    malicious: (verdict.malicious * 10000).rounded() / 10000,
                    checkpoint: verdict.checkpoint,
                    milliseconds: (verdict.latencyMilliseconds * 10).rounded() / 10,
                    truncated: verdict.truncated,
                    thresholds: operatingPoint
                )
            }
        )
    }

    /// How long a judge-log append waits for another writer's lock.
    static let logLockTimeout: Duration = .milliseconds(200)

    /// Appends one row to `<config>/judge-log.jsonl`. Best effort: a row
    /// that does not land is reported through `dropLog`, and the verdict
    /// stands. Returns whether the row landed.
    @discardableResult
    static func appendLog(
        _ row: GatedEffect.JudgeLogRow,
        home: HomeDirectory,
        lockTimeout: Duration = logLockTimeout,
        dropLog: AuditDropLog = .shared
    ) -> Bool {
        let file = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("judge-log.jsonl")
        var object: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: row.at),
            "guard": row.guardMode.rawValue,
            "engine": row.engine.rawValue,
            "hash": row.hash,
        ]
        switch row.subject {
        case .wouldBe(let verdict, let rule):
            object["wouldBe"] = verdict.rawValue
            if let rule { object["wouldBeRule"] = rule }
            object["live"] = "allow"
        case .live(let verdict):
            object["live"] = verdict.rawValue
        }
        if let note = row.note { object["note"] = note }
        if row.isPeek { object["peek"] = true }
        if row.isLateResult { object["lateOf"] = true }
        if let call = row.call { object["call"] = call }
        if let score = row.score {
            object["choice"] = score.choice
            object["action"] = score.action
            object["risk"] = score.risk
            object["malicious"] = score.malicious
            object["checkpoint"] = score.checkpoint
            object["ms"] = score.milliseconds
            if score.truncated { object["truncated"] = true }
            // Only a bundle (v3) operating point is logged; the fixed
            // thresholds are implied by its absence.
            if let thresholds = score.thresholds {
                object["thresholds"] = ["block": thresholds.block, "review": thresholds.review]
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return false }
        // rvd and the hook-local evaluator both append here: a flocked
        // O_APPEND write keeps every row whole across processes, and never
        // replaces a file another writer just created. Best effort, so a
        // lock another process holds costs at most `logLockTimeout`.
        do {
            try JSONLAppendLog.append(data, to: file, sync: false, lockTimeout: lockTimeout)
            return true
        } catch {
            dropLog.report(.judgeLog, file: file, consequence: "the verdict stood without its judge-log record")
            return false
        }
    }
}
