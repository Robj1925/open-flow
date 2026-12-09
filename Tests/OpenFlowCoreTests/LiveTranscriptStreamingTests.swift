import OpenFlowCore
import Testing

@Suite struct LiveTranscriptStreamingTests {
    @Test func lastWordStaysTentativeUntilSettled() {
        let growing = LiveTranscript.streaming("Google DeepMind just drop", settled: false)
        #expect(growing.committed == ["Google", "DeepMind", "just"])
        #expect(growing.tentative == ["drop"])

        let settled = LiveTranscript.streaming("Google DeepMind just dropped", settled: true)
        #expect(settled.committed == ["Google", "DeepMind", "just", "dropped"])
        #expect(settled.tentative.isEmpty)
    }

    @Test func emptyTextIsEmpty() {
        #expect(LiveTranscript.streaming("", settled: false).isEmpty)
        #expect(LiveTranscript.streaming("   ", settled: false).isEmpty)
    }

    @Test func correctedPhraseReplacesItsStreamedWords() {
        var correction = StreamingCorrection()
        correction.apply(["Google", "DeepMind", "just", "dropped."], replacingStreamWords: 5, upTo: 16_000)
        let preview = correction.transcript(for: "Google deep mind just dropped a new mod", settled: false)
        // The stream split "DeepMind" in two; the main engine did not.
        #expect(preview.committed == ["Google", "DeepMind", "just", "dropped.", "a", "new"])
        #expect(preview.tentative == ["mod"])
    }

    @Test func nothingCorrectedShowsTheStream() {
        let preview = StreamingCorrection().transcript(for: "hello there", settled: true)
        #expect(preview.committed == ["hello", "there"])
        #expect(preview.tentative.isEmpty)
    }

    @Test func quietestPointFindsTheGap() {
        var samples = [Float](repeating: 0.5, count: 1000)
        for i in 600..<640 { samples[i] = 0 }
        let cut = StreamingCorrection.quietestPoint(in: samples, from: 400, to: 1000, frame: 20)
        #expect((600...640).contains(cut))
        // A range shorter than one frame cuts at its end.
        #expect(StreamingCorrection.quietestPoint(in: samples, from: 990, to: 1000, frame: 20) == 1000)
    }

    @Test func matchesStreamedWordsByLetters() {
        let stream = ["Google", "deep", "mind", "just", "drop", "a", "new"]
        // "DeepMind" is one word for the main engine and two in the stream.
        #expect(StreamingCorrection.matchedStreamCount(stream: stream, from: 0, corrected: ["Google", "DeepMind", "just"]) == 4)
        // A misheard word still lines up by its neighbours.
        #expect(StreamingCorrection.matchedStreamCount(stream: stream, from: 4, corrected: ["dropped", "a"]) == 6)
        #expect(StreamingCorrection.matchedStreamCount(stream: stream, from: 7, corrected: ["x"]) == 7)
    }

    @Test func keepsOnlyWordsWithAudioAfterThem() {
        let words = [
            TimedWord(text: "one", start: 0.0, end: 0.4),
            TimedWord(text: "two", start: 0.4, end: 0.9),
            TimedWord(text: "three", start: 1.0, end: 1.5),
        ]
        #expect(StreamingCorrection.stableCount(words, windowDuration: 2.4, lag: 1.0) == 2)
        #expect(StreamingCorrection.stableCount(words, windowDuration: 1.0, lag: 1.0) == 0)
    }

    @Test func pendingReadingShowsUntilThePhraseIsCommitted() {
        var correction = StreamingCorrection()
        correction.setPending(["Google", "DeepMind"], replacingStreamWords: 3)
        #expect(correction.transcript(for: "Google deep mind just", settled: true).committed == ["Google", "DeepMind", "just"])
        correction.apply(["Google", "DeepMind", "just."], replacingStreamWords: 4, upTo: 100)
        #expect(correction.pending.isEmpty)
        #expect(correction.transcript(for: "Google deep mind just so", settled: true).committed == ["Google", "DeepMind", "just.", "so"])
    }
}

@Suite struct PhraseJoinTests {
    @Test func dropsPhraseEndPeriods() {
        #expect(StreamingCorrection.joined(["go", "ahead", "and", "check."], ["Kimmy", "code."]) == ["go", "ahead", "and", "check", "kimmy", "code."])
    }

    @Test func keepsPronounIAndQuestionMarks() {
        #expect(StreamingCorrection.joined(["So."], ["I'm", "here."]) == ["So", "I'm", "here."])
        #expect(StreamingCorrection.joined(["Really?"], ["Yes."]) == ["Really?", "Yes."])
        #expect(StreamingCorrection.joined(["use."], ["OpenAI", "now."]) == ["use", "OpenAI", "now."])
    }
}

@Suite struct CorrectionPlausibilityTests {
    @Test func refusesEmptyOrStrayReadings() {
        #expect(!StreamingCorrection.isPlausible([], replacing: ["current", "session"]))
        #expect(!StreamingCorrection.isPlausible(["Yeah."], replacing: ["current", "session"]))
        #expect(StreamingCorrection.isPlausible(["Current", "session."], replacing: ["cur", "rent", "session"]))
    }
}
