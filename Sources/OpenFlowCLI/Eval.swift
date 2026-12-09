import Foundation
import OpenFlowCore

// Evaluation helpers for `openflow-cli stress` and `openflow-cli replay`.
// A reference transcript with word timings (`<take>.ref.tsv`: start, end,
// word per line) lets the CLI cut dictation-like clips out of a long
// recording and score each transcript by word error rate.

struct RefWord {
    var start: Double
    var end: Double
    var text: String
}

struct EvalClip {
    var name: String
    var samples: [Float]
    /// Words the speaker said inside the clip.
    var reference: [String]
    /// Seconds from the clip start to the end of the last reference word.
    var speechEnd: Double
    /// Start and end of each reference word, in seconds from the clip start.
    var times: [(start: Double, end: Double)] = []
}

func loadReference(for audioPath: String) -> [RefWord]? {
    let url = URL(fileURLWithPath: audioPath).deletingPathExtension().appendingPathExtension("ref.tsv")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return text.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "\t", maxSplits: 2).map(String.init)
        guard parts.count == 3, let s = Double(parts[0]), let e = Double(parts[1]) else { return nil }
        return RefWord(start: s, end: e, text: parts[2])
    }
}

/// Clips that look like dictations: a quiet lead-in (the key goes down,
/// then the speaker starts), 1 to `maxWords` words, and a release point
/// from slightly inside the last word to a little after it.
func makeDictationClips(
    name: String, samples: [Float], words: [RefWord], count: Int, maxWords: Int, noise: Float, rng: inout SplitMix,
    minLength: Double = 0.4, maxLength: Double = 40, maxPause: Double = 1.5
) -> [EvalClip] {
    let rate = AudioCaptureEngine.targetSampleRate
    let total = Double(samples.count) / rate
    var clips: [EvalClip] = []
    guard words.count > 2 else { return clips }
    var attempts = 0
    while clips.count < count, attempts < count * 20 {
        attempts += 1
        let first = Int(rng.unit() * Double(words.count))
        // A dictation starts after a pause: the key goes down, then speech.
        guard first == 0 || words[first].start - words[first - 1].end >= 0.3 else { continue }
        let n = 1 + Int(rng.unit() * Double(maxWords))
        let last = min(words.count - 1, first + n - 1)
        // Stop at a long pause: one dictation is one stretch of talking.
        var stop = first
        while stop < last, words[stop + 1].start - words[stop].end < maxPause { stop += 1 }
        // Most dictations end at the end of a phrase; some are cut short.
        if rng.unit() < 0.8 {
            while stop < words.count - 1, words[stop + 1].start - words[stop].end < 0.3,
                  words[stop + 1].end - words[first].start < maxLength { stop += 1 }
        }
        let lead = 0.15 + rng.unit() * 1.2
        let tail = -0.08 + rng.unit() * 0.7
        let previousEnd = first > 0 ? words[first - 1].end + 0.08 : 0
        let nextStart = stop + 1 < words.count ? words[stop + 1].start - 0.08 : total
        let start = max(previousEnd, words[first].start - lead, 0)
        let end = min(nextStart, words[stop].end + tail, total)
        guard end - start >= minLength, end - start <= maxLength else { continue }
        let a = Int(start * rate), b = Int(end * rate)
        let label = String(format: "%@ %.2f-%.2f", name, start, end)
        var clipSamples = Array(samples[a..<b])
        if noise > 0 {
            // A live mic never gives exact zeros: add its noise floor.
            var noiseRNG = SplitMix(seed: UInt64(a))
            for i in clipSamples.indices { clipSamples[i] += noise * noiseRNG.gaussian() }
        }
        clips.append(EvalClip(
            name: label,
            samples: clipSamples,
            reference: words[first...stop].map(\.text),
            speechEnd: words[stop].end - start,
            times: words[first...stop].map { ($0.start - start, $0.end - start) }
        ))
    }
    return clips
}

/// Long dictations (`seconds` long, about): consecutive speech from a take
/// with every pause longer than 0.6 s cut down to 0.6 s, as if the speaker
/// talked on without stopping. Reference times move with the cuts.
func makeLongClips(
    name: String, samples: [Float], words: [RefWord], count: Int, seconds: ClosedRange<Double>, rng: inout SplitMix
) -> [EvalClip] {
    let rate = AudioCaptureEngine.targetSampleRate
    var clips: [EvalClip] = []
    guard words.count > 10 else { return clips }
    var attempts = 0
    while clips.count < count, attempts < count * 20 {
        attempts += 1
        let target = seconds.lowerBound + rng.unit() * (seconds.upperBound - seconds.lowerBound)
        var first = Int(rng.unit() * Double(words.count - 10))
        while first > 0, words[first].start - words[first - 1].end < 0.3 { first -= 1 }
        var out: [Float] = []
        var times: [(start: Double, end: Double)] = []
        var reference: [String] = []
        // Lead-in before the first word.
        let lead = 0.3 + rng.unit() * 0.6
        var cursor = max(0, words[first].start - lead)
        var i = first
        while i < words.count {
            let word = words[i]
            let gapLimit = 0.6
            if word.start - cursor > gapLimit, i > first {
                // Keep 0.3 s on each side of the cut.
                let a = Int(cursor * rate), b = Int((cursor + 0.3) * rate)
                out += samples[a..<min(b, samples.count)]
                cursor = word.start - 0.3
            }
            let a = Int(cursor * rate), b = Int(word.end * rate)
            guard b <= samples.count, b > a else { break }
            let offset = Double(out.count) / rate - cursor
            out += samples[a..<b]
            times.append((word.start + offset, word.end + offset))
            reference.append(word.text)
            cursor = word.end
            i += 1
            if Double(out.count) / rate >= target, i < words.count, words[i].start - word.end >= 0.25 { break }
        }
        // Release a little after the last word.
        let tail = Int((0.1 + rng.unit() * 0.4) * rate)
        let b = min(samples.count, Int(cursor * rate) + tail)
        out += samples[Int(cursor * rate)..<b]
        guard Double(out.count) / rate >= seconds.lowerBound * 0.9 else { continue }
        var noiseRNG = SplitMix(seed: UInt64(first))
        for k in out.indices { out[k] += 0.002 * noiseRNG.gaussian() }
        clips.append(EvalClip(
            name: String(format: "%@ long from %.1f (%.0f s)", name, words[first].start, Double(out.count) / rate),
            samples: out, reference: reference, speechEnd: times.last?.end ?? 0, times: times
        ))
    }
    return clips
}

func normalizedWords(_ text: String) -> [String] {
    normalizedWords(text.split(whereSeparator: \.isWhitespace).map(String.init))
}

func normalizedWords(_ words: [String]) -> [String] {
    words.flatMap { word -> [String] in
        // Hyphenated words count as their parts ("text-to-speech").
        word.lowercased().split(separator: "-").map { $0.filter { $0.isLetter || $0.isNumber || $0 == "'" } }
            .filter { !$0.isEmpty }
    }
}

/// Word-level edit distance.
func wordErrors(_ hypothesis: [String], _ reference: [String]) -> Int {
    if hypothesis.isEmpty { return reference.count }
    if reference.isEmpty { return hypothesis.count }
    var row = Array(0...reference.count)
    for i in 1...hypothesis.count {
        var diagonal = row[0]
        row[0] = i
        for j in 1...reference.count {
            let above = row[j]
            row[j] = min(row[j] + 1, row[j - 1] + 1, diagonal + (hypothesis[i - 1] == reference[j - 1] ? 0 : 1))
            diagonal = above
        }
    }
    return row[reference.count]
}

/// Small deterministic random source for repeatable test clips.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gaussian() -> Float {
        let u = max(unit(), 1e-12), v = unit()
        return Float((-2 * log(u)).squareRoot() * cos(2 * .pi * v))
    }
}
