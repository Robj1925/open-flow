import OpenFlowCore
import Testing

/// Words with times; each entry is (text, start, end).
private func timed(_ items: [(String, Double, Double)]) -> [TimedWord] {
    items.map { TimedWord(text: $0.0, start: $0.1, end: $0.2) }
}

@Suite struct AlignedPreviewTests {
    @Test func onlyWordsWithEnoughAudioAfterThemAreSettled() {
        var preview = AlignedPreview()
        preview.lag = 0.8
        preview.ingest(words: timed([("Hello", 0.5, 0.9), ("there", 1.0, 1.4), ("my", 1.5, 1.7)]), start: 0, duration: 2.0)
        // "my" ends 0.3 s before the end of the audio: not settled yet.
        #expect(preview.settled.map(\.text) == ["Hello"])
        let shown = preview.transcript(stream: [])
        #expect(shown.committed == ["Hello"])
        #expect(shown.tentative == ["there", "my"])
    }

    @Test func streamFillsInAfterTheSettledWords() {
        var preview = AlignedPreview()
        preview.ingest(words: timed([("Hello", 0.5, 0.9), ("there", 1.0, 1.4)]), start: 0, duration: 2.4)
        // The stream heard further than the last read.
        let stream = timed([("hello", 0.5, 0.9), ("their", 1.0, 1.4), ("friend", 2.3, 2.7)])
        let shown = preview.transcript(stream: stream)
        #expect(shown.committed == ["Hello", "there"])
        #expect(shown.tentative == ["friend"])
    }

    @Test func beforeTheFirstReadTheStreamIsShownDimmed() {
        let shown = AlignedPreview().transcript(stream: timed([("Testing", 0.3, 0.7)]))
        #expect(shown.committed.isEmpty)
        #expect(shown.tentative == ["Testing"])
    }

    @Test func aPauseFreezesTheWordsBeforeIt() {
        var preview = AlignedPreview()
        preview.leftContext = 0
        preview.keepSeconds = 3
        // Pause between 2.0 and 2.6 s; the audio runs to 7 s.
        preview.ingest(words: timed([
            ("One", 0.5, 1.0), ("two.", 1.2, 2.0), ("Three", 2.6, 3.0), ("four", 3.2, 3.6), ("five", 3.8, 4.3),
        ]), start: 0, duration: 7.0)
        #expect(preview.frozen.map(\.text) == ["One", "two."])
        #expect(abs(preview.windowStart - 2.3) < 0.001)
        // A read made from the old start is ignored.
        preview.ingest(words: timed([("One", 0.5, 1.0)]), start: 0, duration: 7.2)
        #expect(preview.frozen.count == 2)
        // The next read starts at the cut; its times are relative to it.
        preview.ingest(words: timed([("Three", 0.3, 0.7), ("four", 0.9, 1.3), ("five", 1.5, 2.0)]), start: 2.3, duration: 5.0)
        #expect(preview.transcript(stream: []).committed == ["One", "two.", "Three", "four", "five"])
    }

    @Test func aFreshReadKeepsTheCaseHeardBeforeTheCut() {
        var preview = AlignedPreview()
        preview.leftContext = 0
        preview.keepSeconds = 3
        preview.ingest(words: timed([
            ("so", 0.5, 0.8), ("then", 0.9, 1.3), ("we", 1.8, 2.0), ("left", 2.1, 2.5), ("early", 2.8, 3.2),
        ]), start: 0, duration: 7.0)
        #expect(preview.frozen.map(\.text) == ["so", "then"])
        // Without the words before it, the model capitalises "We".
        preview.ingest(words: timed([("We", 0.25, 0.45), ("left", 0.55, 0.95), ("early.", 1.25, 1.65)]), start: 1.55, duration: 5.6)
        #expect(preview.transcript(stream: []).committed == ["so", "then", "we", "left", "early."])
    }

    @Test func longSpeechWithoutPausesIsCutAtTheWidestGap() {
        var preview = AlignedPreview()
        preview.keepSeconds = 3
        preview.forceCutAfter = 8
        var words: [(String, Double, Double)] = []
        var t = 0.2
        for i in 0..<30 {
            // Gaps of 0.05 s, one of 0.2 s after word 9.
            let gap = i == 9 ? 0.2 : 0.05
            words.append(("w\(i)", t, t + 0.25))
            t += 0.25 + gap
        }
        preview.ingest(words: timed(words), start: 0, duration: t + 1)
        #expect(preview.frozen.count == 10)
    }

    @Test func finalWordsAreTheFrozenWordsAndTheLastRead() {
        var preview = AlignedPreview()
        preview.leftContext = 0
        preview.keepSeconds = 3
        preview.ingest(words: timed([
            ("Hi", 0.3, 0.6), ("all.", 0.7, 1.0), ("Next", 2.0, 2.4), ("bit", 2.5, 2.8), ("more", 3.1, 3.5),
        ]), start: 0, duration: 6.0)
        #expect(preview.frozen.map(\.text) == ["Hi", "all."])
        let final = preview.finalWords(open: timed([("Next", 0.5, 0.9), ("bit", 1.0, 1.3), ("more.", 2.9, 3.3)]))
        #expect(final.map(\.text) == ["Hi", "all.", "Next", "bit", "more."])
        #expect(abs(final[2].start - 2.0) < 0.001)
        #expect(abs(preview.windowStart - 1.5) < 0.001)
    }
}

@Suite struct AlignedPreviewSeamTests {
    @Test func streamCopyOfTheLastSettledWordIsNotShownTwice() {
        var preview = AlignedPreview()
        preview.ingest(words: timed2([("agents", 0.5, 0.9), ("at", 1.0, 1.1)]), start: 0, duration: 2.0)
        // The stream heard "at" 0.1 s later than the read.
        let shown = preview.transcript(stream: timed2([("agents", 0.6, 0.7), ("at", 1.15, 1.2), ("night", 1.4, 1.5)]))
        #expect(shown.committed == ["agents", "at"])
        #expect(shown.tentative == ["night"])
    }

    @Test func aGapWithSpeechIsNotUsedForACut() {
        var preview = AlignedPreview()
        preview.keepSeconds = 3
        preview.ingest(
            words: timed2([("winner", 0.5, 1.0), ("Drop", 2.0, 2.3), ("it", 2.4, 2.6), ("now", 2.7, 3.0)]),
            start: 0, duration: 7.0,
            cutFinder: { _, _ in (1.5, false) }
        )
        #expect(preview.frozen.isEmpty)
    }
}

private func timed2(_ items: [(String, Double, Double)]) -> [TimedWord] {
    items.map { TimedWord(text: $0.0, start: $0.1, end: $0.2) }
}

@Suite struct AlignedPreviewConfirmTests {
    @Test func aWordShowsSolidOnlyAfterTwoReadsAgree() {
        var preview = AlignedPreview()
        preview.confirmWithTwoReads = true
        preview.ingest(words: timed2([("Their", 0.3, 0.6), ("car", 0.7, 1.0)]), start: 0, duration: 2.0)
        #expect(preview.transcript(stream: []).committed.isEmpty)
        #expect(preview.transcript(stream: []).tentative == ["Their", "car"])
        // The next read hears "There" instead: still not confirmed.
        preview.ingest(words: timed2([("There", 0.3, 0.6), ("car", 0.7, 1.0)]), start: 0, duration: 2.3)
        #expect(preview.transcript(stream: []).committed.isEmpty)
        preview.ingest(words: timed2([("There", 0.3, 0.6), ("car", 0.7, 1.0)]), start: 0, duration: 2.6)
        #expect(preview.transcript(stream: []).committed == ["There", "car"])
    }

    @Test func solidWordsStayWhenOneReadDisagrees() {
        var preview = AlignedPreview()
        preview.confirmWithTwoReads = true
        let first = timed2([("scored", 0.3, 0.6), ("83", 0.7, 1.0), ("on", 1.1, 1.2)])
        preview.ingest(words: first, start: 0, duration: 2.2)
        preview.ingest(words: first, start: 0, duration: 2.4)
        #expect(preview.transcript(stream: []).committed == ["scored", "83", "on"])
        // One read hears "eighty three": the shown words stay.
        preview.ingest(words: timed2([("scored", 0.3, 0.6), ("eighty", 0.7, 0.85), ("three", 0.85, 1.0), ("on", 1.1, 1.2)]), start: 0, duration: 2.6)
        #expect(preview.transcript(stream: []).committed == ["scored", "83", "on"])
    }
}

@Suite struct AlignedPreviewChangeTests {
    @Test func aShownWordChangesAfterThreeAgreeingReads() {
        var preview = AlignedPreview()
        preview.confirmWithTwoReads = true
        let a = timed2([("scored", 0.3, 0.6), ("83", 0.7, 1.0)])
        let b = timed2([("scored", 0.3, 0.6), ("eighty", 0.7, 0.85), ("three", 0.85, 1.0)])
        preview.ingest(words: a, start: 0, duration: 2.0)
        preview.ingest(words: a, start: 0, duration: 2.1)
        preview.ingest(words: b, start: 0, duration: 2.2)
        preview.ingest(words: b, start: 0, duration: 2.3)
        #expect(preview.transcript(stream: []).committed == ["scored", "83"])
        preview.ingest(words: b, start: 0, duration: 2.4)
        #expect(preview.transcript(stream: []).committed == ["scored", "eighty", "three"])
    }

    @Test func solidWordsKeepTheirPunctuation() {
        var preview = AlignedPreview()
        preview.confirmWithTwoReads = true
        let first = timed2([("So", 0.3, 0.5), ("Friday", 0.6, 1.0)])
        preview.ingest(words: first, start: 0, duration: 2.0)
        preview.ingest(words: first, start: 0, duration: 2.1)
        #expect(preview.transcript(stream: []).committed == ["So", "Friday"])
        // Later reads add a comma to "So", then a comma to "Friday" as the
        // next word arrives: only the newest solid word may gain one.
        let second = timed2([("So,", 0.3, 0.5), ("Friday,", 0.6, 1.0), ("because", 1.1, 1.5)])
        preview.ingest(words: second, start: 0, duration: 2.5)
        preview.ingest(words: second, start: 0, duration: 2.6)
        #expect(preview.transcript(stream: []).committed == ["So", "Friday,", "because"])
        // A read that drops the comma again does not remove it.
        let third = timed2([("So", 0.3, 0.5), ("Friday", 0.6, 1.0), ("because", 1.1, 1.5), ("we", 1.6, 1.8)])
        preview.ingest(words: third, start: 0, duration: 2.8)
        preview.ingest(words: third, start: 0, duration: 2.9)
        #expect(preview.transcript(stream: []).committed == ["So", "Friday,", "because", "we"])
    }
}

@Suite struct AlignedPreviewContextTests {
    @Test func readsAfterACutGetContextAndDropItsWords() {
        var preview = AlignedPreview()
        preview.keepSeconds = 3
        preview.leftContext = 1.0
        preview.ingest(words: timed2([
            ("One", 0.5, 1.0), ("two.", 1.2, 2.0), ("Three", 2.6, 3.0), ("four", 3.2, 3.6), ("five", 3.8, 4.3),
        ]), start: 0, duration: 7.0)
        #expect(preview.frozen.map(\.text) == ["One", "two."])
        #expect(abs(preview.windowStart - 2.3) < 0.001)
        #expect(abs(preview.readStart - 1.3) < 0.001)
        // The next read starts 1 s before the cut and hears "two." again.
        preview.ingest(words: timed2([("two.", 0.0, 0.7), ("Three", 1.3, 1.7), ("four", 1.9, 2.3), ("five", 2.5, 3.0)]), start: 1.3, duration: 6.0)
        #expect(preview.transcript(stream: []).committed == ["One", "two.", "Three", "four", "five"])
        let final = preview.finalWords(open: timed2([("two.", 0.0, 0.7), ("Three", 1.3, 1.7), ("four", 1.9, 2.3), ("five.", 2.5, 3.0)]))
        #expect(final.map(\.text) == ["One", "two.", "Three", "four", "five."])
    }
}

@Suite @MainActor struct UnheardSpeechTests {
    @Test func aSpeechGapWithoutWordsIsFound() {
        let rate = 16_000.0
        var audio = [Float](repeating: 0.001, count: Int(4 * rate))
        // Speech-level tone from 1.5 to 2.5 s.
        for i in Int(1.5 * rate)..<Int(2.5 * rate) { audio[i] = (i / 40) % 2 == 0 ? 0.1 : -0.1 }
        let none = [TimedWord(text: "a", start: 0.2, end: 0.5), TimedWord(text: "b", start: 3.5, end: 3.8)]
        #expect(LiveTranscriber.hasUnheardSpeech(audio, words: none, rate: rate))
        let heard = none + [TimedWord(text: "c", start: 1.5, end: 2.5)]
        #expect(!LiveTranscriber.hasUnheardSpeech(audio, words: heard.sorted { $0.start < $1.start }, rate: rate))
    }
}

@Suite struct AlignedPreviewSeamToleranceTests {
    @Test func aStreamedCopyWithOtherSpellingIsNotShown() {
        var preview = AlignedPreview()
        preview.ingest(words: timed2([("roughly", 0.5, 0.9), ("ten", 1.0, 1.3)]), start: 0, duration: 2.2)
        // The stream heard the same word as "10", timed a little later.
        let shown = preview.transcript(stream: timed2([("roughly", 0.55, 0.95), ("10", 1.15, 1.45), ("times", 1.6, 1.9)]))
        #expect(shown.committed == ["roughly", "ten"])
        #expect(shown.tentative == ["times"])
    }
}

@Suite struct AlignedPreviewDigitSeamTests {
    @Test func aDigitCopyAtTheSeamIsNotShown() {
        var preview = AlignedPreview()
        preview.ingest(words: timed2([("roughly", 0.5, 0.9), ("ten", 1.0, 1.3)]), start: 0, duration: 2.2)
        // The stream's "10" is timed well after the read's "ten".
        let shown = preview.transcript(stream: timed2([("10", 1.4, 1.7), ("times", 1.8, 2.1)]))
        #expect(shown.tentative == ["times"])
    }
}
