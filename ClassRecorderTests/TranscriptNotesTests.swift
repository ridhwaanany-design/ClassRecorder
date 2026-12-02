import XCTest
import AVFoundation
@testable import ClassRecorder

final class TranscriptFormatTests: XCTestCase {
    func sample() -> Transcript {
        Transcript(title: "Biology — Week 4", language: "en-US", createdAt: Date(timeIntervalSince1970: 1_790_000_000), segments: [
            .init(start: 3.2, end: 8, text: "Okay, let's get started."),
            .init(start: 9, end: 15, text: "Today is photosynthesis."),
            .init(start: 3725, end: 3730, text: "يا أيها الذين آمنوا"),
        ])
    }

    func testRoundTrip() {
        let s = TranscriptFile.serialize(sample())
        XCTAssertTrue(s.contains("[00:00:03] Okay, let's get started."))
        XCTAssertTrue(s.contains("[01:02:05] يا أيها الذين آمنوا"))
        let back = TranscriptFile.parse(s, fallbackTitle: "x")
        XCTAssertEqual(back.title, "Biology — Week 4")
        XCTAssertEqual(back.language, "en-US")
        XCTAssertEqual(back.segments.map(\.text), sample().segments.map(\.text))
        XCTAssertEqual(back.segments.map(\.start), [3, 9, 3725])
        XCTAssertLessThanOrEqual(back.segments[0].end, 9, "a line ends where the next starts")
    }

    func testLenientParsing() {
        let t = TranscriptFile.parse("intro without stamp\n[01:05] hello there\ncontinued line\n\n[1:00:00] later", fallbackTitle: "T")
        XCTAssertEqual(t.title, "T")
        XCTAssertEqual(t.segments.map(\.start), [0, 65, 3600])
        XCTAssertEqual(t.segments[1].text, "hello there continued line")
    }

    func testSubtitles() {
        let srt = TranscriptFile.render(sample(), as: .srt)
        XCTAssertTrue(srt.hasPrefix("1\n00:00:03,200 --> "), srt)
        let vtt = TranscriptFile.render(sample(), as: .vtt)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n00:00:03.200 --> "), vtt)
        // A long line is split into cues of at most two short lines.
        let long = Transcript(title: "x", language: "en", createdAt: Date(), segments: [
            .init(start: 0, end: 20, text: String(repeating: "word ", count: 60).trimmingCharacters(in: .whitespaces)),
        ])
        let cues = TranscriptFile.cues(long)
        XCTAssertGreaterThan(cues.count, 2)
        XCTAssertTrue(cues.allSatisfy { $0.text.split(separator: "\n").allSatisfy { $0.count <= 60 } })
        XCTAssertEqual(cues.last!.end, 20, accuracy: 0.01)
    }

    func testSegmentAtTime() {
        let t = sample()
        XCTAssertNil(t.segmentIndex(at: 1))
        XCTAssertEqual(t.segmentIndex(at: 5), 0)
        XCTAssertEqual(t.segmentIndex(at: 9.5), 1)
        XCTAssertNil(t.segmentIndex(at: 100), "long silence after a line isn't highlighted")
    }

    func testBuilderGroupsIntoReadableLines() {
        typealias P = TranscriptBuilder.Phrase
        let phrases = [
            P(start: 0, end: 0.3, text: "Good"), P(start: 0.3, end: 1, text: " morning, everyone."),
            P(start: 1, end: 2.5, text: " Today we"), P(start: 2.5, end: 4.5, text: " talk about photosynthesis."),
            P(start: 9, end: 10, text: "After a pause."),
            P(start: 10.5, end: 13, text: "إنما الأعمال بالنيات", isForeign: true),
            P(start: 13, end: 14, text: " and more"),
        ]
        let segs = TranscriptBuilder.segments(from: phrases)
        XCTAssertEqual(segs.map(\.text), ["Good morning, everyone. Today we talk about photosynthesis.", "After a pause.",
                                          "إنما الأعمال بالنيات", "and more"])
        XCTAssertEqual(segs.map(\.start), [0, 9, 10.5, 13])
    }

    func testScriptHelpers() {
        XCTAssertGreaterThan(TextScript.arabicRatio("الحمد لله"), 0.99)
        XCTAssertEqual(TextScript.arabicRatio("hello"), 0)
        XCTAssertTrue(TextScript.isRightToLeft("\u{200F}إنما الأعمال بالنيات"))
        XCTAssertEqual(TextScript.clean("\u{200F} نص "), "نص")
    }

    func testWordFixes() {
        let d = UserDefaults(suiteName: "wordfixes-\(UUID().uuidString)")!
        WordFixes.set("clios", "qiyas", d)
        WordFixes.set("HD had", "ijtihad", d)
        WordFixes.set("had", "HAD", d); WordFixes.remove("had", d)
        let fixes = WordFixes.all(d)
        XCTAssertEqual(fixes.map(\.heard), ["clios", "HD had"], "sorted by what was heard")
        XCTAssertEqual(WordFixes.apply(fixes, to: "We don't do Clios. What are the conditions for HD had?"),
                       "We don't do qiyas. What are the conditions for ijtihad?")
        XCTAssertEqual(WordFixes.apply(fixes, to: "cliosis HD hadith"), "cliosis HD hadith", "whole words only")
        XCTAssertEqual(WordFixes.apply(fixes, to: "لا مساغ للاجتهاد"), "لا مساغ للاجتهاد")
    }

    func testParallelSplitsAtQuietMoments() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("macOS 26") }
        XCTAssertEqual(ModernEngine.pieces(for: 120, cores: 12), 1, "short files: one recognizer")
        XCTAssertEqual(ModernEngine.pieces(for: 2959, cores: 10), 8)
        XCTAssertEqual(ModernEngine.pieces(for: 2959, cores: 4), 2)
        XCTAssertEqual(ModernEngine.pieces(for: 600, cores: 10), 3)
        XCTAssertEqual(ModernEngine.pieces(for: 7200, cores: 32), 8, "capped")
        // 10 minutes of "speech" at -20 dB with a short quiet gap 12 s after the halfway mark.
        var levels = [Float](repeating: -20, count: 30_000)
        for i in 15_600..<15_640 { levels[i] = -70 }
        let cut = ModernEngine.cuts(AudioEnvelope(levels: levels, windowSeconds: 0.02), pieces: 2)
        XCTAssertEqual(cut.count, 1)
        XCTAssertEqual(cut[0], 312.4, accuracy: 0.3, "lands in the gap, not mid-word at 300 s")
    }

    func testArabicPhrases() {
        XCTAssertEqual(ArabicPhrases.apply("the Prophet sallallahu alayhi wa sallam said"), "the Prophet ﷺ said")
        XCTAssertEqual(ArabicPhrases.apply("The Prophet, Salallahu Alaihi Wasallam, said"), "The Prophet, ﷺ, said")
        XCTAssertEqual(ArabicPhrases.apply("we'll finish, insha'Allah, next week"), "we'll finish, إِنْ شَاءَ اللَّهُ, next week")
        XCTAssertTrue(ArabicPhrases.apply("Allah subhanahu wa ta'ala says").contains("سُبْحَانَهُ وَتَعَالَىٰ"))
        XCTAssertTrue(ArabicPhrases.apply("Abu Bakr radiallahu anhu").hasSuffix("رَضِيَ اللَّهُ عَنْهُ"))
        // Ordinary English is never touched.
        let english = "The salary of the alarm is allocated to Allan in Malaysia."
        XCTAssertEqual(ArabicPhrases.apply(english), english)
    }

    func testForeignStretches() throws {
        guard #available(macOS 26.0, *) else { throw XCTSkip("macOS 26") }
        typealias P = TranscriptBuilder.Phrase
        // Word-level output around a hadith, as the English recognizer really produced it.
        let w: [P] = [
            P(start: 34.4, end: 35.0, text: " Hadith", confidence: 0.82), P(start: 35.6, end: 36.0, text: " Umar", confidence: 0.49),
            P(start: 36.0, end: 36.4, text: " Ibn", confidence: 0.84), P(start: 36.5, end: 37.0, text: " Kadab,", confidence: 0.74),
            P(start: 37.0, end: 37.3, text: " Radi", confidence: 0.67), P(start: 37.3, end: 38.4, text: " Alahuanhu.", confidence: 0.37),
            P(start: 38.5, end: 39.1, text: " In", confidence: 0.45), P(start: 39.1, end: 39.6, text: " Namal,", confidence: 0.04),
            P(start: 39.6, end: 40.3, text: " Amalibin", confidence: 0.17), P(start: 40.3, end: 41.0, text: " Niyat,", confidence: 0.27),
            P(start: 41.0, end: 41.3, text: " wa", confidence: 0.16), P(start: 42.9, end: 43.3, text: " Man,", confidence: 0.02),
            P(start: 43.3, end: 43.6, text: " now.", confidence: 0.30), P(start: 43.6, end: 44.6, text: " Actions", confidence: 0.95),
            P(start: 44.6, end: 44.8, text: " are", confidence: 0.99),
        ]
        let s = ForeignPass.stretches(phrases: w, voiced: { _, _ in 0.1 }, duration: 50)
        XCTAssertEqual(s.count, 1, "\(s)")
        XCTAssertEqual(s[0].words, 4...12, "takes in the doubtful 'Radi', stops before 'Actions'")
        XCTAssertEqual(s[0].start, 37.0, accuracy: 0.01)
        XCTAssertLessThan(s[0].mainConfidence, 0.3)
        // A swallowing neighbour: "Actions" lasting 2.2 s right after the quotation.
        var long = Array(w[4...9]); long.append(P(start: 41.3, end: 43.5, text: " Actions", confidence: 0.94))
        let ext = ForeignPass.stretches(phrases: long, voiced: { _, _ in 0 }, duration: 50)
        XCTAssertEqual(ext.first?.end ?? 0, 42.9, accuracy: 0.01)
        // A single unsure word (a name) is left alone.
        XCTAssertTrue(ForeignPass.stretches(phrases: Array(w[0...3]), voiced: { _, _ in 0 }, duration: 40).isEmpty)
        // Voiced silence: speech the recognizer skipped entirely.
        let gap = ForeignPass.stretches(phrases: [P(start: 0, end: 4.4, text: "said:"), P(start: 9.1, end: 10, text: "Actions")],
                                        voiced: { a, b in (a >= 4 && b <= 10) ? 0.9 : 0.1 }, duration: 10)
        XCTAssertEqual(gap.count, 1)
        XCTAssertNil(gap[0].words)

        let ar = Locale(identifier: "ar-SA")
        XCTAssertTrue(ForeignPass.accept(text: "يا أيها الذين آمنوا", confidence: 0.68, mainConfidence: 0.21, locale: ar))
        XCTAssertFalse(ForeignPass.accept(text: "أكشن زباين First id", confidence: 0.20, mainConfidence: 0, locale: ar), "low confidence")
        XCTAssertFalse(ForeignPass.accept(text: "okay so today", confidence: 0.9, mainConfidence: 0, locale: ar), "not Arabic script")
        XCTAssertTrue(ForeignPass.accept(text: "إنما الأعمال بالنيات", confidence: 0.30, mainConfidence: 0.31, locale: ar), "a real hadith at 0.30")
        XCTAssertFalse(ForeignPass.accept(text: "سماوي واسع", confidence: 0.16, mainConfidence: 0.35, locale: ar), "English heard as Arabic")
        XCTAssertFalse(ForeignPass.accept(text: "يا أيها", confidence: 0.4, mainConfidence: 0.6, locale: ar), "main recognizer was surer")
    }
}

final class NotesAssemblyTests: XCTestCase {
    func lines(_ texts: [String]) -> [TranscriptSegment] {
        texts.enumerated().map { TranscriptSegment(start: Double($0.offset) * 5, end: Double($0.offset) * 5 + 4, text: $0.element) }
    }

    func testChunksRespectBudgetAndNeverSplitLines() {
        let ls = lines((0..<200).map { "line \($0) with a handful of ordinary words in it" })
        let chunks = NotesAssembly.chunks(ls, budget: 300)
        XCTAssertGreaterThan(chunks.count, 5)
        XCTAssertEqual(chunks.first?.lowerBound, 0)
        XCTAssertEqual(chunks.last?.upperBound, 200)
        for (a, b) in zip(chunks, chunks.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
        for c in chunks {
            let cost = c.reduce(0) { $0 + NotesAssembly.estimateTokens(ls[$1].text) + 4 }
            XCTAssertLessThanOrEqual(cost, 300)
        }
    }

    func testParseNumbered() {
        let reply = "Here you go:\n1| Okay, so today we continue.\n2 | The Prophet said this.\n\nnot a line\n3|   \n2| duplicate ignored"
        XCTAssertEqual(NotesAssembly.parseNumbered(reply), [1: "Okay, so today we continue.", 2: "The Prophet said this."])
    }

    func testNumberedSkipsQuotesAndIsContiguous() {
        let ls = lines(["first line", "يا أيها الذين آمنوا", "third line", "the Prophet ﷺ said"])
        let (prompt, index) = NotesAssembly.numbered(ls, range: 0..<4)
        XCTAssertEqual(prompt, "1| first line\n2| third line\n3| the Prophet «A1» said")
        XCTAssertEqual(index, [1: 0, 2: 2, 3: 3])
    }

    func testAcceptEditGuards() {
        let original = "so um the second condition is tahara purity so you need wudu"
        XCTAssertTrue(NotesAssembly.acceptEdit(original: original, edited: "So the second condition is tahara, purity, so you need wudu."))
        XCTAssertFalse(NotesAssembly.acceptEdit(original: original, edited: "Purity."), "too short: content dropped")
        XCTAssertFalse(NotesAssembly.acceptEdit(original: original, edited: "So washing the face is the first obligation of wudu and then the arms."),
                       "the next line's text under this number")
        XCTAssertFalse(NotesAssembly.acceptEdit(original: original + " " + original, edited: original + " " + original + " and much more invented text to pad it out further and further"))
        XCTAssertFalse(NotesAssembly.acceptEdit(original: "the Prophet «A1» said", edited: "the Prophet said"), "marker dropped")
        XCTAssertTrue(NotesAssembly.acceptEdit(original: "the Prophet «A1» said", edited: "The Prophet «A1» said:"))
    }

    func testMaskAndMerge() {
        let (m, map) = NotesAssembly.mask("the Prophet ﷺ said إنما الأعمال بالنيات right")
        XCTAssertEqual(m, "the Prophet «A1» said «A2» right")
        XCTAssertEqual(NotesAssembly.unmask("The Prophet «A1» said «A2», right.", map), "The Prophet ﷺ said إنما الأعمال بالنيات, right.")

        let ls = lines(["um okay so today we start", "يا أيها الذين آمنوا", "the the cell divides"])
        let (out, rejected) = NotesAssembly.merge(ls, range: 0..<3, answers: [0: "Okay, so today we start.", 2: "totally different invented sentence here"])
        XCTAssertEqual(out[0].text, "Okay, so today we start.")
        XCTAssertEqual(out[1].text, "يا أيها الذين آمنوا", "quotations are never edited")
        XCTAssertEqual(out[2].text, "The cell divides", "a rejected answer falls back to the mechanical clean-up")
        XCTAssertEqual(rejected, 1)
    }

    func testProofreadKeepsUnansweredLines() {
        let ls = lines(["The cell divides by mitosis.", "Then the nucleus splits in to two.", "Each daughter cell is identical."])
        let (out, rejected) = NotesAssembly.merge(ls, range: 0..<3, answers: [1: "Then the nucleus splits into two.", 2: "Bananas are yellow fruit."],
                                                  keepUnanswered: true)
        XCTAssertEqual(out.map(\.text), ["The cell divides by mitosis.", "Then the nucleus splits into two.", "Each daughter cell is identical."])
        XCTAssertEqual(rejected, 1, "the unrelated 'correction' is ignored, not used and not mechanically rewritten")
    }

    func testBasicCleanAndCapitalisation() {
        XCTAssertEqual(NotesAssembly.basicClean("um so uh the the answer is, um, yes"), "So the answer is, yes")
        var ls = lines(["first sentence ends.", "next starts lower", "and continues here.", "يا أيها", "after the quote"])
        NotesAssembly.capitalizeSentences(&ls)
        XCTAssertEqual(ls.map(\.text), ["First sentence ends.", "Next starts lower", "and continues here.", "يا أيها", "After the quote"])
    }

    func testVisualValidation() {
        typealias V = ClassNotes.Visual
        let item = { (l: String) in V.Item(label: l, detail: "", values: [], number: nil) }
        XCTAssertNil(NotesAssembly.validVisual(V(kind: .steps, title: "One step", columns: [], items: [item("only")])))
        XCTAssertNotNil(NotesAssembly.validVisual(V(kind: .steps, title: "Wudu", columns: [], items: [item("Face"), item("Arms")])))
        XCTAssertNil(NotesAssembly.validVisual(V(kind: .figures, title: "No numbers", columns: [], items: [item("a"), item("b")])))
        XCTAssertNil(NotesAssembly.validVisual(V(kind: .comparison, title: "No columns", columns: [], items: [item("a"), item("b")])))
    }

    func testGrounding() {
        let source = "First, evaporation, when the sun heats water in oceans and lakes. About 97% of the water is in the oceans and only 3% is fresh."
        XCTAssertTrue(NotesAssembly.grounded("The sun heats water in oceans and lakes", in: source))
        XCTAssertFalse(NotesAssembly.grounded("Puddles drying on a hot sidewalk after rain", in: source), "invented example")
        typealias V = ClassNotes.Visual
        let said = V(kind: .figures, title: "Water", columns: [], items: [.init(label: "Oceans", detail: "", values: [], number: 97), .init(label: "Fresh", detail: "", values: [], number: 3)])
        XCTAssertNotNil(NotesAssembly.groundedVisual(said, in: source))
        var made = said; made.items[1].number = 2.5
        XCTAssertNil(NotesAssembly.groundedVisual(made, in: source), "a number nobody said")
        XCTAssertEqual(NotesAssembly.title(recording: "Biology — Week 4 2026-12-02", suggested: "Photosynthesis"), "Biology — Week 4 2026-12-02")
        XCTAssertEqual(NotesAssembly.title(recording: "Recording 2026-12-02 at 09.41", suggested: "Photosynthesis"), "Photosynthesis")
    }

    func testTextFormatParsing() {
        let reply = """
        Here are the notes.
        **HEADING:** The Conditions of Prayer
        SUMMARY: The teacher lists the conditions.
        They must be met before prayer.
        POINTS:
        - Intention is in the heart.
        2. Purity has two parts.
        * Note: time matters.
        DEFINITIONS:
        - Niyyah: the intention
        - Tahara — purity
        EXAMPLES:
        none
        DIAGRAM: Steps.
        DIAGRAM TITLE: Parts of wudu
        ITEMS:
        - Face | wash the face
        - Arms | up to the elbows
        """
        let d = NotesText.sections(reply, keys: ["HEADING", "SUMMARY", "POINTS", "DEFINITIONS", "EXAMPLES", "DIAGRAM", "DIAGRAM TITLE", "COLUMNS", "ITEMS"])
        XCTAssertEqual(NotesText.first(d, "HEADING"), "The Conditions of Prayer")
        XCTAssertEqual(d["SUMMARY"], ["The teacher lists the conditions.", "They must be met before prayer."])
        XCTAssertEqual(d["POINTS"], ["Intention is in the heart.", "Purity has two parts.", "Note: time matters."], "an unknown 'Note:' label stays inside the list")
        XCTAssertEqual(NotesText.terms(d["DEFINITIONS"] ?? []).map(\.term), ["Niyyah", "Tahara"])
        XCTAssertEqual(d["EXAMPLES"] ?? [], [])
        let v = NotesText.visual(d)
        XCTAssertEqual(v?.kind, .steps)
        XCTAssertEqual(v?.items.map(\.label), ["Face", "Arms"])
        XCTAssertEqual(v?.items.last?.detail, "up to the elbows")

        let fig = NotesText.visual(["DIAGRAM": ["figures"], "DIAGRAM TITLE": ["Units"], "ITEMS": ["Fajr | | | 2", "Dhuhr | 4 units"]])
        XCTAssertEqual(fig?.items.compactMap(\.number), [2, 4])
        let cmp = NotesText.visual(["DIAGRAM": ["comparison"], "DIAGRAM TITLE": ["Awrah"], "COLUMNS": ["In prayer; Covers"], "ITEMS": ["Men | | navel to knee; minimum"]])
        XCTAssertEqual(cmp?.columns, ["In prayer", "Covers"])
        XCTAssertEqual(cmp?.items.first?.values, ["navel to knee", "minimum"])

        let qa = NotesText.questions(["What is niyyah? => The intention.", "Q: What is wudu?", "A: Ablution.", "Why face the qiblah?", "Because it is commanded."])
        XCTAssertEqual(qa.map(\.answer), ["The intention.", "Ablution.", "Because it is commanded."])
        let bare = ["What is the role of chlorophyll?", "What is released when water is split?"]
        XCTAssertTrue(NotesText.questions(bare).isEmpty)
        XCTAssertEqual(NotesText.unansweredQuestions(bare, answered: []), bare)
        XCTAssertEqual(NotesText.unansweredQuestions(["What is wudu? => Ablution."], answered: NotesText.questions(["What is wudu? => Ablution."])), [])
    }

    func testFillersAndSoundAlike() {
        XCTAssertEqual(NotesAssembly.removeFillers("Okay, so, um, Bismillah, let's get started."), "Okay, so, Bismillah, let's get started.")
        XCTAssertEqual(NotesAssembly.removeFillers("So um, to summarize. Uh the time"), "So to summarize. the time")
        XCTAssertEqual(NotesAssembly.removeFillers("Humble umbrella album"), "Humble umbrella album", "words containing 'um' are kept")
        for (heard, meant) in [("voodoo", "wudu"), ("Gosl", "Ghusl"), ("Fodger", "Fajr"), ("Der", "Dhuhr"), ("kidla", "Qibla"), ("Eisha", "Isha"), ("my toe sis", "mitosis")] {
            XCTAssertTrue(NotesAssembly.soundsAlike(heard, meant), "\(heard) ~ \(meant)")
        }
        for (heard, meant) in [("hydrant", "water"), ("era", "body"), ("Arab", "Muslim"), ("Haddath", "Hajj"), ("niyaya", "intention"), ("arcan", "pillars")] {
            XCTAssertFalse(NotesAssembly.soundsAlike(heard, meant), "\(heard) !~ \(meant)")
        }
        let source = "we get the 4 obligatory parts of voodoo. the era of the Prophet. requires Widow or Gosl"
        let c = NotesAssembly.candidateCorrections(["\"voodoo\" => \"wudu\"", "era => body", "number one => washing the face", "Gosl => Ghusl", "missing => absent"], in: source)
        XCTAssertEqual(c.map(\.meant), ["wudu", "Ghusl"])
        XCTAssertEqual(NotesAssembly.apply(c, to: "The parts of Voodoo, then Gosl."), "The parts of wudu, then Ghusl.")
        XCTAssertEqual(NotesAssembly.apply(c, to: "voodoos and Gosling"), "voodoos and Gosling", "whole words only")
    }

    func testPreCleanAndTopicGuard() {
        XCTAssertEqual(NotesAssembly.preClean("What was it? Uh, I, I, I, I, I, Right."), "What was it? I, Right.")
        XCTAssertEqual(NotesAssembly.preClean("it's, it's, it's, uh, It's a unique book"), "it's a unique book")
        XCTAssertEqual(NotesAssembly.preClean("had had better"), "had better")
        XCTAssertTrue(NotesAssembly.plausibleTopicStarts([11, 18, 26], lineCount: 40))
        XCTAssertFalse(NotesAssembly.plausibleTopicStarts(Array(stride(from: 152, through: 215, by: 3)), lineCount: 80))
        XCTAssertFalse(NotesAssembly.plausibleTopicStarts([1, 2, 3, 4, 5, 6, 7, 8, 9], lineCount: 20))
        XCTAssertEqual(NotesAssembly.title(recording: "Week_3_Biology", suggested: "How Cells Make Energy"), "How Cells Make Energy")
    }

    func testTopicSections() {
        let ls = (0..<40).map { TranscriptSegment(start: Double($0) * 10, end: Double($0) * 10 + 9, text: "a line about the topic") }
        let s = NotesAssembly.sections(ls, starts: [0, 3, 10, 22, 38], budget: 10_000)
        XCTAssertEqual(s, [0..<10, 10..<22, 22..<40], "the 30 s section at 3 and the 20 s tail at 38 are merged away")
        XCTAssertEqual(NotesAssembly.sections(ls, starts: [], budget: 10_000), [0..<40])
        XCTAssertGreaterThan(NotesAssembly.sections(ls, starts: [], budget: 60).count, 3, "too long for one answer: split")
    }

    func testDedupeGlossary() {
        let g = NotesAssembly.dedupe([.init(term: "Wudu", meaning: "Ablution"), .init(term: "wudu.", meaning: "x"), .init(term: "Niyyah", meaning: ""), .init(term: "Tahara", meaning: "Purity")])
        XCTAssertEqual(g.map(\.term), ["Wudu", "Tahara"])
    }

    func notes() -> ClassNotes {
        ClassNotes(title: "Conditions of Prayer <1>", subject: "Islamic Studies", topic: "Salah", overview: "An overview.",
                   createdAt: Date(), model: "test", duration: 600,
                   sections: [
                    .init(heading: "Intention", start: 0, end: 300, summary: "About niyyah.", points: ["Actions are by intentions."],
                          definitions: [.init(term: "Niyyah", meaning: "Intention")], examples: ["Fasting"],
                          quotes: [.init(start: 12, text: "إنما الأعمال بالنيات", rtl: true)],
                          visual: .init(kind: .steps, title: "Wudu", columns: [], items: [.init(label: "Face", detail: "", values: [], number: nil), .init(label: "Arms", detail: "to the elbows", values: [], number: nil)])),
                    .init(heading: "Purity", start: 300, end: 600, summary: "", points: ["Wudu is required."], definitions: [], examples: [],
                          quotes: [], visual: .init(kind: .figures, title: "Counts", columns: [], items: [.init(label: "A", detail: "", values: [], number: 3), .init(label: "B", detail: "", values: [], number: 6)])),
                   ],
                   takeaways: ["Intention comes first."], glossary: [.init(term: "Wudu", meaning: "Ablution")],
                   reviewQuestions: [.init(question: "What is niyyah?", answer: "The intention.")],
                   transcript: [.init(start: 0, text: "Hello.", rtl: false), .init(start: 12, text: "إنما الأعمال بالنيات", rtl: true)],
                   stats: .init(words: 1200, wordsPerMinute: 130, quotes: 1, activity: [0.2, 0.8, 0.5]))
    }

    func testMarkdown() {
        let md = NotesRenderer.markdown(notes())
        XCTAssertTrue(md.hasPrefix("# Conditions of Prayer <1>\n"))
        XCTAssertTrue(md.contains("## 1. Intention"))
        XCTAssertTrue(md.contains("`0:00–5:00`"))
        XCTAssertTrue(md.contains("<div dir=\"rtl\">إنما الأعمال بالنيات</div>"))
        XCTAssertTrue(md.contains("```mermaid\nflowchart TD"))
        XCTAssertTrue(md.contains("| A | 3 |"))
        XCTAssertTrue(md.contains("## Review questions"))
        XCTAssertFalse(NotesRenderer.markdown(notes(), includeTranscript: false).contains("## Transcript"))
    }

    func testHTML() {
        let h = NotesRenderer.html(notes(), interactive: true)
        XCTAssertTrue(h.contains("<title>Conditions of Prayer &lt;1&gt;</title>"), "escaped")
        XCTAssertTrue(h.contains("href=\"seek:12\""))
        XCTAssertTrue(h.contains("dir=\"rtl\" lang=\"ar\""))
        XCTAssertTrue(h.contains("class=\"activity\""))
        XCTAssertTrue(h.contains("width:50.0%"), "the figures bar for 3 of 6")
        XCTAssertFalse(NotesRenderer.html(notes(), interactive: false).contains("seek:"))
    }

    func testSidecarsFollowRenameAndTrash() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sidecars-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("Class A.mov"), b = dir.appendingPathComponent("Class B.mov")
        try Data().write(to: a)
        try TranscriptFile.save(TranscriptFormatTests().sample(), for: a)
        try NotesFile.save(notes(), for: a)
        XCTAssertTrue(TranscriptFile.exists(for: a) && NotesFile.exists(for: a))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Class A.mov.notes.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".classrecorder/Class A.mov.notes.json").path))
        Sidecars.move(from: a, to: b)
        XCTAssertFalse(TranscriptFile.exists(for: a) || NotesFile.exists(for: a))
        XCTAssertTrue(TranscriptFile.exists(for: b) && NotesFile.exists(for: b))
        XCTAssertEqual(NotesFile.load(for: b)?.title, "Conditions of Prayer <1>")
    }
}

final class TitleTests: XCTestCase {
    func testSuggestedTitleStartsWithCapital() {
        XCTAssertEqual(NotesAssembly.title(recording: "Week_3_Biology", suggested: "\"lecture on fiqh\""), "Lecture on fiqh")
        XCTAssertEqual(NotesAssembly.title(recording: "Week 3 Physics", suggested: "x"), "Week 3 Physics")
        XCTAssertEqual(NotesAssembly.title(recording: "Recording 2026-12-02", suggested: "  "), "Recording 2026-12-02")
        XCTAssertEqual(NotesAssembly.title(recording: "Week_3_Biology", suggested: "Lecture notes for \"Week_3_Biology\"", topic: "Cell respiration"), "Cell respiration")
        XCTAssertEqual(NotesAssembly.title(recording: "Recording 2026-12-02 10.00", suggested: "", topic: "cell division"), "Cell division")
    }

    func testYesNoAnswersInAnyLayout() {
        XCTAssertEqual(NotesAssembly.yesNo("1| yes\n2| no\n3| Yes, it is", count: 3), [true, false, true])
        // the real reply that once discarded every correction
        XCTAssertEqual(NotesAssembly.yesNo("1| 2| 3| 4| 5|\n\n1| yes| no| no| no| yes", count: 5), [true, false, false, false, true])
        XCTAssertEqual(NotesAssembly.yesNo("1| yes", count: 2), [true, nil], "a missing answer is not a yes")
    }

    func testSubjectTermCorrectionsSoundAlike() {
        let src = "the Kawai of the Majedla say this"
        let c = NotesAssembly.candidateCorrections(["Kawai => qawa'id", "Majedla => Majalla", "say => Quran"], in: src)
        XCTAssertEqual(c.map(\.meant), ["qawa'id", "Majalla"], "a fix must sound like what was heard")
        XCTAssertTrue(NotesAssembly.candidateCorrections(["Much that he doing => Much that he is doing"], in: "Much that he doing it").isEmpty,
                      "adding words is grammar, not a misheard word")
        XCTAssertEqual(NotesAssembly.candidateCorrections(["Ahadid => Hadith"], in: "the Ahadid say").map(\.meant), ["Hadith"])
    }
}

/// Uses the Mac's real speech recognition and model. Skips when they aren't available.
final class LiveSpeechTests: XCTestCase {
    static func say(_ text: String, voice: String? = nil, to url: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        // An explicit voice: when the system voice is a Siri voice, `say -o` writes an empty file.
        p.arguments = ["-v", voice ?? "Samantha", "-o", url.path, text]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw XCTSkip("say failed") }
        let seconds = Double((try? AVAudioFile(forReading: url).length) ?? 0) / 22_050
        guard seconds > 0.5 else { throw XCTSkip("say produced no audio with voice \(voice ?? "Samantha")") }
    }

    /// Joins clips into one file with a short pause between them.
    static func join(_ clips: [URL], to out: URL) throws {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 22_050, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: out, settings: fmt.settings)
        for c in clips {
            let f = try AVAudioFile(forReading: c)
            let input = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: input)
            let conv = AVAudioConverter(from: f.processingFormat, to: fmt)!
            let output = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Double(f.length) * 22_050 / f.processingFormat.sampleRate) + 2048)!
            var given = false
            conv.convert(to: output, error: nil) { _, st in
                if given { st.pointee = .endOfStream; return nil }
                given = true; st.pointee = .haveData; return input
            }
            try file.write(from: output)
            let gap = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 11_025)!
            gap.frameLength = 11_025
            try file.write(from: gap)
        }
    }

    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testEnglishTranscription() async throws {
        let url = dir.appendingPathComponent("lecture.aiff")
        try Self.say("Good morning everyone. Today we are going to talk about photosynthesis. Plants use light energy to turn carbon dioxide and water into sugar.", to: url)
        let started = Date()
        let t: Transcript
        do { t = try await Transcriber.transcribe(url: url, language: "en-US", title: "Lecture") { _ in } }
        catch { throw XCTSkip("Speech recognition unavailable: \(error.localizedDescription)") }
        let text = t.text.lowercased()
        for w in ["photosynthesis", "light energy", "carbon dioxide", "sugar"] { XCTAssertTrue(text.contains(w), "missing “\(w)” in: \(text)") }
        XCTAssertEqual(t.segments.first?.start ?? 9, 0, accuracy: 0.6)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    func testArabicQuotationsInEnglishClass() async throws {
        guard Transcriber.usesModernEngine else { throw XCTSkip("needs macOS 26") }
        let clips = [
            ("Okay, so today we continue with the chapter on prayer. Allah says in Surat al-Maidah:", nil),
            ("يا أيها الذين آمنوا إذا قمتم إلى الصلاة فاغسلوا وجوهكم", "Majed"),
            ("So washing the face is the first obligation of wudu.", nil),
        ].enumerated().map { (i, c) -> URL in
            let u = dir.appendingPathComponent("c\(i).aiff")
            try? Self.say(c.0, voice: c.1, to: u)
            return u
        }
        // A voice that renders no audio (Siri voices, sandboxes) leaves empty files: skip, don't crash joining them.
        guard clips.allSatisfy({ ((try? AVAudioFile(forReading: $0).length) ?? 0) > 11_025 }) else { throw XCTSkip("A voice produced no audio") }
        let url = dir.appendingPathComponent("mixed.caf")
        try Self.join(clips, to: url)
        let t: Transcript
        do { t = try await Transcriber.transcribe(url: url, language: "en-US", secondLanguage: "ar-SA", title: "Mixed") { _ in } }
        catch { throw XCTSkip("Arabic recognition unavailable: \(error.localizedDescription)") }
        let arabic = t.segments.filter { TextScript.isRightToLeft($0.text) }
        XCTAssertEqual(arabic.count, 1, "lines: \(t.segments.map(\.text))")
        XCTAssertTrue(arabic.first?.text.contains("الصلاة") == true, arabic.first?.text ?? "")
        XCTAssertFalse(t.text.lowercased().contains("aiyuha"), "no transliterated gibberish left: \(t.text)")
        XCTAssertTrue(t.text.lowercased().contains("washing the face"))
    }

    func testNotesOnDevice() async throws {
        if let why = NotesEngine.unavailableReason { throw XCTSkip(why) }
        let url = dir.appendingPathComponent("class.aiff")
        try Self.say("""
        Okay so um today we are going to talk about the water cycle. The water cycle has four main stages. \
        First, evaporation, when the sun heats water in oceans and lakes and it turns into vapour. \
        Second, condensation, when the vapour cools and forms clouds. Third, precipitation, which is rain, snow or hail. \
        And fourth, collection, when water gathers in rivers, lakes and oceans and the cycle starts again. \
        About ninety seven percent of the water on Earth is in the oceans, and only about three percent is fresh water.
        """, to: url)
        let t = try await Transcriber.transcribe(url: url, language: "en-US", title: "Science") { _ in }
        let started = Date()
        let n = try await NotesEngine.make(media: url, transcript: t, title: "Science") { _ in }
        print("Notes took \(Date().timeIntervalSince(started)) s:\n\(NotesRenderer.markdown(n))")
        XCTAssertFalse(n.title.isEmpty)
        XCTAssertFalse(n.sections.isEmpty)
        XCTAssertFalse(n.sections.flatMap(\.points).isEmpty)
        let cleaned = n.transcript.map(\.text).joined(separator: " ").lowercased()
        XCTAssertFalse(cleaned.contains(" um "), "fillers removed: \(cleaned)")
        XCTAssertTrue(cleaned.contains("evaporation") && cleaned.contains("condensation") && cleaned.contains("precipitation"))
        XCTAssertGreaterThan(n.stats.words, 60)

        let pdf = dir.appendingPathComponent("notes.pdf")
        try await NotesPDF.write(n, to: pdf)
        let data = try Data(contentsOf: pdf)
        XCTAssertTrue(data.starts(with: Data("%PDF".utf8)))
        XCTAssertGreaterThan(data.count, 10_000)
    }

}
