import Foundation

/// Drops transcripts that are almost certainly ASR hallucinations on silence
/// or near-silence (Whisper's classic "Thank you." problem).
public struct HallucinationFilter: TranscriptStage {
    /// RMS below this means no speech-level audio was ever captured.
    /// About -50 dBFS. Quiet USB mics (a Shure MV6 at default gain, for
    /// example) put normal speech near 0.007, so 0.01 dropped real dictation
    /// as "Heard nothing". Parakeet transcribes speech at 0.004 correctly.
    public var minimumPeakRMS: Float = 0.003
    /// Dictations shorter than this are noise.
    public var minimumDuration: TimeInterval = 0.3
    /// Whisper-reported no-speech probability above this is discarded.
    public var noSpeechThreshold: Float = 0.7

    /// Phrases Whisper famously produces from silence, matched only when the
    /// audio energy was low — a real quiet "thank you" still goes through.
    private static let silenceArtifacts: Set<String> = [
        "thank you", "thank you.", "thanks for watching", "thanks for watching!",
        "thank you for watching", "thank you for watching.", "you", "you.",
        "bye", "bye.", ".", "the end", "the end.",
        "yeah", "yeah.", "uh", "um", "mm", "hmm", "okay", "okay.",
        "mm-hmm", "uh-huh", "ah", "oh", "uh uh", "um um",
        "subtitles by the amara.org community",
    ]

    /// Filler sounds the model writes for breaths, clicks and hum.
    static let fillers: Set<String> = ["uh", "um", "mm", "hmm", "mm-hmm", "uh-huh", "ah", "oh", "er", "eh"]

    /// The text without case and edge punctuation, for artifact matching.
    static func normalize(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-"))) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// True when the text holds only filler sounds ("Uh,", "Mm-hmm.").
    public static func isOnlyFiller(_ text: String) -> Bool {
        let words = normalize(text).split(separator: " ").map(String.init)
        return !words.isEmpty && words.allSatisfy { fillers.contains($0) }
    }
    /// Below this peak RMS the audio counts as "low energy" for artifact matching.
    public var lowEnergyRMS: Float = 0.04

    public init() {}

    public func process(_ text: String, context: DictationContext) async -> String {
        if context.peakRMS < minimumPeakRMS { return "" }
        if context.audioDuration < minimumDuration { return "" }
        if let noSpeech = context.noSpeechProb, noSpeech > noSpeechThreshold { return "" }

        let lowered = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if context.peakRMS < lowEnergyRMS,
           Self.silenceArtifacts.contains(lowered) || Self.silenceArtifacts.contains(Self.normalize(text)) {
            return ""
        }
        return text
    }
}
