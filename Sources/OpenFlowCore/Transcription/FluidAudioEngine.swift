import FluidAudio
import Foundation

/// Parakeet TDT 0.6b v3 (multilingual: English plus 24 European languages) via
/// FluidAudio's CoreML runtime. Fastest engine, near-zero silence hallucination,
/// no vocabulary biasing. Dictionary correctness comes from the
/// `DictionaryReplacer` post-pass.
public final class FluidAudioEngine: TranscriptionEngine {
    public let id = "parakeet"
    public let displayName = "Parakeet TDT v3"

    private var manager: AsrManager?

    public var isReady: Bool { manager != nil }

    public init() {}

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard manager == nil else { return }
        let models = try await AsrModels.downloadAndLoad(version: .v3) { update in
            progress(update.fractionCompleted)
        }
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        manager = asr
    }

    /// Seconds of silence added after the audio before decoding.
    nonisolated(unsafe) public static var trailingPadSeconds: TimeInterval = 0.6

    public func transcribe(_ audio: [Float], hints: TranscriptionHints) async throws -> EngineResult {
        guard let manager else {
            throw NSError(domain: "OpenFlow.Engine", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Parakeet model is not loaded yet.",
            ])
        }
        // FluidAudio rejects audio shorter than ~300 ms.
        guard audio.count >= Int(AudioCaptureEngine.targetSampleRate * 0.3) else {
            return EngineResult(text: "", processingTime: 0)
        }
        let started = Date()
        // Parakeet needs a little audio after the last word. Audio that ends
        // right on speech (every live preview window, and a key released
        // mid-word) sometimes decodes to nothing or to a guess ("Yeah." for
        // "current session"). Trailing silence fixes it; timings are unchanged.
        var result = try await decode(audio, manager: manager, lead: 0, tail: Self.trailingPadSeconds)
        if result.text.isEmpty, Self.recoveryEnabled, Self.hasSpeech(audio) {
            // Parakeet TDT v3 sometimes emits no token at all for a clip of
            // clear speech: the outcome flips with tenths of a second of
            // length (FluidAudio #909). FluidAudio retries windows of 2 s and
            // more; a dictation is often shorter. Decode again with the clip
            // moved inside the window, and keep the first reading with words.
            for (lead, tail) in Self.recoveryLadder {
                let retry = try await decode(audio, manager: manager, lead: lead, tail: tail)
                // A retry is there to rescue speech; filler alone ("Uh,")
                // on a breath or a click is not worth typing.
                if !retry.text.isEmpty, !HallucinationFilter.isOnlyFiller(retry.text) {
                    result = retry
                    break
                }
            }
        }
        result.processingTime = Date().timeIntervalSince(started)
        return result
    }

    /// Turns the empty-decode recovery on and off (evaluation only).
    nonisolated(unsafe) public static var recoveryEnabled = true

    /// Lead and tail padding, in seconds, tried in order after an empty decode.
    static let recoveryLadder: [(lead: TimeInterval, tail: TimeInterval)] = [
        (0.5, 0.6), (1.0, 0.0), (0.0, 1.5), (0.25, 0.3),
    ]

    private func decode(_ audio: [Float], manager: AsrManager, lead: TimeInterval, tail: TimeInterval) async throws -> EngineResult {
        let rate = AudioCaptureEngine.targetSampleRate
        let floor = Self.noiseFloor(audio)
        let head = Self.padding(count: Int(rate * lead), rms: floor, seed: 1)
        let end = Self.padding(count: Int(rate * tail), rms: floor, seed: 2)
        let input = head.isEmpty && end.isEmpty ? audio : head + audio + end
        // Fresh decoder state per utterance; dictations are independent.
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(input, decoderState: &decoderState)
        var words = Self.words(from: result.tokenTimings)
        if lead > 0, let shifted = words {
            words = shifted.map { TimedWord(text: $0.text, start: max(0, $0.start - lead), end: max(0, $0.end - lead)) }
        }
        return EngineResult(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            noSpeechProb: nil,
            avgLogprob: nil,
            processingTime: 0,
            words: words
        )
    }

    /// Padding for the decode window. A live microphone never gives exact
    /// zeros, so the padding matches the clip's own noise floor; zeros next to
    /// room noise are a step the model never saw in training.
    nonisolated(unsafe) public static var padWithNoise = true

    static func padding(count: Int, rms: Float, seed: UInt64) -> [Float] {
        guard count > 0 else { return [] }
        guard padWithNoise, rms > 0 else { return [Float](repeating: 0, count: count) }
        var state = seed &* 0x9E37_79B9_7F4A_7C15
        var out = [Float](repeating: 0, count: count)
        // Sum of four uniforms: close enough to Gaussian for a noise floor.
        let scale = rms * (3.0 as Float).squareRoot()
        for i in 0..<count {
            var sum: Float = 0
            for _ in 0..<4 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                sum += Float(state >> 40) / Float(1 << 24) - 0.5
            }
            out[i] = sum * scale
        }
        return out
    }

    /// RMS of the quietest 50 ms frame: the room noise under the speech.
    static func noiseFloor(_ audio: [Float]) -> Float {
        let frame = Int(AudioCaptureEngine.targetSampleRate * 0.05)
        guard audio.count >= frame else { return 0 }
        var quietest = Float.greatestFiniteMagnitude
        var i = 0
        while i + frame <= audio.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += audio[j] * audio[j] }
            quietest = min(quietest, (sum / Float(frame)).squareRoot())
            i += frame
        }
        return quietest == .greatestFiniteMagnitude ? 0 : quietest
    }

    /// Whether the clip holds speech-level audio: at least 150 ms of frames
    /// well above the noise floor and above -50 dBFS.
    static func hasSpeech(_ audio: [Float]) -> Bool {
        let frame = Int(AudioCaptureEngine.targetSampleRate * 0.05)
        guard audio.count >= frame else { return false }
        let threshold = max(0.003, noiseFloor(audio) * 3)
        var loud = 0
        var i = 0
        while i + frame <= audio.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += audio[j] * audio[j] }
            if (sum / Float(frame)).squareRoot() >= threshold { loud += 1 }
            i += frame
        }
        return loud >= 3
    }

    /// Groups SentencePiece tokens into words. FluidAudio renders the word
    /// boundary marker as a leading space, so a token that starts with a
    /// space (or follows a lone boundary token) begins a new word; everything
    /// else, punctuation included, attaches to the word before it.
    static func words(from timings: [TokenTiming]?) -> [TimedWord]? {
        guard let timings, !timings.isEmpty else { return nil }
        var words: [TimedWord] = []
        var boundaryPending = true
        for timing in timings {
            let startsWord = timing.token.hasPrefix(" ") || boundaryPending
            let text = timing.token.trimmingCharacters(in: .whitespaces)
            if text.isEmpty {
                boundaryPending = true
                continue
            }
            boundaryPending = false
            if startsWord || words.isEmpty {
                words.append(TimedWord(text: text, start: timing.startTime, end: timing.endTime))
            } else {
                words[words.count - 1].text += text
                words[words.count - 1].end = max(words[words.count - 1].end, timing.endTime)
            }
        }
        return words.isEmpty ? nil : words
    }

    public func unload() {
        manager = nil
    }

    /// Where FluidAudio caches the Parakeet v3 CoreML weights.
    public static var modelsDirectory: URL {
        AsrModels.defaultCacheDirectory(for: .v3)
    }

    public static var isDownloaded: Bool {
        AsrModels.modelsExist(at: modelsDirectory, version: .v3)
    }
}
