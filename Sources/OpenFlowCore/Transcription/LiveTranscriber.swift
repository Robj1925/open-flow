import Foundation

/// What the live preview shows: words that will not change any more, then
/// the tail the engine is still making up its mind about.
public struct LiveTranscript: Equatable, Sendable {
    public var committed: [String]
    public var tentative: [String]

    public init(committed: [String] = [], tentative: [String] = []) {
        self.committed = committed
        self.tentative = tentative
    }

    public var text: String { (committed + tentative).joined(separator: " ") }
    public var isEmpty: Bool { committed.isEmpty && tentative.isEmpty }

    /// Splits a streaming recognizer's monotonic transcript. Emitted tokens
    /// are final, but the last word may still be receiving sub-word pieces,
    /// so it stays tentative until the text has been quiet for a moment.
    public static func streaming(_ text: String, settled: Bool) -> LiveTranscript {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if settled || words.isEmpty {
            return LiveTranscript(committed: words, tentative: [])
        }
        return LiveTranscript(committed: Array(words.dropLast()), tentative: [words[words.count - 1]])
    }
}

/// Streamed words with older stretches swapped for the main engine's reading
/// of the same audio. The streaming model hears only a short window, so it
/// mishears more than the final pass. While the user speaks, the main engine
/// re-decodes the current phrase (from the last pause) about once a second;
/// words it heard with at least a second of audio after them are shown in
/// place of the streamed words (`pending`). At each pause the phrase is
/// decoded once more and committed. Phrases always start at a pause, so no
/// word is cut in half. Pure logic, so it is unit-testable.
public struct StreamingCorrection: Sendable {
    /// Main-engine words for the audio before `coveredSamples`.
    public private(set) var corrected: [String] = []
    /// How many streamed words those corrected words replace.
    public private(set) var coveredStreamWords = 0
    public private(set) var coveredSamples = 0

    /// Main-engine words for the start of the phrase still being spoken.
    public private(set) var pending: [String] = []
    public private(set) var pendingStreamWords = 0

    public init() {}

    /// Commits a finished phrase (audio up to `sample`).
    public mutating func apply(_ words: [String], replacingStreamWords count: Int, upTo sample: Int) {
        corrected = Self.joined(corrected, words)
        coveredStreamWords = max(coveredStreamWords, count)
        coveredSamples = max(coveredSamples, sample)
        pending = []
        pendingStreamWords = 0
    }

    /// Shows a provisional reading of the start of the current phrase.
    public mutating func setPending(_ words: [String], replacingStreamWords count: Int) {
        pending = words
        pendingStreamWords = max(count, coveredStreamWords)
    }

    /// The preview: corrected phrases, then the streamed words after them.
    public func transcript(for streamText: String, settled: Bool) -> LiveTranscript {
        let streamed = LiveTranscript.streaming(streamText, settled: settled)
        let rest = Array((streamed.committed + streamed.tentative).dropFirst(max(coveredStreamWords, pendingStreamWords)))
        guard !settled, let last = rest.last else {
            return LiveTranscript(committed: Self.joined(corrected, pending) + rest, tentative: [])
        }
        return LiveTranscript(committed: Self.joined(corrected, pending) + rest.dropLast(), tentative: [last])
    }

    /// Whether a main-engine reading can replace these streamed words. On a
    /// short phrase Parakeet v3 sometimes returns nothing or one stray word
    /// ("Yeah." for "current session"). Applying that would delete words the
    /// stream heard correctly, so a reading with less than half the letters
    /// is refused and the phrase is tried again with more audio.
    public static func isPlausible(_ corrected: [String], replacing stream: some Collection<String>) -> Bool {
        let streamLetters = stream.map(LiveTranscriptAssembler.key).joined().count
        guard streamLetters > 0 else { return true }
        let correctedLetters = corrected.map(LiveTranscriptAssembler.key).joined().count
        return correctedLetters * 2 >= streamLetters
    }

    /// Joins two phrases that were decoded one at a time. The main engine
    /// ends every phrase with a period and starts it with a capital, because
    /// each one is all the audio it saw ("check. Kerry. Code."). Between
    /// phrases that is noise, so the period goes and the next word is lower
    /// cased ("I" and words with more capitals, such as names, stay).
    public static func joined(_ head: [String], _ tail: [String]) -> [String] {
        guard var last = head.last, var first = tail.first else { return head + tail }
        var head = head, tail = tail
        if last.hasSuffix("."), !last.hasSuffix("..") {
            last.removeLast()
            head[head.count - 1] = last
            let letters = first.filter(\.isLetter)
            let isPronounI = letters == "I" || first.hasPrefix("I'")
            let capitals = letters.filter(\.isUppercase).count
            if !isPronounI, capitals == 1, letters.first?.isUppercase == true {
                first = first.prefix(1).lowercased() + first.dropFirst()
                tail[0] = first
            }
        }
        return head + tail
    }

    /// How many streamed words, counted from `from`, cover the same speech as
    /// `corrected`. The two models split words differently ("deep mind" and
    /// "DeepMind"), so this compares the letters, not the word lists.
    public static func matchedStreamCount(stream: [String], from: Int, corrected: [String]) -> Int {
        guard from < stream.count else { return stream.count }
        let target = Array(corrected.map(LiveTranscriptAssembler.key).joined())
        var best = from, bestCost = Int.max
        var letters: [Character] = []
        for end in from...stream.count {
            if end > from { letters += LiveTranscriptAssembler.key(stream[end - 1]) }
            let cost = editDistance(letters, target)
            if cost <= bestCost { best = end; bestCost = cost }
            if letters.count > target.count + 12 { break }
        }
        return best
    }

    /// How many leading words of a pass are safe to show: each ends at least
    /// `lag` seconds before the end of the audio, so the model heard what
    /// follows it.
    public static func stableCount(_ words: [TimedWord], windowDuration: TimeInterval, lag: TimeInterval) -> Int {
        words.prefix { $0.end <= windowDuration - lag }.count
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...b.count {
                let above = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, diagonal + (a[i - 1] == b[j - 1] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }

    /// Start of the quietest `frame`-sample stretch in `samples[from..<to]`:
    /// the safest place to cut so no word is split between two phrases.
    public static func quietestPoint(in samples: [Float], from: Int, to: Int, frame: Int) -> Int {
        let lower = max(0, from), upper = min(samples.count, to)
        guard upper - lower > frame, frame > 0 else { return upper }
        var best = upper, bestEnergy = Float.infinity
        var start = lower
        while start + frame <= upper {
            var energy: Float = 0
            for i in start..<(start + frame) { energy += samples[i] * samples[i] }
            if energy < bestEnergy { bestEnergy = energy; best = start + frame / 2 }
            start += frame / 2
        }
        return best
    }
}

/// Turns successive hypotheses for a growing recording into a transcript
/// whose prefix stays put. Pure logic, no engine, so it is unit-testable.
///
/// Stability comes from local agreement: a word is committed once two
/// consecutive passes agree on it and everything before it. Committed words
/// are append-only: their text, case and punctuation never change afterwards
/// (the final transcript is produced by the normal pipeline anyway). The one
/// exception is when two passes in a row agree on a *different* beginning,
/// which means the engine firmly changed its mind (a phantom first word, say);
/// following it once beats showing a wrong word for the whole dictation.
///
/// Bounded latency comes from freezing: once committed audio is older than
/// `keepSeconds` and a pause of at least `minimumPause` follows a committed
/// word, that word and everything before it are frozen and the decode window
/// moves to the middle of the pause. If no real pause shows up before the
/// window reaches `forceCutAfter` (the model's single-chunk limit is 15 s),
/// the widest inter-word gap of at least `forcedMinimumGap` is used instead.
/// Each pass then transcribes only the recent window, so a long dictation
/// keeps the same cadence as a short one.
public struct LiveTranscriptAssembler: Sendable {
    public private(set) var frozen: [String] = []
    public private(set) var committed: [String] = []
    private var previous: [String] = []
    /// Seconds of audio, from the start of the recording, no longer decoded.
    public private(set) var windowStart: TimeInterval = 0
    /// Audio younger than this is never frozen; the model keeps this much
    /// context in front of the words it is still deciding on.
    public var keepSeconds: TimeInterval = 6
    /// Smallest gap between two words that counts as a safe place to cut.
    public var minimumPause: TimeInterval = 0.35
    /// Window length past which a cut at a smaller gap is accepted.
    public var forceCutAfter: TimeInterval = 13
    public var forcedMinimumGap: TimeInterval = 0.12

    public init() {}

    /// Feeds one pass over the current decode window. `timings`, when given,
    /// must line up with `words` one to one and be relative to the window.
    public mutating func ingest(words: [String], timings: [TimedWord]?, windowDuration: TimeInterval) -> LiveTranscript {
        let agreed = Self.commonPrefixLength(previous, words)
        if agreed > committed.count {
            if Self.commonPrefixLength(committed, words) == committed.count {
                // The word at the old boundary was committed while it was the
                // last word heard, so it may carry a sentence-final period or
                // capital that no longer applies ("Mind." followed by "just").
                // Refresh just that one surface as the tail grows past it.
                if let boundary = committed.indices.last {
                    committed[boundary] = words[boundary]
                }
                committed.append(contentsOf: words[committed.count..<agreed])
            } else {
                committed = Array(words[0..<agreed])
            }
        }
        let tentative = Self.tentativeTail(committed: committed, words: words)
        previous = words
        trimWindow(timings: timings, windowDuration: windowDuration)
        return LiveTranscript(committed: frozen + committed, tentative: tentative)
    }

    /// The part of `words` that comes after the committed prefix. When the
    /// engine's current view of the committed region differs (it dropped or
    /// merged a word), anchor on the last committed word instead of a raw
    /// index so the new words at the end still show instead of vanishing.
    static func tentativeTail(committed: [String], words: [String]) -> [String] {
        guard let last = committed.last else { return words }
        if commonPrefixLength(committed, words) == committed.count {
            return Array(words.dropFirst(committed.count))
        }
        let from = max(0, committed.count - 3)
        if let anchor = words.indices.dropFirst(from).first(where: { key(words[$0]) == key(last) }) {
            return Array(words[(anchor + 1)...])
        }
        return words.count > committed.count ? Array(words[committed.count...]) : []
    }

    private mutating func trimWindow(timings: [TimedWord]?, windowDuration: TimeInterval) {
        guard let timings, timings.count == previous.count,
              committed.count >= 2, committed.count <= previous.count,
              Self.commonPrefixLength(committed, previous) == committed.count,
              windowDuration > keepSeconds
        else { return }
        let limit = windowDuration - keepSeconds
        var pauseCut: Int?
        var forcedCut: (index: Int, gap: TimeInterval)?
        for i in 0..<(committed.count - 1) where timings[i].end <= limit {
            let gap = timings[i + 1].start - timings[i].end
            if gap >= minimumPause {
                pauseCut = i
            } else if gap >= forcedMinimumGap, forcedCut.map({ gap > $0.gap }) ?? true {
                forcedCut = (i, gap)
            }
        }
        guard let cut = pauseCut ?? (windowDuration > forceCutAfter ? forcedCut?.index : nil) else { return }
        frozen.append(contentsOf: committed[0...cut])
        committed.removeFirst(cut + 1)
        previous.removeFirst(cut + 1)
        windowStart += (timings[cut].end + timings[cut + 1].start) / 2
    }

    /// Starts decoding at `seconds` instead of at the start of the recording.
    /// Only used before anything was frozen, to skip the room noise before
    /// the first word.
    public mutating func skipLeadingAudio(to seconds: TimeInterval) {
        guard frozen.isEmpty, committed.isEmpty else { return }
        windowStart = max(windowStart, seconds)
    }

    /// Drops the words that end within `edgeGuard` seconds of the end of the
    /// window. Speech that runs into the window edge is cut mid-word, and the
    /// model guesses a whole word from the fragment ("you." for "usage").
    /// Those guesses flash on screen and then change, which reads as the
    /// preview making things up. Without timings nothing is dropped.
    public static func droppingEdgeWords(
        _ words: [String], timings: [TimedWord]?, windowDuration: TimeInterval, edgeGuard: TimeInterval
    ) -> (words: [String], timings: [TimedWord]?) {
        guard edgeGuard > 0, let timings, timings.count == words.count else { return (words, timings) }
        let limit = windowDuration - edgeGuard
        var keep = timings.count
        while keep > 0, timings[keep - 1].end > limit { keep -= 1 }
        return (Array(words.prefix(keep)), Array(timings.prefix(keep)))
    }

    /// Words compare without case or punctuation, so "hello" and "Hello,"
    /// count as agreement.
    static func key(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func commonPrefixLength(_ a: [String], _ b: [String]) -> Int {
        var n = 0
        while n < a.count, n < b.count, key(a[n]) == key(b[n]) { n += 1 }
        return n
    }
}

/// Finds where speech starts in a recording, so the preview does not decode
/// room noise. Before the first word the model has nothing real to hear, and
/// it guesses a word from the noise ("Yeah.").
public enum SpeechOnset {
    /// Length of one analysis frame.
    public static let frameSeconds: TimeInterval = 0.05
    /// Speech must stay loud for this many frames in a row (100 ms).
    public static let framesNeeded = 2
    /// Floor for the speech threshold, so a near-silent room does not count.
    public static let minimumThreshold: Float = 0.002
    /// Speech must be this many times louder than the room noise.
    public static let noiseFactor: Float = 2.5
    /// The threshold never goes above this, so a speaker who starts talking
    /// at once (no quiet audio to measure the room) is still detected. Quiet
    /// USB mics put speech near 0.007.
    public static let maximumThreshold: Float = 0.003

    /// Sample index where speech starts, or nil when there is no speech yet.
    public static func find(in samples: [Float], sampleRate: Double) -> Int? {
        let frame = Int(frameSeconds * sampleRate)
        guard frame > 0, samples.count >= frame * framesNeeded else { return nil }
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / frame)
        var i = 0
        while i + frame <= samples.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += samples[j] * samples[j] }
            levels.append((sum / Float(frame)).squareRoot())
            i += frame
        }
        // Room noise: the quietest run of frames so far.
        var floor = Float.greatestFiniteMagnitude
        for i in 0...(levels.count - framesNeeded) {
            floor = min(floor, levels[i..<(i + framesNeeded)].reduce(0, +) / Float(framesNeeded))
        }
        let threshold = max(minimumThreshold, min(maximumThreshold, floor * noiseFactor))
        var run = 0
        for (index, level) in levels.enumerated() {
            run = level >= threshold ? run + 1 : 0
            if run == framesNeeded { return (index - framesNeeded + 1) * frame }
        }
        return nil
    }
}

/// Produces a running transcript while a recording is still in progress by
/// re-transcribing the recent audio at a steady cadence. The final transcript
/// is still produced by the normal pipeline after key release; this only
/// feeds the on-screen preview.
///
/// Each pass runs the decode window through the engine and hands the result
/// to a `LiveTranscriptAssembler`, which keeps the displayed prefix stable
/// and trims the window at pauses so passes stay fast. The cadence adapts:
/// the next pass starts `interval` after the previous one finishes.
@MainActor
public final class LiveTranscriber {
    /// Pause between passes, on top of the engine's own processing time.
    public var interval: TimeInterval = 0.1
    /// Passes are skipped until this much audio exists in the decode window.
    public var minimumAudio: TimeInterval = 0.45
    /// A pass runs only when at least this much new audio arrived.
    public var minimumNewAudio: TimeInterval = 0.2
    /// Words that end this close to the newest audio are not shown yet: the
    /// speaker may still be in the middle of them.
    public var edgeGuard: TimeInterval = 0.3
    /// Passes wait for speech; decoding starts this long before the onset so
    /// a soft first word that the detector missed is still decoded.
    public var onsetPreRoll: TimeInterval = 1.0
    /// Nothing shows until two passes agree on the first word. One pass on a
    /// fraction of a second of audio is often a guess.
    public var requireConfirmedStart = true

    /// Poll interval for the streaming mode; the recognizer decides when it has
    /// a full chunk to decode.
    public var streamingInterval: TimeInterval = 0.04
    /// Quiet time after which the last streamed word counts as complete.
    public var streamingSettleTime: TimeInterval = 0.6
    /// How often the main engine re-decodes uncorrected audio while speaking.
    public var correctionInterval: TimeInterval = 1.0
    /// Words need this much audio after them before a correction keeps them.
    public var correctionLag: TimeInterval = 1.0

    /// Stable-prefix transcript, on the main actor, each time a pass completes.
    public var onUpdate: ((LiveTranscript) -> Void)?
    /// Raw engine hypothesis for the decode window, before assembly. Diagnostics only.
    public var onPass: ((String) -> Void)?
    /// Plain-text convenience for callers that do not distinguish the tail.
    public var onPartial: ((String) -> Void)?

    private var task: Task<Void, Never>?
    private var generation = 0

    public init() {}

    public var isRunning: Bool { task != nil || readTask != nil }

    /// Starts polling. `engine` is asked for each pass so a model that
    /// finishes loading mid-recording joins in; return nil to skip a pass.
    public func start(
        hints: TranscriptionHints,
        engine: @escaping @MainActor () -> TranscriptionEngine?,
        samples: @escaping @Sendable () -> [Float]
    ) {
        stop()
        clearAligned()
        generation += 1
        let thisGeneration = generation
        let sampleRate = AudioCaptureEngine.targetSampleRate
        task = Task { [weak self] in
            var assembler = LiveTranscriptAssembler()
            var lastCount = 0
            var passes = 0
            var heardSpeech = false
            while !Task.isCancelled {
                guard let self, self.generation == thisGeneration else { return }
                let audio = samples()
                if !heardSpeech {
                    guard let onset = SpeechOnset.find(in: audio, sampleRate: sampleRate) else {
                        try? await Task.sleep(nanoseconds: UInt64(0.05 * 1_000_000_000))
                        continue
                    }
                    heardSpeech = true
                    let start = max(0, Double(onset) / sampleRate - self.onsetPreRoll)
                    assembler.skipLeadingAudio(to: start)
                    TimingLog.shared.note("live: speech starts at \(String(format: "%.2f", Double(onset) / sampleRate)) s")
                }
                let windowStart = min(Int(assembler.windowStart * sampleRate), audio.count)
                let window = Array(audio[windowStart...])
                let needed = Int(self.minimumAudio * sampleRate)
                if window.count < needed {
                    // The mic fills the buffer in real time, so sleep only
                    // until the floor is reached instead of a whole interval.
                    let missing = Double(needed - window.count) / sampleRate
                    let wait = min(self.interval, max(0.05, missing))
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    continue
                }
                let fresh = Double(audio.count - lastCount) >= self.minimumNewAudio * sampleRate
                if fresh, let engine = engine() {
                    lastCount = audio.count
                    let started = Date()
                    if let result = try? await engine.transcribe(window, hints: hints),
                       !Task.isCancelled, self.generation == thisGeneration {
                        passes += 1
                        if result.text.isEmpty {
                            // Parakeet sometimes decodes a short window that
                            // ends on speech to nothing. Keep what is on screen.
                            try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
                            continue
                        }
                        let allWords = result.words?.map(\.text)
                            ?? result.text.split(whereSeparator: \.isWhitespace).map(String.init)
                        let windowDuration = Double(window.count) / sampleRate
                        let (words, timings) = LiveTranscriptAssembler.droppingEdgeWords(
                            allWords,
                            timings: result.words?.count == allWords.count ? result.words : nil,
                            windowDuration: windowDuration,
                            edgeGuard: self.edgeGuard
                        )
                        let windowBefore = assembler.windowStart
                        let transcript = assembler.ingest(
                            words: words,
                            timings: timings,
                            windowDuration: windowDuration
                        )
                        if assembler.windowStart != windowBefore {
                            TimingLog.shared.note("live window cut: decoding from \(String(format: "%.1f", assembler.windowStart)) s, \(assembler.frozen.count) words frozen")
                        }
                        if passes <= 3 {
                            TimingLog.shared.note("live pass \(passes): \(Int(Date().timeIntervalSince(started) * 1000)) ms for \(String(format: "%.1f", Double(window.count) / sampleRate)) s of audio")
                        }
                        self.onPass?(words.joined(separator: " "))
                        let shown = self.requireConfirmedStart && transcript.committed.isEmpty
                            ? LiveTranscript() : transcript
                        self.onUpdate?(shown)
                        self.onPartial?(shown.text)
                    }
                }
                try? await Task.sleep(nanoseconds: UInt64(self.interval * 1_000_000_000))
            }
        }
    }

    /// Streaming mode: feeds new audio to a true streaming recognizer and
    /// shows its monotonic transcript. Nothing is ever rewritten; the newest
    /// word is tentative only while sub-word pieces may still be arriving.
    ///
    /// When `corrector` returns an engine, it re-decodes the audio about once
    /// a second and at each pause (see `StreamingCorrection`).
    public func startStreaming(
        engine: StreamingPreviewEngine,
        corrector: (@MainActor () -> TranscriptionEngine?)? = nil,
        hints: TranscriptionHints = TranscriptionHints(),
        samples: @escaping @Sendable () -> [Float]
    ) {
        stop()
        clearAligned()
        generation += 1
        let thisGeneration = generation
        task = Task { [weak self] in
            do {
                try await engine.beginSession()
            } catch {
                TimingLog.shared.note("stream: session start failed: \(error.localizedDescription)")
                return
            }
            var fed = 0
            var feeds = 0
            var feedTotal: TimeInterval = 0
            var feedMax: TimeInterval = 0
            var lastText = ""
            var lastChange = Date()
            var settledShown = true
            var correction = StreamingCorrection()
            var corrections = 0
            var lastCorrection = Date()
            while !Task.isCancelled {
                guard let self, self.generation == thisGeneration else { return }
                let audio = samples()
                if audio.count > fed {
                    let new = Array(audio[fed...])
                    fed = audio.count
                    let started = Date()
                    guard let text = try? await engine.feed(new), self.generation == thisGeneration else {
                        try? await Task.sleep(nanoseconds: UInt64(self.streamingInterval * 1_000_000_000))
                        continue
                    }
                    let took = Date().timeIntervalSince(started)
                    feeds += 1
                    feedTotal += took
                    feedMax = max(feedMax, took)
                    if feeds <= 3 {
                        TimingLog.shared.note("stream feed \(feeds): \(Int(took * 1000)) ms, \(String(format: "%.1f", Double(fed) / AudioCaptureEngine.targetSampleRate)) s fed, \(text.count) chars")
                    }
                    if text != lastText {
                        lastText = text
                        lastChange = Date()
                        settledShown = false
                        self.onPass?(text)
                        let transcript = correction.transcript(for: text, settled: false)
                        self.onUpdate?(transcript)
                        self.onPartial?(transcript.text)
                    }
                }
                if !settledShown, Date().timeIntervalSince(lastChange) >= self.streamingSettleTime {
                    settledShown = true
                    let transcript = correction.transcript(for: lastText, settled: true)
                    self.onUpdate?(transcript)
                    self.onPartial?(transcript.text)

                    // The speaker paused: re-decode the phrase just finished.
                    let streamWords = lastText.split(whereSeparator: \.isWhitespace).count
                    let sampleRate = AudioCaptureEngine.targetSampleRate
                    if streamWords > correction.coveredStreamWords,
                       fed - correction.coveredSamples >= Int(0.5 * sampleRate),
                       let mainEngine = corrector?() {
                        let audio = samples()
                        let cut = StreamingCorrection.quietestPoint(
                            in: audio,
                            from: max(correction.coveredSamples, fed - Int(self.streamingSettleTime * sampleRate)),
                            to: fed,
                            frame: Int(0.02 * sampleRate)
                        )
                        let segment = Array(audio[correction.coveredSamples..<cut])
                        let started = Date()
                        if let result = try? await mainEngine.transcribe(segment, hints: hints),
                           !Task.isCancelled, self.generation == thisGeneration {
                            let words = result.words?.map(\.text)
                                ?? result.text.split(whereSeparator: \.isWhitespace).map(String.init)
                            let replaced = lastText.split(whereSeparator: \.isWhitespace)
                                .dropFirst(correction.coveredStreamWords).map(String.init)
                            if !StreamingCorrection.isPlausible(words, replacing: replaced) {
                                // Tried again at the next pause, with more audio.
                                TimingLog.shared.note("preview correction refused: \(words.count) words for \(replaced.count) streamed")
                            } else {
                            correction.apply(words, replacingStreamWords: streamWords, upTo: cut)
                            corrections += 1
                            lastCorrection = Date()
                            if corrections <= 3 {
                                TimingLog.shared.note("preview correction \(corrections) at pause: \(words.count) words, \(String(format: "%.1f", Double(segment.count) / sampleRate)) s in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                            }
                            let corrected = correction.transcript(for: lastText, settled: true)
                            self.onUpdate?(corrected)
                            self.onPartial?(corrected.text)
                            }
                        }
                    }
                }

                // Still speaking: re-read the phrase so far with the main
                // engine and show the words that are a second old.
                let sampleRate = AudioCaptureEngine.targetSampleRate
                if Date().timeIntervalSince(lastCorrection) >= self.correctionInterval,
                   fed - correction.coveredSamples >= Int((self.correctionLag + 0.8) * sampleRate),
                   let mainEngine = corrector?() {
                    lastCorrection = Date()
                    let segment = Array(samples()[correction.coveredSamples..<fed])
                    let duration = Double(segment.count) / sampleRate
                    let started = Date()
                    if let result = try? await mainEngine.transcribe(segment, hints: hints),
                       !Task.isCancelled, self.generation == thisGeneration,
                       let timed = result.words {
                        let count = StreamingCorrection.stableCount(timed, windowDuration: duration, lag: self.correctionLag)
                        let words = timed.prefix(count).map(\.text)
                        let streamed = lastText.split(whereSeparator: \.isWhitespace).map(String.init)
                        let matched = StreamingCorrection.matchedStreamCount(
                            stream: streamed, from: correction.coveredStreamWords, corrected: words)
                        if StreamingCorrection.isPlausible(words, replacing: streamed[min(correction.coveredStreamWords, matched)..<matched]) {
                            correction.setPending(words, replacingStreamWords: matched)
                        }
                        corrections += 1
                        if corrections <= 3 {
                            TimingLog.shared.note("preview correction \(corrections) while speaking: \(words.count) words, \(String(format: "%.1f", duration)) s in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                        }
                        let corrected = correction.transcript(for: lastText, settled: settledShown)
                        self.onUpdate?(corrected)
                        self.onPartial?(corrected.text)
                    }
                }
                try? await Task.sleep(nanoseconds: UInt64(self.streamingInterval * 1_000_000_000))
            }
            if feeds > 0 {
                TimingLog.shared.note("stream summary: \(feeds) feeds, avg \(Int(feedTotal / Double(feeds) * 1000)) ms, max \(Int(feedMax * 1000)) ms, \(String(format: "%.1f", Double(fed) / AudioCaptureEngine.targetSampleRate)) s of audio")
            }
        }
    }

    // MARK: - Aligned mode

    /// See `AlignedPreview.confirmWithTwoReads`.
    public var confirmWithTwoReads = true
    /// Pause between two reads of the open part by the dictation model.
    public var readInterval: TimeInterval = 0.15
    /// State of the aligned preview. After `stop()` it still holds the last
    /// state, so the final transcript can reuse the frozen words.
    public private(set) var aligned = AlignedPreview()
    /// Whether `aligned` describes the dictation that just ended.
    public private(set) var alignedActive = false
    private var readTask: Task<Void, Never>?

    /// Aligned mode: the dictation model re-reads the open part of the
    /// recording back to back, and the streaming model (when given) shows the
    /// newest words in between. See `AlignedPreview`.
    public func startAligned(
        streaming: StreamingPreviewEngine?,
        reader: @escaping @MainActor () -> TranscriptionEngine?,
        hints: TranscriptionHints,
        samples: @escaping @Sendable () -> [Float]
    ) {
        stop()
        generation += 1
        let thisGeneration = generation
        let rate = AudioCaptureEngine.targetSampleRate
        aligned = AlignedPreview()
        if let lag = Self.environmentLag { aligned.lag = lag }
        if let flag = ProcessInfo.processInfo.environment["OPENFLOW_FULL_AFTER_CUTS"] { fullReadAfterCuts = flag == "1" }
        if let seam = ProcessInfo.processInfo.environment["OPENFLOW_SEAM"].flatMap(Double.init) { aligned.seamTolerance = seam }
        if let context = ProcessInfo.processInfo.environment["OPENFLOW_LEFT_CONTEXT"].flatMap(Double.init) {
            aligned.leftContext = context
        }
        aligned.confirmWithTwoReads = confirmWithTwoReads
        if let flag = ProcessInfo.processInfo.environment["OPENFLOW_CONFIRM"] { aligned.confirmWithTwoReads = flag == "1" }
        if let flag = ProcessInfo.processInfo.environment["OPENFLOW_KEEP_TEXT"] { aligned.keepShownText = flag == "1" }
        if let window = ProcessInfo.processInfo.environment["OPENFLOW_ALIGNED_WINDOW"].flatMap(Double.init) {
            // Evaluation hook: the longest open part before a cut.
            aligned.forceCutAfter = window
            aligned.hardCutAfter = window + 2
            aligned.keepSeconds = min(aligned.keepSeconds, window / 2)
            if window > 1000 { aligned.keepSeconds = window }
        }
        alignedActive = true
        var streamWords: [TimedWord] = []
        var lastShown = LiveTranscript()

        func publish() {
            guard generation == thisGeneration else { return }
            let transcript = aligned.transcript(stream: streamWords)
            guard transcript != lastShown else { return }
            lastShown = transcript
            onUpdate?(transcript)
            onPartial?(transcript.text)
        }

        if let streaming {
            task = Task { [weak self] in
                do {
                    try await streaming.beginSession()
                } catch {
                    TimingLog.shared.note("stream: session start failed: \(error.localizedDescription)")
                    return
                }
                var fed = 0
                var feeds = 0
                var feedTotal: TimeInterval = 0
                var feedMax: TimeInterval = 0
                while !Task.isCancelled {
                    guard let self, self.generation == thisGeneration else { return }
                    let audio = samples()
                    if audio.count > fed {
                        let new = Array(audio[fed...])
                        fed = audio.count
                        let started = Date()
                        if let words = try? await streaming.feedWords(new), self.generation == thisGeneration {
                            let took = Date().timeIntervalSince(started)
                            feeds += 1
                            feedTotal += took
                            feedMax = max(feedMax, took)
                            if words != streamWords {
                                streamWords = words
                                publish()
                            }
                        }
                    }
                    try? await Task.sleep(nanoseconds: UInt64(self.streamingInterval * 1_000_000_000))
                }
                if feeds > 0 {
                    TimingLog.shared.note("stream summary: \(feeds) feeds, avg \(Int(feedTotal / Double(feeds) * 1000)) ms, max \(Int(feedMax * 1000)) ms, \(String(format: "%.1f", Double(fed) / rate)) s of audio")
                }
            }
        }

        readTask = Task { [weak self] in
            var reads = 0
            var heardSpeech = false
            var lastReadEnd = 0
            while !Task.isCancelled {
                guard let self, self.generation == thisGeneration else { return }
                let audio = samples()
                if !heardSpeech {
                    guard SpeechOnset.find(in: audio, sampleRate: rate) != nil else {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        continue
                    }
                    heardSpeech = true
                }
                let start = self.aligned.readStart
                let from = min(Int(start * rate), audio.count)
                // A read needs some audio, and new audio since the last one.
                guard audio.count - from >= Int(0.5 * rate), audio.count - lastReadEnd >= Int(0.08 * rate),
                      let engine = reader() else {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    continue
                }
                let segment = Array(audio[from...])
                lastReadEnd = audio.count
                let started = Date()
                guard let result = try? await engine.transcribe(segment, hints: hints),
                      !Task.isCancelled, self.generation == thisGeneration else { continue }
                reads += 1
                if reads <= 3 || reads % 20 == 0 {
                    TimingLog.shared.note("read \(reads): \(Int(Date().timeIntervalSince(started) * 1000)) ms for \(String(format: "%.1f", Double(segment.count) / rate)) s from \(String(format: "%.1f", start)) s")
                }
                let words = result.words
                    ?? result.text.split(whereSeparator: \.isWhitespace).map { TimedWord(text: String($0), start: 0, end: 0) }
                let frozenBefore = self.aligned.frozen.count
                self.aligned.ingest(words: words, start: start, duration: Double(segment.count) / rate) { from, to in
                    Self.quietCut(in: audio, from: from, to: to, rate: rate)
                }
                if self.aligned.frozen.count != frozenBefore {
                    TimingLog.shared.note("read window cut: from \(String(format: "%.1f", self.aligned.windowStart)) s, \(self.aligned.frozen.count) words frozen")
                }
                self.onPass?(result.text)
                publish()
                try? await Task.sleep(nanoseconds: UInt64(self.readInterval * 1_000_000_000))
            }
        }
    }

    /// Final words for the dictation that just ended, reusing the frozen part
    /// of the aligned preview: only the open part is read again. Returns nil
    /// when the aligned mode was not running.
    public func finalAligned(
        samples: [Float], engine: TranscriptionEngine, hints: TranscriptionHints
    ) async throws -> EngineResult? {
        guard alignedActive else { return nil }
        let snapshot = aligned
        let rate = AudioCaptureEngine.targetSampleRate
        let from = min(Int(snapshot.readStart * rate), samples.count)
        let started = Date()
        var open = try await engine.transcribe(Array(samples[from...]), hints: hints)
        var openWords = open.words ?? open.text.split(whereSeparator: \.isWhitespace).map {
            TimedWord(text: String($0), start: 0, end: 0)
        }
        if openWords.isEmpty, !snapshot.latest.isEmpty {
            // The last read heard words here; never paste less than the
            // preview showed.
            TimingLog.shared.note("final read of the open part was empty; using the last preview read")
            openWords = snapshot.latest.map {
                TimedWord(text: $0.text, start: $0.start - snapshot.readStart, end: $0.end - snapshot.readStart)
            }
        }
        let words = snapshot.finalWords(open: openWords)
        open.text = words.map(\.text).joined(separator: " ")
        open.words = words
        if !snapshot.frozen.isEmpty, fullReadAfterCuts, Self.hasUnheardSpeech(samples, words: words, rate: rate) {
            // A piece read apart can miss a phrase that one read of the whole
            // recording hears. The pieces stay (they match the preview and,
            // with context, are as accurate) unless the full read clearly
            // heard more words.
            let full = try await engine.transcribe(samples, hints: hints)
            let fullCount = full.text.split(whereSeparator: \.isWhitespace).count
            if fullCount > words.count + Self.fullReadSlack {
                TimingLog.shared.note("final: full read (\(fullCount) words; pieces gave only \(words.count))")
                var result = full
                result.processingTime = Date().timeIntervalSince(started)
                return result
            }
            TimingLog.shared.note("final: pieces (\(words.count) words; full read gave \(fullCount))")
        }
        open.processingTime = Date().timeIntervalSince(started)
        return open
    }

    /// True when the words leave a gap of 0.8 s or more that holds speech:
    /// the sign that a piece read apart dropped a phrase.
    nonisolated public static func hasUnheardSpeech(_ audio: [Float], words: [TimedWord], rate: Double) -> Bool {
        let floor = FluidAudioEngine.noiseFloor(audio)
        let speech = max(floor * 6, 0.008)
        let frame = Int(0.03 * rate)
        var edges: [(TimeInterval, TimeInterval)] = []
        var previousEnd: TimeInterval = 0
        for word in words {
            edges.append((previousEnd, word.start))
            previousEnd = word.end
        }
        edges.append((previousEnd, Double(audio.count) / rate))
        for (from, to) in edges where to - from >= 0.8 {
            // Leave 0.15 s at each side: word times are approximate.
            var i = Int((from + 0.15) * rate)
            let end = min(audio.count, Int((to - 0.15) * rate))
            var voiced = 0
            while i + frame <= end {
                var sum: Float = 0
                for j in i..<(i + frame) { sum += audio[j] * audio[j] }
                if (sum / Float(frame)).squareRoot() > speech { voiced += 1 }
                i += frame
            }
            if Double(voiced * frame) / rate >= 0.4 { return true }
        }
        return false
    }

    /// After cuts, also read the whole recording at release (see `finalAligned`).
    public var fullReadAfterCuts = true
    /// How many more words the full read needs to replace the pieces.
    static let fullReadSlack = 3

    /// The quietest 20 ms of `audio` between two times, and whether it is
    /// quiet enough to cut at: close to the room noise, not inside speech.
    nonisolated static func quietCut(in audio: [Float], from: TimeInterval, to: TimeInterval, rate: Double) -> (at: TimeInterval, quiet: Bool) {
        let frame = Int(0.02 * rate)
        let lower = max(0, Int(from * rate)), upper = min(audio.count, Int(to * rate))
        guard upper - lower >= frame else { return ((from + to) / 2, false) }
        var best = lower, bestEnergy = Float.infinity
        var i = lower
        while i + frame <= upper {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += audio[j] * audio[j] }
            if sum < bestEnergy { bestEnergy = sum; best = i }
            i += frame / 2
        }
        let rms = (bestEnergy / Float(frame)).squareRoot()
        let floor = FluidAudioEngine.noiseFloor(audio)
        let threshold = max(floor * 3, 0.004)
        var quiet = rms <= threshold
        // The model can miss a word in the gap ("winner here. Drop" read as
        // "winner. Drop"): no speech may lie between the earlier word and the
        // cut, or that word would fall out of every later read.
        let speechLevel = max(floor * 6, 0.008)
        var k = min(upper, lower + Int(0.15 * rate))
        while quiet, k + frame <= best {
            var sum: Float = 0
            for j in k..<(k + frame) { sum += audio[j] * audio[j] }
            if (sum / Float(frame)).squareRoot() > speechLevel { quiet = false }
            k += frame / 2
        }
        return (Double(best + frame / 2) / rate, quiet)
    }

    /// Evaluation hook: `OPENFLOW_READ_LAG` overrides the settle lag.
    nonisolated static var environmentLag: TimeInterval? {
        ProcessInfo.processInfo.environment["OPENFLOW_READ_LAG"].flatMap(Double.init)
    }

    /// Stops polling. A pass already inside the engine finishes on its own but
    /// its result is dropped.
    public func stop() {
        generation += 1
        task?.cancel()
        task = nil
        readTask?.cancel()
        readTask = nil
    }

    /// Forgets the aligned state of the last dictation.
    public func clearAligned() {
        alignedActive = false
        aligned = AlignedPreview()
    }
}
