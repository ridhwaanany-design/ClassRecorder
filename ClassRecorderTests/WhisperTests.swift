import XCTest
@testable import ClassRecorder

final class WhisperTests: XCTestCase {
    private func tok(_ s: String, _ a: Double, _ b: Double, p: Double = 0.9) -> WhisperEngine.Token {
        .init(bytes: Array(s.utf8), start: a, end: b, p: p)
    }

    func testTokensJoinIntoWordsAndArabicSurvivesSplitBytes() {
        let arabic = Array("المجتهد".utf8)
        // An Arabic letter cut across two tokens, as byte-level tokens do.
        let a = WhisperEngine.Token(bytes: [0x20] + Array(arabic[0..<5]), start: 2.0, end: 2.2, p: 0.8)
        let b = WhisperEngine.Token(bytes: Array(arabic[5...]), start: 2.2, end: 2.6, p: 0.6)
        let seg = WhisperEngine.Segment(start: 0, end: 3, noSpeech: 0, tokens: [tok(" The", 0, 0.3), tok(" muj", 0.4, 0.6), tok("tahid", 0.6, 1.0), a, b])
        let w = WhisperEngine.words([seg], offset: 100)
        XCTAssertEqual(w.map(\.text), ["The", "mujtahid", "المجتهد"])
        XCTAssertEqual(w[1].start, 100.4, accuracy: 0.001)
        XCTAssertEqual(w[1].end, 101.0, accuracy: 0.001)
        XCTAssertEqual(w[2].confidence, 0.7, accuracy: 0.001)
    }

    func testWordTimesStayInsideTheirLine() {
        let seg = WhisperEngine.Segment(start: 5, end: 6, noSpeech: 0, tokens: [tok(" late", 7, 9)])
        let w = WhisperEngine.words([seg], offset: 0)
        XCTAssertEqual(w[0].start, 6); XCTAssertEqual(w[0].end, 6)
    }

    func testInventedLinesAreDropped() {
        func seg(_ t: String, _ a: Double, ns: Double = 0) -> WhisperEngine.Segment {
            .init(start: a, end: a + 2, noSpeech: ns, tokens: [tok(" " + t, a, a + 2)])
        }
        let loud: (Double, Double) -> Double = { a, _ in a >= 100 ? 0.0 : (a >= 50 ? 0.2 : 0.9) }
        let kept = WhisperEngine.keep([
            seg("We study qiyas.", 0), seg("Thank you.", 10),          // a real thank-you, said out loud
            seg("ترجمة نانسي قنقر", 50),                                // stock credit over quiet audio
            seg("Okay, so.", 60), seg("Okay, so.", 62), seg("Okay, so.", 64), // a decoding loop
            seg("Anything at all", 100),                                // nothing was said
            seg("[BLANK_AUDIO]", 20),
        ], voiced: loud)
        XCTAssertEqual(kept.map(\.text), ["We study qiyas.", "Thank you.", "Okay, so.", "Okay, so."])
    }

    func testPromptCarriesTitleVocabularyAndStyle() {
        XCTAssertEqual(WhisperEngine.prompt(title: "Usul_Al_Fiqh", vocabulary: ["qiyas", "Qiyas", "ijtihad"], language: "en"),
                       "Usul Al Fiqh. qiyas, ijtihad. Okay, so let's begin today's class.")
        XCTAssertEqual(WhisperEngine.prompt(title: "Recording 2026-12-02 10.00", vocabulary: [], language: "fr"), "")
    }

    func testTransliterationAndLatinChecks() {
        XCTAssertTrue(EnglishWords.looksTransliterated("al-wajib"))
        XCTAssertTrue(EnglishWords.looksTransliterated("wa"))
        XCTAssertFalse(EnglishWords.looksTransliterated("So"))
        XCTAssertFalse(EnglishWords.looksTransliterated("المجتهد"))
        XCTAssertTrue(EnglishWords.hasLatinWord("قران سنة حديث Epic لغة"))
        XCTAssertFalse(EnglishWords.hasLatinWord("لا مساغ للاجتهاد في مورد النص"))
    }

    @MainActor func testEnglishHeardOverAQuotationIsTimeWeighted() {
        func w(_ t: String, _ a: Double, _ b: Double, p: Double = 0.9) -> TranscriptBuilder.Phrase { .init(start: a, end: b, text: t, confidence: p) }
        // "you'll find Ibn Abidin" misheard as Arabic: Whisper heard English through it.
        XCTAssertTrue(EnglishWords.heardEnglish([w("you'll", 0, 0.4), w("find", 0.4, 0.8), w("Ibn", 0.8, 1.0), w("Abidin", 1.0, 1.6)], over: 2.0))
        // A 22 s reading that Whisper skipped, leaving a few long or stray words: not English.
        XCTAssertFalse(EnglishWords.heardEnglish([w("Yeah.", 5, 5.3), w("Okay,", 6, 18), w("so", 18, 21)], over: 22))
        // A transliterated quotation.
        XCTAssertFalse(EnglishWords.heardEnglish([w("al-wajib", 0, 0.5), w("wa", 0.5, 0.7), w("ala", 0.7, 0.9), w("al-mujtahid", 0.9, 1.6)], over: 1.8))
    }

    func testQuietCutsMatchTheAppleSplits() {
        var levels = [Float](repeating: -20, count: 3000)
        for i in 1490..<1510 { levels[i] = -80 }
        let env = AudioEnvelope(levels: levels, windowSeconds: 0.02)
        XCTAssertEqual(env.quietCuts(pieces: 2).first ?? 0, 30.0, accuracy: 0.3)
        XCTAssertTrue(env.quietCuts(pieces: 1).isEmpty)
    }
}
