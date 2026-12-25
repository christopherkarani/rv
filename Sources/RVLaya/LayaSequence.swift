import Foundation

/// One typed question, in upstream Laya shape.
public struct LayaQuestion: Sendable {
    public enum Kind: String, Sendable {
        case choice
        case score
        case noul

        public var qtype: Int32 {
            switch self {
            case .choice: return 0
            case .score: return 1
            case .noul: return 2
            }
        }
    }

    public var kind: Kind
    public var instructions: String
    /// Ordered (label, criterion) for choice; ordered levels for score
    /// (label is ignored); empty for noul.
    public var options: [(label: String, criterion: String)]

    public init(kind: Kind, instructions: String, options: [(label: String, criterion: String)]) {
        self.kind = kind
        self.instructions = instructions
        self.options = options
    }

    /// Option texts exactly as upstream `render_options` builds them.
    public var renderedOptions: [String] {
        switch kind {
        case .choice:
            return options.map { $0.criterion.isEmpty ? $0.label : "\($0.label): \($0.criterion)" }
        case .score:
            return options.enumerated().map { "level \($0.offset): \($0.element.criterion)" }
        case .noul:
            return ["false: no, the statement does not hold", "true: yes, the statement holds"]
        }
    }
}

/// Token sequence for one question: `[CLS] <type> question: ins [SEP]
/// [MASK] opt0 [MASK] opt1 ... [SEP] state [SEP]` (upstream `build_sequence`).
public struct LayaSequence: Sendable, Equatable {
    public var ids: [Int32]
    public var markers: [Int32]
    public var qtype: Int32
    /// The state did not fit the sequence budget (or an option marker
    /// fell outside it): the model is answering about a partial input.
    public var truncated: Bool = false

    /// `text` with every mask token in it a space. Bytes, as
    /// `LayaTokenizer.splitAddedTokens` matches them: a combining mark after
    /// `<mask>` hides it from a String search, not from the tokenizer.
    static func unmasked(_ text: String, token: String) -> String {
        let token = Array(token.utf8)
        let bytes = Array(text.utf8)
        guard token.isEmpty == false else { return text }
        var kept: [UInt8] = []
        kept.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index...].starts(with: token) {
                kept.append(UInt8(ascii: " "))
                index += token.count
            } else {
                kept.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: kept, as: UTF8.self)
    }

    public static func build(
        tokenizer: LayaTokenizer,
        state: String,
        question: LayaQuestion,
        maxLen: Int = 1024,
        headMaxLen: Int = 256
    ) -> LayaSequence {
        let headText = "\(question.kind.rawValue) question: \(unmasked(question.instructions, token: tokenizer.maskToken))"
        var headIDs = tokenizer.encode(headText)
        var optIDs: [[Int32]] = question.renderedOptions.map { opt in
            [tokenizer.maskID] + Array(tokenizer.encode(" " + unmasked(opt, token: tokenizer.maskToken)).prefix(48))
        }
        var optBudget = headMaxLen - optIDs.reduce(0) { $0 + $1.count }
        if optBudget < 16 {
            let per = max(4, (headMaxLen - 16) / max(1, optIDs.count))
            optIDs = optIDs.map { Array($0.prefix(per)) }
            optBudget = headMaxLen - optIDs.reduce(0) { $0 + $1.count }
        }
        headIDs = Array(headIDs.prefix(max(8, optBudget)))
        var ids: [Int32] = [tokenizer.clsID] + headIDs + [tokenizer.sepID]
        var markers: [Int32] = []
        for opt in optIDs {
            markers.append(Int32(ids.count))
            ids.append(contentsOf: opt)
        }
        ids.append(tokenizer.sepID)
        let room = max(0, maxLen - ids.count - 1)
        // Bounded encode: truncation (token or symbol-cap) is reported
        // without encoding the whole untrusted state first.
        let state = tokenizer.encodeBounded(unmasked(state, token: tokenizer.maskToken), maxTokens: room)
        var truncated = state.truncated
        ids.append(contentsOf: state.ids)
        ids.append(tokenizer.sepID)
        ids = Array(ids.prefix(maxLen))
        let keptMarkers = markers.filter { Int($0) < maxLen }
        if keptMarkers.count != markers.count { truncated = true }
        markers = keptMarkers
        return LayaSequence(ids: ids, markers: markers, qtype: question.kind.qtype, truncated: truncated)
    }
}
