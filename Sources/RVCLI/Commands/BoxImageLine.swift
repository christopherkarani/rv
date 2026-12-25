import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// What `rv claude` says while the box's files download the first time
/// (`MicroVMPrepareEvent` from `rv-microvm prepare`), in rv ink:
///
///     ⠋ Getting the agent image  312 of 1,010 MB · 1.2 MB/s · about 9 min left
///     ✓ Image     agent image 1.0 GB, downloaded once [5m 41s]
///
/// and, when it stops, one plain ✕ with what is kept and the next step,
/// never the helper's own words. Pure; `BoxRun` draws.
struct BoxImageProgress: Equatable, Sendable {
    /// One byte count and when it was seen (seconds since the start).
    struct Sample: Equatable, Sendable {
        var seconds: Double
        var done: Int64
    }

    private(set) var asset: MicroVMPrepareAsset?
    private(set) var done: Int64 = 0
    private(set) var total: Int64 = 0
    /// The biggest total seen for the image, for the ✓ line.
    private(set) var imageBytes: Int64 = 0
    private(set) var downloaded = false
    private(set) var waitingForOther = false
    private(set) var retry: (attempt: Int, limit: Int)? = nil
    private(set) var unpacking = false
    private(set) var layersDone = 0
    private(set) var layers = 0
    private var samples: [Sample] = []

    static func == (lhs: BoxImageProgress, rhs: BoxImageProgress) -> Bool {
        lhs.asset == rhs.asset && lhs.done == rhs.done && lhs.total == rhs.total && lhs.imageBytes == rhs.imageBytes
            && lhs.downloaded == rhs.downloaded && lhs.waitingForOther == rhs.waitingForOther
            && lhs.retry?.attempt == rhs.retry?.attempt && lhs.retry?.limit == rhs.retry?.limit
            && lhs.unpacking == rhs.unpacking && lhs.samples == rhs.samples
            && lhs.layersDone == rhs.layersDone && lhs.layers == rhs.layers
    }

    /// Takes one event seen `seconds` after the download began.
    mutating func take(_ event: MicroVMPrepareEvent, at seconds: Double) {
        switch event {
        case .downloading(let asset, let done, let total):
            if self.asset != asset { samples = [] }
            self.asset = asset
            self.done = done
            self.total = total
            retry = nil
            unpacking = false
            downloaded = true
            if asset == .image { imageBytes = max(imageBytes, total) }
            samples.append(Sample(seconds: seconds, done: done))
            // Five seconds of samples are enough for a steady rate.
            samples.removeAll { $0.seconds < seconds - 5 }
        case .retrying(let asset, let attempt, let limit, let done, let total):
            self.asset = asset
            self.done = done
            self.total = total
            retry = (attempt, limit)
            samples = []
        case .layers(let done, let total):
            layersDone = done
            layers = total
        case .unpacking(let asset):
            self.asset = asset
            unpacking = true
            retry = nil
        case .waiting:
            waitingForOther = true
        case .failed(_, let done, let total):
            if done > 0 { self.done = done }
            if total > 0 { self.total = total }
        case .ready:
            break
        }
    }

    /// Bytes a second over the last few seconds, or nil before there is
    /// a steady one.
    var rate: Double? {
        guard let first = samples.first, let last = samples.last, last.seconds - first.seconds >= 2 else { return nil }
        let bytes = Double(last.done - first.done)
        guard bytes > 0 else { return nil }
        return bytes / (last.seconds - first.seconds)
    }

    /// The Image step's live row, as the v2 mockup draws it:
    ///
    ///     ⠹ Image     ━━━━━━━━━━━━──────────── 628 of 1,013 MB      1.2 MB/s
    ///                 layer 10 of 15 · about 5 min left
    var row: InkLiveRow {
        guard let asset else {
            return InkLiveRow(waitingForOther ? "waiting for another rv to get it" : BoxImageWords.checking)
        }
        if unpacking {
            return InkLiveRow(
                "unpacking", bar: InkLiveRow.Bar(done: 1, total: 1, shimmers: false),
                right: layers > 0 ? "\(layers) layers" : "")
        }
        var right = ""
        var warns = false
        if let retry {
            right = "reconnecting · \(retry.attempt) of \(retry.limit)"
            warns = true
        } else if let rate {
            right = BoxImageWords.speed(rate)
        }
        var under: [String] = []
        if asset == .image, layers > 0 { under.append("layer \(min(layers, layersDone + 1)) of \(layers)") }
        if asset != .image { under.append(BoxImageWords.name(asset)) }
        if retry == nil, let rate, total > done, let left = BoxImageWords.timeLeft(Double(total - done) / rate) {
            under.append(left)
        }
        if waitingForOther { under.append("one download for both") }
        return InkLiveRow(
            BoxImageWords.amount(done: done, total: total),
            bar: total > 0 ? InkLiveRow.Bar(done: done, total: total) : nil,
            right: right, rightWarns: warns, under: under.isEmpty ? nil : under.joined(separator: " · "))
    }

    /// The ✓ Image line's words, `agent image 1.0 GB · downloaded once,
    /// unpacked`; nil when nothing was downloaded, waited for or unpacked.
    var doneDetail: String? {
        let size = imageBytes > 0 ? " " + BoxImageWords.size(imageBytes) : ""
        if waitingForOther && downloaded == false { return "agent image\(size) · another rv got it" }
        if downloaded { return "agent image\(size) · downloaded once" + (unpacking ? ", unpacked" : "") }
        return unpacking ? "agent image · unpacked" : nil
    }

    /// `doneDetail` for a narrow window: `1.0 GB · downloaded once`.
    var doneShort: String? {
        let size = imageBytes > 0 ? BoxImageWords.size(imageBytes) + " · " : ""
        if waitingForOther && downloaded == false { return size + "another rv got it" }
        if downloaded { return size + "downloaded once" }
        return unpacking ? "unpacked" : nil
    }

    /// The ✕ for a stopped download: what happened, what is kept, and the
    /// command that picks it up. `again` is the command the person typed.
    func refusal(_ why: MicroVMPrepareFailure, again: String, host: BoxHost = .here) -> BoxRefusal {
        let name = BoxImageWords.name(asset ?? .image)
        let at = done > 0 ? " at " + BoxImageWords.amount(done: done, total: total) : ""
        switch why {
        case .network:
            return BoxRefusal(
                why: "The download of \(name) stopped\(at) (the connection dropped).",
                fix: "what arrived is kept, so it picks up from there: \(again)")
        case .disk:
            let needed = total > done ? " about " + BoxImageWords.size((total - done) * 2) + " free," : ""
            return BoxRefusal(
                why: "\(host.thisFirst)'s disk is full, so \(name) could not download.",
                fix: "free\(needed) then: \(again)")
        case .verify:
            return BoxRefusal(
                why: "\(name.prefix(1).uppercased() + name.dropFirst()) that arrived didn't match rv's pinned copy, so rv threw it away.",
                fix: "download it again: \(again)")
        case .other:
            return BoxRefusal(why: "\(name.prefix(1).uppercased() + name.dropFirst()) could not be set up.", fix: "rv doctor")
        }
    }
}

/// The words, numbers and units of `BoxImageProgress`.
enum BoxImageWords {
    static let checking = "checking the agent image"

    /// One true thing about the box, said under a long download (after
    /// ``factsAfter`` seconds), a new one every ``factSeconds``.
    static func fact(agent: String, seconds: Double, host: BoxHost = .here) -> String? {
        guard seconds >= factsAfter else { return nil }
        let facts = [
            "Your real keys stay on \(host.this); \(BoxStartSteps.agentLabel(agent)) gets stand-ins.",
            "rv undo rewinds any turn, even one that deleted files.",
            "Ctrl-C keeps what arrived; the next start picks it up.",
            "This happens once. Later starts take about a second.",
        ]
        return "while you wait · " + facts[Int((seconds - factsAfter) / factSeconds) % facts.count]
    }

    static let factsAfter = 20.0
    static let factSeconds = 6.0

    static func name(_ asset: MicroVMPrepareAsset) -> String {
        switch asset {
        case .image: "the agent image"
        case .kernel: "the box's Linux kernel"
        case .initfs: "the box's start-up files"
        }
    }

    /// `312 of 1,010 MB`, `640 KB of 2 MB`, or `312 MB` with no total.
    static func amount(done: Int64, total: Int64) -> String {
        let unit: (divisor: Double, name: String) = max(done, total) >= 1_000_000 ? (1_000_000, "MB") : (1_000, "KB")
        func number(_ bytes: Int64) -> String { grouped(Int((Double(bytes) / unit.divisor).rounded(.down))) }
        guard total > 0 else { return "\(number(done)) \(unit.name)" }
        return "\(number(min(done, total))) of \(grouped(Int((Double(total) / unit.divisor).rounded()))) \(unit.name)"
    }

    /// `1.0 GB`, `656 MB`.
    static func size(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
        if bytes >= 1_000_000 { return "\(Int((Double(bytes) / 1_000_000).rounded())) MB" }
        return "\(max(1, Int((Double(bytes) / 1_000).rounded()))) KB"
    }

    /// `1.2 MB/s`, `840 KB/s`, `24 MB/s`.
    static func speed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 10_000_000 { return "\(Int((bytesPerSecond / 1_000_000).rounded())) MB/s" }
        if bytesPerSecond >= 1_000_000 { return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000) }
        return "\(max(1, Int((bytesPerSecond / 1_000).rounded()))) KB/s"
    }

    /// `about 9 min left`, `less than a minute left`; nil past a day.
    static func timeLeft(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds < 86_400 else { return nil }
        if seconds < 60 { return "less than a minute left" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 90 { return "about \(minutes) min left" }
        return "about \(Int((seconds / 3600).rounded())) h left"
    }

    /// `1,010`.
    static func grouped(_ value: Int) -> String {
        let digits = String(value)
        var out = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(character)
        }
        return out
    }
}
