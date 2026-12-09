import Foundation

/// The live preview and the final transcript, built from one source.
///
/// The dictation model (Parakeet TDT v3) re-reads the open part of the
/// recording a few times a second. A word it heard with at least `lag`
/// seconds of audio after it is shown as settled; the model rarely changes
/// such a word when more audio arrives. The streaming model fills in the
/// newest words after the last settled one, matched by time, and they show
/// dimmed until the dictation model has read them.
///
/// At a pause older than `keepSeconds` the settled words before it are frozen
/// and the next read starts in the middle of the pause, so every read stays
/// short. When no pause comes before the open part reaches `forceCutAfter`,
/// the widest gap between two words is used.
///
/// On key release the open part is read once more and appended to the frozen
/// words (`finalWords`). The preview and the pasted text therefore come from
/// the same model, the same audio and the same cuts, so what the user saw is
/// what is pasted, and the release only waits for one short read.
///
/// Times are seconds from the start of the recording. Pure logic.
public struct AlignedPreview: Sendable {
    /// Words before `windowStart`; they never change.
    public private(set) var frozen: [TimedWord] = []
    /// Start of the open part, in seconds.
    public private(set) var windowStart: TimeInterval = 0
    /// Seconds of audio before `windowStart` given to each read as context;
    /// the words heard there are already frozen and are dropped from the read.
    /// Without it, the first words after a cut are heard without the
    /// sentence before them, and long dictations lost accuracy (8.9 to 11.8 %
    /// errors against 7.0 % with 2 s, on 20 replayed dictations).
    public var leftContext: TimeInterval = 2
    /// See `transcript(stream:)`.
    public var seamTolerance: TimeInterval = 0.25
    /// Where the audio of a read starts: some context before the open part.
    public var readStart: TimeInterval {
        frozen.isEmpty ? windowStart : max(0, windowStart - leftContext)
    }
    /// The latest read of the open part.
    public private(set) var latest: [TimedWord] = []
    /// Audio end of the latest read.
    public private(set) var latestEnd: TimeInterval = 0
    /// Words of the read before a cut that lie after it. They were heard with
    /// the speech before the cut, so their case and punctuation are better
    /// than those of the first read of the new part.
    private var carry: [TimedWord] = []

    /// Seconds of audio a word needs after it to count as settled.
    public var lag: TimeInterval = 0.8
    /// The open part always keeps this much audio before its end.
    public var keepSeconds: TimeInterval = 4
    /// Smallest gap between two words that counts as a pause.
    public var minimumPause: TimeInterval = 0.35
    /// Open part length after which a cut at a smaller gap is accepted.
    public var forceCutAfter: TimeInterval = 11
    public var forcedMinimumGap: TimeInterval = 0.1
    /// Past this length the widest gap is used whatever its size, so a read
    /// never needs more than one model window (15 s).
    public var hardCutAfter: TimeInterval = 13

    /// When true, a settled word shows solid only after two reads in a row
    /// heard it; until then it shows dimmed. Fewer solid words change.
    public var confirmWithTwoReads = false
    /// Solid words keep the spelling and punctuation first shown.
    public var keepShownText = true
    /// The read before `latest`, in absolute times (empty after a cut).
    private var previous: [TimedWord] = []
    /// The read before `previous`.
    private var older: [TimedWord] = []
    /// Open-part words shown solid. With `confirmWithTwoReads` they stay
    /// solid until two reads agree on something else.
    private var shownSolid: [TimedWord] = []

    public init() {}

    /// Words of the latest read that are settled.
    public var settled: [TimedWord] {
        latest.prefix { $0.end <= latestEnd - lag }.map { $0 }
    }

    /// Settled words that are shown solid.
    var solidSettled: [TimedWord] {
        let words = settled
        guard confirmWithTwoReads else { return words }
        return Array(words.prefix(Self.agreement(words, previous)))
    }

    /// How many leading words two reads share (same word, about the same time).
    static func agreement(_ a: [TimedWord], _ b: [TimedWord]) -> Int {
        var count = 0
        for (x, y) in zip(a, b) {
            guard LiveTranscriptAssembler.key(x.text) == LiveTranscriptAssembler.key(y.text),
                  abs(x.start - y.start) < 0.2
            else { break }
            count += 1
        }
        return count
    }

    /// Where to cut inside a gap between two words. Word times from the model
    /// are approximate (an end can come early), so the cut goes to the
    /// quietest point of the gap in the real audio, and a gap that holds no
    /// quiet audio is not used. Returns the cut time and whether it is quiet.
    public typealias CutFinder = (_ from: TimeInterval, _ to: TimeInterval) -> (at: TimeInterval, quiet: Bool)

    /// Takes a read of the open part. `words` are relative to `start`, which
    /// must be the `readStart` the read was made from; a read made before
    /// the last cut is ignored. `duration` is the length of the audio read.
    public mutating func ingest(
        words: [TimedWord], start: TimeInterval, duration: TimeInterval, cutFinder: CutFinder? = nil
    ) {
        guard abs(start - readStart) < 0.0005 else { return }
        older = previous
        previous = latest
        latest = afterCut(openWords(words, from: start))
        latestEnd = start + duration
        updateShownSolid()
        cutAtPause(cutFinder ?? { (($0 + $1) / 2, true) })
    }

    private mutating func updateShownSolid() {
        let confirmed = solidSettled
        guard confirmWithTwoReads else {
            shownSolid = confirmed
            return
        }
        let keys = confirmed.map { LiveTranscriptAssembler.key($0.text) }
        let shownKeys = shownSolid.map { LiveTranscriptAssembler.key($0.text) }
        // A confirmed read that only covers less than what is shown is no
        // reason to take words back.
        let same = zip(keys, shownKeys).prefix { $0 == $1 }.count
        if same == min(keys.count, shownKeys.count) {
            // An extension, or a read that covers less: never take words back.
            if keys.count > shownKeys.count { shownSolid = keepingShownText(confirmed) }
            return
        }
        // A shown word changes only when three reads in a row agree on the
        // new version; the model can flip between two versions ("83",
        // "eighty three") from one read to the next.
        if Self.agreement(confirmed, older) > same {
            shownSolid = keepingShownText(confirmed)
        }
    }

    /// Letters and digits only, with small number words as digits.
    static func wordKey(_ word: String) -> String {
        let key = LiveTranscriptAssembler.key(word)
        return numberWords[key] ?? key
    }

    private static let numberWords: [String: String] = {
        let names = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                     "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
                     "eighteen", "nineteen", "twenty"]
        var map: [String: String] = [:]
        for (value, name) in names.enumerated() { map[name] = String(value) }
        for (name, value) in [("thirty", 30), ("forty", 40), ("fifty", 50), ("sixty", 60),
                              ("seventy", 70), ("eighty", 80), ("ninety", 90), ("hundred", 100)] {
            map[name] = String(value)
        }
        return map
    }()

    /// Words of a new read with the text the user already sees: where a
    /// shown solid word is the same word at the same place, its spelling
    /// and punctuation stay as shown. A later read often adds or drops a
    /// comma or changes case; showing that makes the preview flicker.
    private func keepingShownText(_ words: [TimedWord]) -> [TimedWord] {
        guard keepShownText else { return words }
        var out = words
        for index in out.indices where index < shownSolid.count {
            let shown = shownSolid[index]
            guard LiveTranscriptAssembler.key(shown.text) == LiveTranscriptAssembler.key(out[index].text),
                  abs(shown.start - out[index].start) < 0.25
            else { break }
            // The newest solid word may still gain end punctuation once the
            // next word is known ("Friday" then "Friday,"), as in typing.
            let isNewest = index == shownSolid.count - 1 && out.count > shownSolid.count
            let added = out[index].text.dropFirst(shown.text.count)
            if isNewest, out[index].text.hasPrefix(shown.text), !added.isEmpty,
               added.allSatisfy({ $0.isPunctuation }) {
                continue
            }
            out[index].text = shown.text
        }
        return out
    }

    /// The preview: frozen and settled words, then the streamed words that
    /// come after them. `stream` holds the streaming model's words with times.
    public func transcript(stream: [TimedWord]) -> LiveTranscript {
        let solidOpen = shownSolid
        let solid = frozen + solidOpen
        // Before the first read there is only the stream.
        let boundary = solid.last.map { $0.end } ?? windowStart
        // A streamed word belongs after the settled words when most of it is
        // later than the last settled word.
        // The two models time a word a little differently; a streamed word
        // that ends close to the last solid word is that same word, often
        // spelt another way ("ten" and "10"), and is not shown twice.
        var tail = stream.filter { $0.end > boundary + seamTolerance && ($0.start + $0.end) / 2 > boundary }
        // Streamed times run a little late, so the stream's copy of the last
        // settled words can land after them ("at at night").
        for k in stride(from: min(3, tail.count, solid.count), through: 1, by: -1) {
            let a = tail.prefix(k).map { Self.wordKey($0.text) }
            let b = solid.suffix(k).map { Self.wordKey($0.text) }
            if a == b {
                tail.removeFirst(k)
                break
            }
        }
        // Words of the latest read that are not settled yet, used where
        // the stream has nothing (a non-English language, or the stream
        // lagging behind the read).
        // With a stream, its words are the tail: they only grow, so the dim
        // tail does not flicker between the two models.
        let unsettled = latest.filter { ($0.start + $0.end) / 2 > boundary }
        let pending = stream.isEmpty ? unsettled : tail
        return LiveTranscript(
            committed: solid.map(\.text),
            tentative: pending.map(\.text)
        )
    }

    /// The final transcript: the frozen words, then a read of the open part
    /// made after key release (relative to `readStart`).
    public func finalWords(open: [TimedWord]) -> [TimedWord] {
        frozen + afterCut(openWords(open, from: readStart))
    }

    /// Words of a read made from `start`, in absolute times, without those
    /// heard in the context before the open part (they are frozen already).
    private func openWords(_ words: [TimedWord], from start: TimeInterval) -> [TimedWord] {
        let absolute = words.map { TimedWord(text: $0.text, start: $0.start + start, end: $0.end + start) }
        guard start < windowStart - 0.0005 else { return absolute }
        return absolute.filter { ($0.start + $0.end) / 2 > windowStart }
    }

    /// Fixes the start of a read made after a cut.
    private func afterCut(_ words: [TimedWord]) -> [TimedWord] {
        var out = words
        // A cut that landed in the tail of a word lets the next read hear it
        // again ("The The real").
        if let last = frozen.last, let first = out.first,
           LiveTranscriptAssembler.key(first.text) == LiveTranscriptAssembler.key(last.text),
           first.start < windowStart + 0.4 {
            out.removeFirst()
        }
        return applyCarry(out)
    }

    /// A fresh read starts without the speech before the cut, so the model
    /// capitalises its first word ("We left" after "so then"). When the read
    /// before the cut heard the same word at the same time, its case is kept.
    private func applyCarry(_ words: [TimedWord]) -> [TimedWord] {
        guard let before = carry.first, var first = words.first else { return words }
        guard LiveTranscriptAssembler.key(first.text) == LiveTranscriptAssembler.key(before.text),
              first.start < before.end, before.start < first.end + 0.2,
              let mine = first.text.first, let theirs = before.text.first, mine != theirs
        else { return words }
        first.text = String(theirs) + first.text.dropFirst()
        var out = words
        out[0] = first
        return out
    }

    private mutating func cutAtPause(_ finder: CutFinder) {
        let words = settled
        // The audio a read gets, context included, must fit one model window.
        let length = latestEnd - readStart
        guard words.count >= 2, length > keepSeconds else { return }
        let limit = latestEnd - keepSeconds
        var pauses: [Int] = []
        var gaps: [(index: Int, gap: TimeInterval)] = []
        for i in 0..<(words.count - 1) where words[i].end <= limit {
            let gap = words[i + 1].start - words[i].end
            if gap >= minimumPause { pauses.append(i) }
            gaps.append((i, gap))
        }
        func place(_ i: Int) -> TimeInterval? {
            let found = finder(words[i].end, words[i + 1].start)
            return found.quiet ? found.at : nil
        }
        var choice: (index: Int, at: TimeInterval)?
        // The latest real pause first: it freezes the most words.
        for i in pauses.reversed() {
            if let at = place(i) { choice = (i, at); break }
        }
        if choice == nil, length > forceCutAfter {
            let minimum = length > hardCutAfter ? 0 : forcedMinimumGap
            for candidate in gaps.filter({ $0.gap >= minimum }).sorted(by: { $0.gap > $1.gap }) {
                if let at = place(candidate.index) { choice = (candidate.index, at); break }
            }
            if choice == nil, length > hardCutAfter, let widest = gaps.max(by: { $0.gap < $1.gap }) {
                // Past the model window there is no choice left.
                choice = (widest.index, finder(words[widest.index].end, words[widest.index + 1].start).at)
            }
        }
        guard let (cut, at) = choice else { return }
        // Frozen words keep the text the user saw.
        frozen += confirmWithTwoReads ? Array(keepingShownText(Array(words[0...cut]))) : Array(words[0...cut])
        windowStart = at
        carry = Array(latest.dropFirst(cut + 1))
        latest = Array(latest.dropFirst(cut + 1))
        previous = Array(previous.drop { $0.start < at })
        older = Array(older.drop { $0.start < at })
        shownSolid = Array(shownSolid.drop { $0.start < at })
    }
}
