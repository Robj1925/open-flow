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
}
