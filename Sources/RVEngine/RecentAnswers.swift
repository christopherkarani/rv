import RVDomain

/// The last few long texts a pure derivation read, with its answers. One
/// check derives the same command's tokens and matching view from a dozen
/// places that hold no `EvaluationMemo` (unwrap, sinks, the launched-command
/// walk, the secret and scan guards, git and filesystem analysis and
/// apply): a 6 KB `rm --recursive …` run took 33 full shell parses and five
/// matching views. Each derivation kept here is a pure function of its
/// text, so a kept answer is the one a fresh derivation gives. Short texts
/// derive faster than they compare, so they are not kept.
struct RecentAnswers<Answer: Sendable>: Sendable {
    static var shortestKept: Int { 512 }
    static var capacity: Int { 8 }

    private var entries: [(text: String, answer: Answer)] = []

    init() {}

    func answer(for text: String) -> Answer? {
        entries.last(where: { $0.text == text })?.answer
    }

    mutating func keep(_ answer: Answer, for text: String) {
        if entries.contains(where: { $0.text == text }) { return }
        entries.append((text, answer))
        if entries.count > Self.capacity { entries.removeFirst() }
    }
}

extension Locked {
    /// `derive(text)`, or the answer kept for `text` when it is long.
    func remembered<Answer: Sendable>(
        _ text: String, _ derive: (String) -> Answer
    ) -> Answer where Value == RecentAnswers<Answer> {
        guard text.utf8.count >= Value.shortestKept else { return derive(text) }
        if let known = withLock({ $0.answer(for: text) }) { return known }
        let made = derive(text)
        withLock { $0.keep(made, for: text) }
        return made
    }
}
