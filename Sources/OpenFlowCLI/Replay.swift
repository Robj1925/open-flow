import Foundation
import OpenFlowCore

// `openflow-cli replay <audio...>`: plays dictation-like clips in real time
// through the live preview exactly as the app runs it, releases the key at
// the end of each clip, runs the final pass, and scores both.
//
// Per clip it measures:
//   - final WER and empty finals against the reference words;
//   - preview WER at release, and how far the preview at release is from
//     the final text (what the user sees change when the text is pasted);
//   - word lag: time from the end of each spoken word until the preview
//     first shows it (matched in order against the reference);
//   - first-word delay, from the end of the first word;
//   - rewrites: updates that change a word shown earlier than the last one;
//   - release-to-text: from key release until the final text exists.
//
// Environment: REPLAY_N (clips per file), REPLAY_SEED, REPLAY_MAXWORDS,
// REPLAY_MODE (streaming | stream-only | assembler), REPLAY_TIER,
// REPLAY_SETTLE, REPLAY_CORR_INTERVAL, REPLAY_CORR_LAG, REPLAY_VERBOSE.

struct ReplayStats {
    var clips = 0
    var refWords = 0
    var finalErrors = 0
    var finalEmpty = 0
    var previewErrors = 0
    var mismatchErrors = 0
    var finalWords = 0
    var clipsWithMismatch = 0
    var lags: [Double] = []
    var firstWordDelays: [Double] = []
    var unshownWords = 0
    var rewrites = 0
    var solidRewrites = 0
    var shownChanged = 0
    var solidChanged = 0
    var solidSurfaceChanges = 0
    var solidWords = 0
    var shownWords = 0
    var releaseToText: [Double] = []
    var previewEmptyAtRelease = 0
    var fullErrors = 0

    func report(_ title: String) {
        func pct(_ a: Int, _ b: Int) -> String { String(format: "%.2f%%", 100 * Double(a) / Double(max(b, 1))) }
        func median(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.sorted()[v.count / 2] }
        func p90(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.sorted()[min(v.count - 1, Int(Double(v.count) * 0.9))] }
        func mean(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.reduce(0, +) / Double(v.count) }
        print("""
        == \(title): \(clips) clips, \(refWords) words
           final WER \(pct(finalErrors, refWords)), \(finalEmpty) empty finals\(fullErrors > 0 ? " (one full read: " + pct(fullErrors, refWords) + ")" : "")
           preview WER at release \(pct(previewErrors, refWords)), \(previewEmptyAtRelease) empty previews
           preview vs final: \(pct(mismatchErrors, finalWords)) words differ, \(clipsWithMismatch) of \(clips) clips change at paste
           shown words changed at paste: \(pct(shownChanged, shownWords)); solid only: \(pct(solidChanged, solidWords)) of \(solidWords)
           word lag: median \(String(format: "%.2f", median(lags))) s, mean \(String(format: "%.2f", mean(lags))) s, p90 \(String(format: "%.2f", p90(lags))) s; \(unshownWords) words never shown before release
           first word: median \(String(format: "%.2f", median(firstWordDelays))) s, p90 \(String(format: "%.2f", p90(firstWordDelays))) s after it ends
           rewrites of shown words: \(rewrites) (\(String(format: "%.2f", Double(rewrites) / Double(max(clips, 1)))) per clip), of solid words: \(solidRewrites), solid spelling or punctuation: \(solidSurfaceChanges)
           release to final text: median \(String(format: "%.0f", median(releaseToText) * 1000)) ms, p90 \(String(format: "%.0f", p90(releaseToText) * 1000)) ms
        """)
    }
}

/// For each reference word, how many leading reference words `shown` covers
/// in order (longest common subsequence against the reference prefix).
func matchedReferencePrefix(_ shown: [String], _ reference: [String]) -> Int {
    guard !shown.isEmpty, !reference.isEmpty else { return 0 }
    // lcs[j] = LCS of shown and reference[0..<j]; the count of reference
    // words covered is the largest j whose LCS reaches j - (allowed misses).
    var row = [Int](repeating: 0, count: reference.count + 1)
    for word in shown {
        var diagonal = 0
        for j in 1...reference.count {
            let above = row[j]
            row[j] = word == reference[j - 1] ? diagonal + 1 : max(row[j], row[j - 1])
            diagonal = above
        }
    }
    // A reference word counts as shown once the LCS reaches it, allowing the
    // misrecognised words before it: the last j where row[j] increased.
    var last = 0
    for j in 1...reference.count where row[j] > row[j - 1] { last = j }
    return last
}

@MainActor
func runReplay(paths: [String]) async throws {
    let env = ProcessInfo.processInfo.environment
    let perFile = env["REPLAY_N"].flatMap(Int.init) ?? 12
    let maxWords = env["REPLAY_MAXWORDS"].flatMap(Int.init) ?? 30
    let mode = env["REPLAY_MODE"] ?? "streaming"
    let verbose = env["REPLAY_VERBOSE"] != nil
    var rng = SplitMix(seed: env["REPLAY_SEED"].flatMap(UInt64.init) ?? 11)
    let rate = AudioCaptureEngine.targetSampleRate
    let hints = TranscriptionHints(language: "en")

    var clips: [EvalClip] = []
    for path in paths {
        guard let words = loadReference(for: path) else { continue }
        let capture = try loadAudioFile(path)
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        if env["REPLAY_LONG"] != nil {
            // Long dictations: 30 to 90 s, short thinking pauses allowed.
            clips += makeLongClips(name: name, samples: capture.samples, words: words, count: perFile, seconds: 20...75, rng: &rng)
        } else {
            clips += makeDictationClips(name: name, samples: capture.samples, words: words, count: perFile, maxWords: maxWords, noise: 0.002, rng: &rng)
        }
    }
    let totalSeconds = clips.reduce(0) { $0 + Double($1.samples.count) / rate }
    print(String(format: "%d clips, %.0f s of audio, mode %@", clips.count, totalSeconds, mode))

    let batch = try await prepare(ModelCatalog.parakeetV3)
    var streaming: StreamingPreviewEngine?
    if mode != "assembler" && mode != "aligned-nostream" {
        let tier = StreamingPreviewEngine.Tier(rawValue: env["REPLAY_TIER"] ?? "320") ?? .ms320
        let engine = StreamingPreviewEngine(tier: tier)
        try await engine.prepare { _ in }
        streaming = engine
    }

    var stats = ReplayStats()
    for clip in clips {
        if mode == "final-only" {
            // Batch decode of each whole clip, no preview: to compare finals.
            let final = (try? await batch.transcribe(clip.samples, hints: hints).text) ?? ""
            let errors = wordErrors(normalizedWords(final), normalizedWords(clip.reference))
            stats.clips += 1
            stats.refWords += normalizedWords(clip.reference).count
            stats.finalErrors += errors
            if final.isEmpty { stats.finalEmpty += 1 }
            print("FINAL\t\(clip.name)\t\(errors)\t\(final)")
            continue
        }
        let live = LiveTranscriber()
        if let v = env["REPLAY_SETTLE"].flatMap(Double.init) { live.streamingSettleTime = v }
        if let v = env["REPLAY_CORR_INTERVAL"].flatMap(Double.init) { live.correctionInterval = v }
        if let v = env["REPLAY_CORR_LAG"].flatMap(Double.init) { live.correctionLag = v }
        let reference = normalizedWords(clip.reference)
        let samples = clip.samples
        var timeline: [(t: Double, words: [String])] = []
        var solidTimeline: [[String]] = []
        let startedAt = Date()
        live.onUpdate = { transcript in
            timeline.append((Date().timeIntervalSince(startedAt), transcript.committed + transcript.tentative))
            solidTimeline.append(transcript.committed)
        }
        // The app warms the batch engine with a silent pass at key down.
        Task { _ = try? await batch.transcribe([Float](repeating: 0, count: Int(rate * 0.6)), hints: hints) }
        let reveal: @Sendable () -> [Float] = {
            let available = min(samples.count, Int(Date().timeIntervalSince(startedAt) * rate))
            return Array(samples.prefix(available))
        }
        let engineForReads: TranscriptionEngine = batch
        if mode.hasPrefix("aligned") {
            if let v = env["REPLAY_READ_INTERVAL"].flatMap(Double.init) { live.readInterval = v }
            live.startAligned(streaming: mode == "aligned-nostream" ? nil : streaming, reader: { engineForReads }, hints: hints, samples: reveal)
        } else if let streaming {
            if mode == "stream-only" {
                live.startStreaming(engine: streaming, corrector: nil, hints: hints, samples: reveal)
            } else {
                let engine: TranscriptionEngine = batch
                live.startStreaming(engine: streaming, corrector: { engine }, hints: hints, samples: reveal)
            }
        } else {
            let engine: TranscriptionEngine = batch
            live.start(hints: hints, engine: { engine }, samples: reveal)
        }
        let duration = Double(samples.count) / rate
        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        // Key release.
        let released = Date()
        live.stop()
        let previewWords = timeline.last?.words ?? []
        let final: String
        if mode.hasPrefix("aligned"), let result = try? await live.finalAligned(samples: samples, engine: batch, hints: hints) {
            final = result.text
        } else {
            final = (try? await batch.transcribe(samples, hints: hints).text) ?? ""
        }
        if env["REPLAY_ALSO_FULL"] != nil, mode.hasPrefix("aligned") {
            let full = (try? await batch.transcribe(samples, hints: hints).text) ?? ""
            let fullErrors = wordErrors(normalizedWords(full), reference)
            stats.fullErrors += fullErrors
            let alignedErrors = wordErrors(normalizedWords(final), reference)
            if alignedErrors != fullErrors, env["REPLAY_SHOW_FULL_DIFF"] != nil {
                // Words where the aligned final and one full read differ.
                let a = normalizedWords(final), b = normalizedWords(full)
                var i = 0
                while i < min(a.count, b.count), a[i] == b[i] { i += 1 }
                var j = 0
                while j < min(a.count, b.count) - i, a[a.count - 1 - j] == b[b.count - 1 - j] { j += 1 }
                print("-- \(clip.name): aligned \(alignedErrors) errors, full read \(fullErrors)")
                print("   aligned: …\(a[max(0, i - 4)..<(a.count - j)].joined(separator: " "))…")
                print("   full:    …\(b[max(0, i - 4)..<(b.count - j)].joined(separator: " "))…")
            }
        }
        let releaseToText = Date().timeIntervalSince(released)

        let finalNorm = normalizedWords(final)
        let previewNorm = normalizedWords(previewWords)
        stats.clips += 1
        stats.refWords += reference.count
        stats.finalErrors += wordErrors(finalNorm, reference)
        if final.isEmpty, !reference.isEmpty { stats.finalEmpty += 1 }
        stats.previewErrors += wordErrors(previewNorm, reference)
        if previewWords.isEmpty { stats.previewEmptyAtRelease += 1 }
        let mismatch = wordErrors(previewNorm, finalNorm)
        // Shown words that change at paste: the preview against the best
        // matching start of the final (words said after it do not count).
        var shownChanged = previewNorm.count
        for k in 0...finalNorm.count {
            shownChanged = min(shownChanged, wordErrors(previewNorm, Array(finalNorm.prefix(k))))
        }
        stats.shownChanged += shownChanged
        stats.shownWords += previewNorm.count
        let solidNorm = normalizedWords(solidTimeline.last ?? [])
        var solidChanged = solidNorm.count
        for k in 0...finalNorm.count {
            solidChanged = min(solidChanged, wordErrors(solidNorm, Array(finalNorm.prefix(k))))
        }
        stats.solidChanged += solidChanged
        stats.solidWords += solidNorm.count
        if solidChanged > 0, env["REPLAY_SHOW_SOLID_CHANGES"] != nil {
            print("-- solid changed at paste: \(clip.name)\n   solid: \(solidNorm.suffix(25).joined(separator: " "))\n   final: \(finalNorm.suffix(30).joined(separator: " "))")
        }
        stats.mismatchErrors += mismatch
        stats.finalWords += finalNorm.count
        if mismatch > 0 { stats.clipsWithMismatch += 1 }
        stats.releaseToText.append(releaseToText)

        // Word lag and first-word delay.
        var shownAt = [Double?](repeating: nil, count: reference.count)
        var previous: [String] = []
        for entry in timeline {
            let words = normalizedWords(entry.words)
            let covered = matchedReferencePrefix(words, reference)
            for k in 0..<covered where shownAt[k] == nil { shownAt[k] = entry.t }
            // A rewrite changes a word that was not the newest one.
            let common = zip(previous, words).prefix { $0 == $1 }.count
            if previous.count >= 2, common < previous.count - 1 {
                stats.rewrites += 1
                if env["REPLAY_SHOW_REWRITES"] != nil {
                    let from = max(0, common - 3)
                    print(String(format: "   %5.2f s  ", entry.t) + "…\(previous[from...].joined(separator: " "))  →  …\(words[min(from, words.count)...].joined(separator: " "))")
                }
            }
            previous = words
        }
        // Spelling or punctuation changes of solid words (case and commas
        // count here, unlike the normalized word changes below).
        var previousRaw: [String] = []
        for solid in solidTimeline {
            let common = zip(previousRaw, solid).prefix { $0 == $1 }.count
            if common < min(previousRaw.count, solid.count) { stats.solidSurfaceChanges += 1 }
            previousRaw = solid
        }
        // Changes to words shown as solid (not dimmed).
        var previousSolid: [String] = []
        for solid in solidTimeline {
            let words = normalizedWords(solid)
            let common = zip(previousSolid, words).prefix { $0 == $1 }.count
            if common < previousSolid.count {
                stats.solidRewrites += 1
                if env["REPLAY_SHOW_SOLID"] != nil {
                    let from = max(0, common - 2)
                    print("   solid: …\(previousSolid[from...].prefix(6).joined(separator: " ")) → …\(words[min(from, words.count)...].prefix(6).joined(separator: " "))")
                }
            }
            previousSolid = words
        }
        for k in reference.indices where k < clip.times.count {
            if let t = shownAt[k] {
                stats.lags.append(max(0, t - clip.times[k].end))
            } else {
                stats.unshownWords += 1
            }
        }
        if let t = shownAt.first ?? nil, let firstEnd = clip.times.first?.end {
            stats.firstWordDelays.append(max(0, t - firstEnd))
        }
        if verbose || mismatch > 0 && env["REPLAY_SHOW_MISMATCH"] != nil {
            print("-- \(clip.name)\n   ref:     \(clip.reference.joined(separator: " "))\n   preview: \(previewWords.joined(separator: " "))\n   final:   \(final)")
        }
        // Let the engine drain before the next clip, like a pause between dictations.
        try await Task.sleep(nanoseconds: 300_000_000)
    }
    stats.report(mode)
}
