import Foundation

/// Turns dictated punctuation ("hello comma world period") into marks, and
/// leaves the word alone when it is talked about ("the trial period", "a
/// period of time", "type the slash key"). Deterministic and fast, so the
/// live preview runs the same rules and shows what will be pasted.
///
/// Context rules:
/// - A word in front that makes the command a noun ("the", "a", "trial",
///   "grace", "this") keeps it a word.
/// - "period" followed by "of" is a word.
/// - "slash" joins its neighbours ("and slash or" → "and/or"), or starts a
///   command after a verb such as "type" or at the start ("slash help" →
///   "/help").
/// English only.
public enum SpokenPunctuation {
    private enum Mark {
        case trailing(String) // attaches to the word before it
        case slash
    }

    /// Longest spoken form first.
    private static let commands: [(words: [String], mark: Mark)] = [
        (["question", "mark"], .trailing("?")),
        (["exclamation", "point"], .trailing("!")),
        (["exclamation", "mark"], .trailing("!")),
        (["full", "stop"], .trailing(".")),
        (["forward", "slash"], .slash),
        (["semicolon"], .trailing(";")),
        (["semi", "colon"], .trailing(";")),
        (["period"], .trailing(".")),
        (["comma"], .trailing(",")),
        (["colon"], .trailing(":")),
        (["slash"], .slash),
    ]

    /// Words that, right before a command, make it a noun.
    private static let nounMarkers: Set<String> = [
        "the", "a", "an", "this", "that", "these", "those", "each", "every", "any",
        "no", "one", "another", "which", "what", "per", "my", "your", "our", "their",
        "his", "her", "its", "trial", "grace", "waiting", "time", "billing", "cooling",
        "free", "rest", "holding", "probation", "same", "first", "last", "next",
        "final", "second", "third", "single", "double", "word", "say", "said",
        "called", "spelled",
    ]

    /// Verbs after which "slash" starts a command ("type slash compact").
    private static let commandVerbs: Set<String> = [
        "type", "run", "use", "press", "enter", "hit", "try", "call", "invoke", "do",
    ]

    static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func stripTrailingPunctuation(_ word: String) -> String {
        var w = word
        while let last = w.last, ".,;:!?".contains(last) { w.removeLast() }
        return w
    }

    private static func lowercasingFirst(_ word: String) -> String {
        let letters = word.filter(\.isLetter)
        guard letters != "I", !word.hasPrefix("I'"),
              letters.filter(\.isUppercase).count == 1,
              letters.first?.isUppercase == true else { return word }
        return word.prefix(1).lowercased() + word.dropFirst()
    }

    private static func capitalizingFirst(_ word: String) -> String {
        guard let first = word.first, first.isLowercase else { return word }
        return first.uppercased() + word.dropFirst()
    }

    /// Applies the rules to a word list (punctuation attached to words, as
    /// the engines return it).
    public static func apply(_ words: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        var capitalizeNext = false
        var lowercaseNext = false
        var pendingSlashPrefix = false
        var joinNext = false

        func push(_ word: String) {
            var w = word
            if pendingSlashPrefix {
                w = "/" + lowercasingFirst(w)
                pendingSlashPrefix = false
            }
            if capitalizeNext { w = capitalizingFirst(w) }
            else if lowercaseNext { w = lowercasingFirst(w) }
            capitalizeNext = false
            lowercaseNext = false
            out.append(w)
        }

        while i < words.count {
            let matched = commands.first { command in
                guard i + command.words.count <= words.count else { return false }
                return command.words.indices.allSatisfy { key(words[i + $0]) == command.words[$0] }
            }
            guard let command = matched else {
                push(words[i])
                i += 1
                continue
            }
            let previous = i > 0 ? key(words[i - 1]) : ""
            let next = i + command.words.count < words.count ? key(words[i + command.words.count]) : ""
            let isNoun = nounMarkers.contains(previous)
                || (command.words == ["period"] && next == "of")
            if isNoun {
                for j in 0..<command.words.count { push(words[i + j]) }
                i += command.words.count
                continue
            }
            // Punctuation the engine attached to the spoken command word
            // ("period." or "comma,") belongs to the command, not the text.
            switch command.mark {
            case .trailing(let mark):
                guard let last = out.popLast() else {
                    i += command.words.count
                    continue // nothing to attach to
                }
                out.append(stripTrailingPunctuation(last) + mark)
                capitalizeNext = ".?!".contains(mark)
                lowercaseNext = !capitalizeNext
            case .slash:
                let previousEndsSentence = out.last.map { ".?!:".contains($0.last ?? " ") } ?? true
                if out.isEmpty || previousEndsSentence || commandVerbs.contains(previous) {
                    pendingSlashPrefix = true
                } else if let last = out.popLast() {
                    // Join: "and" "slash" "or" → "and/or".
                    out.append(stripTrailingPunctuation(last) + "/")
                    joinNext = !next.isEmpty
                }
            }
            i += command.words.count
            if joinNext, i < words.count {
                let nextWord = lowercasingFirst(words[i])
                out[out.count - 1] += nextWord
                joinNext = false
                i += 1
            }
        }
        return out
    }

    public static func apply(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        return apply(words).joined(separator: " ")
    }
}

/// Pipeline stage for `SpokenPunctuation`.
public struct SpokenPunctuationStage: TranscriptStage {
    private let enabled: Bool

    public init(enabled: Bool) { self.enabled = enabled }

    public func process(_ text: String, context: DictationContext) async -> String {
        guard enabled else { return text }
        return SpokenPunctuation.apply(text)
    }
}
