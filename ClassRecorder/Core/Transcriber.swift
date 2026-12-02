import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Speech

/// On-device speech-to-text for recordings. Nothing leaves the Mac.
///
/// macOS 26+: Apple's SpeechAnalyzer + SpeechTranscriber (fast, built for long-form audio).
/// macOS 15: SFSpeechRecognizer with on-device recognition, fed in ~50 s chunks cut at quiet moments.
enum Transcriber {
    enum Phase: Equatable, Sendable {
        case preparing
        case downloadingModel(Double)
        case transcribing(Double)
        case secondLanguage(Double)
    }

    enum Failure: LocalizedError {
        case noAudio, unsupportedLanguage(String), notAuthorized, onDeviceUnavailable(String)
        var errorDescription: String? {
            switch self {
            case .noAudio: return "This recording has no sound to transcribe."
            case .unsupportedLanguage(let l): return "Transcripts aren't available in \(l) on this Mac. Pick another language in Settings."
            case .notAuthorized: return "ClassRecorder needs Speech Recognition access. Turn it on in System Settings → Privacy & Security → Speech Recognition."
            case .onDeviceUnavailable(let l): return "On-device transcription for \(l) isn't installed. Download it in System Settings → Keyboard → Dictation, or update to macOS 26."
            }
        }
    }

    /// Engine used on this Mac. `forceLegacyTranscriber` (defaults) exercises the macOS 15 path on newer systems.
    static var usesModernEngine: Bool {
        if #available(macOS 26.0, *) { return !UserDefaults.standard.bool(forKey: "forceLegacyTranscriber") }
        return false
    }

    static var engineName: String { WhisperModel.isEnabled ? WhisperModel.name : usesModernEngine ? "SpeechAnalyzer" : "SFSpeechRecognizer" }

    /// "" means the Mac's language.
    static func locale(for language: String) -> Locale {
        language.isEmpty ? Locale.current : Locale(identifier: language)
    }

    static func displayName(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// Languages this Mac can transcribe.
    static func supportedLanguages() async -> [Locale] {
        if usesModernEngine, #available(macOS 26.0, *) {
            return await SpeechTranscriber.supportedLocales
        }
        return SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
    }

    /// Languages that can be picked up inside a lecture (quotations, verses), e.g. Arabic.
    static func secondaryLanguages() async -> [Locale] {
        guard usesModernEngine, #available(macOS 26.0, *) else { return [] }
        return await DictationTranscriber.supportedLocales.sorted { displayName($0) < displayName($1) }
    }

    /// `secondLanguage`: also listen for this language (e.g. "ar-SA") where the main one is unsure.
    static func transcribe(url: URL, language: String, secondLanguage: String = "", title: String,
                           progress: @escaping @Sendable (Phase) -> Void) async throws -> Transcript {
        let wanted = locale(for: language)
        progress(.preparing)
        var phrases: [TranscriptBuilder.Phrase]
        let used: Locale
        if WhisperModel.isEnabled {
            (phrases, used) = try await whisper(url: url, wanted: wanted, secondLanguage: secondLanguage, title: title, progress: progress)
        } else if usesModernEngine, #available(macOS 26.0, *) {
            // One pass over the audio's loudness serves both the split points and the second-language pass.
            let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            let wantsSecond = !secondLanguage.isEmpty
            let envelope = (wantsSecond || ModernEngine.pieces(for: duration) > 1) ? try? await AudioEnvelope.analyze(AVURLAsset(url: url)) : nil
            (phrases, used) = try await ModernEngine.run(url: url, locale: wanted, envelope: envelope, progress: progress)
            if wantsSecond, !Locale(identifier: secondLanguage).identifier.hasPrefix(used.language.languageCode?.identifier ?? "?") {
                progress(.secondLanguage(0))
                phrases = try await ForeignPass.run(url: url, phrases: phrases, locale: Locale(identifier: secondLanguage), envelope: envelope, progress: progress)
            }
        } else {
            (phrases, used) = try await LegacyEngine.run(url: url, locale: wanted, progress: progress)
        }
        try Task.checkCancellation()
        var segments = TranscriptBuilder.segments(from: phrases)
        let fixes = WordFixes.all()
        for i in segments.indices { segments[i].text = WordFixes.apply(fixes, to: segments[i].text) }
        if secondLanguage.lowercased().hasPrefix("ar") {
            for i in segments.indices where !TextScript.isRightToLeft(segments[i].text) {
                segments[i].text = ArabicPhrases.apply(segments[i].text)
            }
        }
        return Transcript(title: title, language: used.identifier(.bcp47), createdAt: Date(), segments: segments)
    }

    /// Whisper writes the text. With a second language, Apple's recognizer runs alongside (on the
    /// Neural Engine while Whisper uses the GPU) only to find where that language is spoken: its
    /// doubtful words mark the quotations, which are then written in their own script.
    private static func whisper(url: URL, wanted: Locale, secondLanguage: String, title: String,
                                progress: @escaping @Sendable (Phase) -> Void) async throws -> ([TranscriptBuilder.Phrase], Locale) {
        let envelope = try await AudioEnvelope.analyze(AVURLAsset(url: url))
        let language = wanted.language.languageCode?.identifier ?? "en"
        let second = secondLanguage.isEmpty ? nil : Locale(identifier: secondLanguage)
        let wantsSecond = second.map { !$0.identifier.hasPrefix(language) } ?? false
        var finder: Task<[TranscriptBuilder.Phrase]?, Never>?
        if wantsSecond, usesModernEngine, #available(macOS 26.0, *) {
            finder = Task(priority: .utility) { try? await ModernEngine.run(url: url, locale: wanted, envelope: envelope, progress: { _ in }).0 }
        }
        let prompt = WhisperEngine.prompt(title: title, vocabulary: WordFixes.all().map(\.meant), language: language)
        let words = try await withTaskCancellationHandler {
            try await WhisperEngine.run(url: url, language: language, prompt: prompt, envelope: envelope) { progress(.transcribing($0)) }
        } onCancel: { finder?.cancel() }
        var phrases = words
        if let finder, let second, #available(macOS 26.0, *) {
            progress(.secondLanguage(0))
            if let apple = await finder.value, !apple.isEmpty {
                phrases = try await ForeignPass.run(url: url, phrases: apple, locale: second, envelope: envelope, replacing: words, progress: progress)
            }
        }
        return (phrases, Locale(identifier: language))
    }
}

// MARK: - Audio

/// Reads every audio track of a file, mixed, as PCM in the requested format. Pull-based, so
/// hour-long files never sit in memory and the recognizer sets the pace.
final class AudioPCMReader: @unchecked Sendable {
    let format: AVAudioFormat
    let duration: Double
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private let lock = NSLock()
    private var _position = 0.0

    var position: Double { lock.withLock { _position } }
    var fraction: Double { duration > 0 ? min(1, position / duration) : 0 }

    init(url: URL, format: AVAudioFormat, timeRange: CMTimeRange? = nil) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw Transcriber.Failure.noAudio }
        if let timeRange { duration = timeRange.duration.seconds } else { duration = try await asset.load(.duration).seconds }
        self.format = format
        reader = try AVAssetReader(asset: asset)
        if let timeRange { reader.timeRange = timeRange }
        let isFloat = format.commonFormat == .pcmFormatFloat32
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: isFloat ? 32 : 16,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: !format.isInterleaved,
        ]
        output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Transcriber.Failure.noAudio }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Transcriber.Failure.noAudio }
    }

    func next() -> AVAudioPCMBuffer? {
        guard reader.status == .reading, let sb = output.copyNextSampleBuffer() else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return next() }
        buf.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: buf.mutableAudioBufferList)
        guard status == noErr else { return nil }
        lock.withLock { _position += Double(frames) / format.sampleRate }
        return buf
    }

    func cancel() { reader.cancelReading() }

    static func pcmFormat(_ commonFormat: AVAudioCommonFormat = .pcmFormatFloat32, rate: Double = 16_000) -> AVAudioFormat {
        AVAudioFormat(commonFormat: commonFormat, sampleRate: rate, channels: 1, interleaved: false)!
    }
}

/// Polls a value while work runs, so progress reaches the UI a few times a second.
private func reportWhile<T>(_ report: @escaping @Sendable () -> Void, every: Double = 0.25,
                            _ work: () async throws -> T) async rethrows -> T {
    let ticker = Task {
        while !Task.isCancelled {
            report()
            try? await Task.sleep(nanoseconds: UInt64(every * 1e9))
        }
    }
    defer { ticker.cancel() }
    return try await work()
}

// MARK: - macOS 26: SpeechAnalyzer

@available(macOS 26.0, *)
enum ModernEngine {
    struct Inputs: AsyncSequence, Sendable {
        typealias Element = AnalyzerInput
        let reader: AudioPCMReader
        struct AsyncIterator: AsyncIteratorProtocol {
            let reader: AudioPCMReader
            mutating func next() async -> AnalyzerInput? {
                guard !Task.isCancelled, let b = reader.next() else { return nil }
                return AnalyzerInput(buffer: b)
            }
        }
        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(reader: reader) }
    }

    /// How many recognizers to run at once for a file this long.
    static func pieces(for duration: Double, cores: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        guard duration > 240 else { return 1 }
        // All but two cores (the UI and the second-language pass stay responsive), at most 8:
        // macOS serves about 8 analyzers at once.
        return max(1, min(Int(duration / 180), cores - 2, 8))
    }

    /// Cut points at the quietest moment near each even split, so no word is cut in half.
    static func cuts(_ env: AudioEnvelope, pieces: Int) -> [Double] { env.quietCuts(pieces: pieces) }

    static func run(url: URL, locale wanted: Locale, envelope: AudioEnvelope? = nil,
                    progress: @escaping @Sendable (Transcriber.Phase) -> Void) async throws -> ([TranscriptBuilder.Phrase], Locale) {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw Transcriber.Failure.unsupportedLanguage(Transcriber.displayName(wanted))
        }
        let probe = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        // The language model is a one-time system download, shared with other apps.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            let p = request.progress
            try await reportWhile({ progress(.downloadingModel(p.fractionCompleted)) }) {
                try await request.downloadAndInstall()
            }
        }
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        // macOS runs at most ~8 analyzers at once; asking for more stalls the extras (seen with 10).
        let n = min(8, max(1, ProcessInfo.processInfo.environment["CR_PIECES"].flatMap(Int.init) ?? pieces(for: duration)))
        // Long files: several recognizers at once, each on its own stretch of the audio.
        var bounds = [0.0]
        if n > 1 {
            let env: AudioEnvelope
            if let envelope { env = envelope } else { env = try await AudioEnvelope.analyze(AVURLAsset(url: url)) }
            bounds += cuts(env, pieces: n)
        }
        bounds.append(duration)
        let ranges = zip(bounds, bounds.dropFirst()).map { CMTimeRange(start: CMTime(seconds: $0, preferredTimescale: 600), end: CMTime(seconds: $1, preferredTimescale: 600)) }

        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe]) ?? AudioPCMReader.pcmFormat()
        var readers: [AudioPCMReader] = []
        for r in ranges { readers.append(try await AudioPCMReader(url: url, format: format, timeRange: ranges.count > 1 ? r : nil)) }
        let all = readers
        let total = max(duration, 0.001)
        let started = Date()
        let phrases: [TranscriptBuilder.Phrase]
        do {
            phrases = try await withTaskCancellationHandler {
                try await reportWhile({ progress(.transcribing(min(1, all.reduce(0) { $0 + $1.position } / total))) }) {
                    // nil marks the watchdog finishing; arrays are recognizer results (possibly empty).
                    try await withThrowingTaskGroup(of: [TranscriptBuilder.Phrase]?.self) { group in
                        for (i, reader) in all.enumerated() {
                            let offset = ranges[i].start.seconds
                            group.addTask { try await transcribe(reader, locale: locale, format: format, offset: ranges.count > 1 ? offset : 0) }
                        }
                        // Watchdog: if no recognizer moves for 45 s, the system isn't serving them.
                        group.addTask {
                            var last = -1.0, still = Date()
                            while true {
                                try await Task.sleep(nanoseconds: 2_000_000_000)
                                let pos = all.reduce(0) { $0 + $1.position }
                                if pos != last { last = pos; still = Date() }
                                if Date().timeIntervalSince(still) > 45 { throw Stalled() }
                            }
                        }
                        var out: [TranscriptBuilder.Phrase] = []
                        var finished = 0
                        for try await part in group {
                            guard let part else { continue }
                            out += part
                            finished += 1
                            if finished == all.count { group.cancelAll(); break } // stops the watchdog
                        }
                        return out.sorted { $0.start < $1.start }
                    }
                }
            } onCancel: {
                all.forEach { $0.cancel() }
            }
        } catch is Stalled where n > 1 {
            all.forEach { $0.cancel() }
            NotesEngine.log("parallel transcription stalled; retrying with one recognizer")
            setenv("CR_PIECES", "1", 1)
            defer { unsetenv("CR_PIECES") }
            return try await run(url: url, locale: wanted, envelope: envelope, progress: progress)
        }
        try Task.checkCancellation()
        NotesEngine.log(String(format: "transcribed %.0f s of audio in %.1f s with %d recognizer%@", duration, Date().timeIntervalSince(started), all.count, all.count == 1 ? "" : "s"))
        progress(.transcribing(1))
        return (phrases, locale)
    }

    struct Stalled: Error {}

    /// One recognizer over one reader. Times come back relative to the reader's start.
    private static func transcribe(_ reader: AudioPCMReader, locale: Locale, format: AVAudioFormat, offset: Double) async throws -> [TranscriptBuilder.Phrase] {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.transcriptionConfidence, .audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .lingering))
        try await analyzer.prepareToAnalyze(in: format)
        let collector = Task { () -> [TranscriptBuilder.Phrase] in
            var out: [TranscriptBuilder.Phrase] = []
            for try await r in transcriber.results where r.isFinal { out += ForeignPass.words(of: r.text, range: r.range) }
            return out
        }
        let last = try await analyzer.analyzeSequence(Inputs(reader: reader))
        if Task.isCancelled {
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            throw CancellationError()
        }
        if let last { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
        var phrases = try await collector.value
        if offset != 0 { for i in phrases.indices { phrases[i].start += offset; phrases[i].end += offset } }
        return phrases
    }
}

// MARK: - Second language (e.g. Arabic quotations inside an English lecture)

/// The main recognizer either skips speech in another language or turns it into low-confidence
/// gibberish ("Yeah, aiyuha, aladdina…"). Those stretches are re-heard by a recognizer for the
/// second language, and kept only when it is confident and the text really is in that script.
@available(macOS 26.0, *)
enum ForeignPass {
    struct Stretch: Equatable {
        var start: Double
        var end: Double
        var mainConfidence: Double
        /// The recognized words this stretch replaces, if any.
        var words: ClosedRange<Int>?
    }

    static func confidence(_ text: AttributedString) -> Double {
        var sum = 0.0, n = 0
        for run in text.runs { if let c = run.transcriptionConfidence { sum += c; n += 1 } }
        return n == 0 ? 1 : sum / Double(n)
    }

    /// One phrase per recognized word, with its own time and confidence, so a foreign quotation
    /// can be found even in the middle of an English sentence.
    static func words(of text: AttributedString, range: CMTimeRange) -> [TranscriptBuilder.Phrase] {
        var out: [TranscriptBuilder.Phrase] = []
        for run in text.runs {
            let t = String(text[run.range].characters)
            guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let tr = run.audioTimeRange {
                out.append(.init(start: tr.start.seconds, end: tr.end.seconds, text: t, confidence: run.transcriptionConfidence ?? 1))
            } else if let last = out.last {
                out[out.count - 1].text += t // punctuation without its own timing
                _ = last
            } else {
                out.append(.init(start: range.start.seconds, end: range.end.seconds, text: t, confidence: run.transcriptionConfidence ?? 1))
            }
        }
        if out.isEmpty {
            out.append(.init(start: range.start.seconds, end: range.end.seconds, text: String(text.characters), confidence: confidence(text)))
        }
        return out
    }

    /// Runs of words the main recognizer was unsure of (at least two words, ~1 s), allowing one
    /// slightly better word inside and taking in a doubtful neighbour on each side; plus gaps
    /// where someone was clearly speaking but nothing was recognized.
    static func stretches(phrases w: [TranscriptBuilder.Phrase], voiced: (Double, Double) -> Double, duration: Double,
                          low: Double = 0.5, doubtful: Double = 0.7) -> [Stretch] {
        var raw: [Stretch] = []
        var i = 0
        while i < w.count {
            guard w[i].confidence < low else { i += 1; continue }
            var j = i, bridged = false
            while j + 1 < w.count {
                if w[j + 1].confidence < low { j += 1; continue }
                if !bridged, w[j + 1].confidence < doubtful, j + 2 < w.count, w[j + 2].confidence < low { bridged = true; j += 1; continue }
                break
            }
            var a = i, b = j
            if a > 0, w[a - 1].confidence < doubtful { a -= 1 }
            if b + 1 < w.count, w[b + 1].confidence < doubtful { b += 1 }
            if j > i, w[b].end - w[a].start >= 0.8 {
                let mean = w[i...j].map(\.confidence).reduce(0, +) / Double(j - i + 1)
                // A neighbouring "word" lasting seconds has swallowed part of the quotation
                // (e.g. "Actions" spanning 2.2 s right after a hadith): take in its extra time.
                var start = w[a].start, end = w[b].end
                if b + 1 < w.count, w[b + 1].end - w[b + 1].start > 1.0 { end = max(end, w[b + 1].end - 0.6) }
                if a > 0, w[a - 1].end - w[a - 1].start > 1.0 { start = min(start, w[a - 1].start + 0.6) }
                raw.append(Stretch(start: start, end: end, mainConfidence: mean, words: a...b))
            }
            i = j + 1
        }
        var cursor = 0.0
        for p in w {
            if p.start - cursor >= 1.0, voiced(cursor, p.start) >= 0.4 {
                raw.append(Stretch(start: cursor, end: p.start, mainConfidence: 0, words: nil))
            }
            cursor = max(cursor, p.end)
        }
        if duration - cursor >= 1.0, voiced(cursor, duration) >= 0.4 {
            raw.append(Stretch(start: cursor, end: duration, mainConfidence: 0, words: nil))
        }
        // Merge touching stretches.
        var out: [Stretch] = []
        for s in raw.sorted(by: { $0.start < $1.start }) {
            if var last = out.last, s.start - last.end <= 0.5, s.end - last.start <= 40 {
                last.end = max(last.end, s.end)
                last.mainConfidence = min(last.mainConfidence, s.mainConfidence)
                switch (last.words, s.words) {
                case let (x?, y?): last.words = min(x.lowerBound, y.lowerBound)...max(x.upperBound, y.upperBound)
                case (nil, let y?): last.words = y
                default: break
                }
                out[out.count - 1] = last
            } else {
                out.append(s)
            }
        }
        return out
    }

    static func accept(text: String, confidence: Double, mainConfidence: Double, locale: Locale) -> Bool {
        let t = TextScript.clean(text)
        // Real Arabic speech scores 0.3–0.9 with this recognizer; English heard as Arabic scores below 0.2.
        guard t.count >= 2, confidence >= 0.25, confidence >= mainConfidence - 0.1 else { return false }
        if ["ar", "fa", "ur"].contains(locale.language.languageCode?.identifier ?? "") {
            return TextScript.arabicRatio(t) >= 0.7
        }
        return true
    }

    /// `replacing`: the words to edit when they come from another recognizer (Whisper) than the
    /// `phrases` used to find the stretches.
    static func run(url: URL, phrases: [TranscriptBuilder.Phrase], locale wanted: Locale, envelope: AudioEnvelope? = nil,
                    replacing target: [TranscriptBuilder.Phrase]? = nil,
                    progress: @escaping @Sendable (Transcriber.Phase) -> Void) async throws -> [TranscriptBuilder.Phrase] {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw Transcriber.Failure.unsupportedLanguage(Transcriber.displayName(wanted))
        }
        let probe = DictationTranscriber(locale: locale, preset: .timeIndexedLongDictation)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            let p = request.progress
            try await reportWhile({ progress(.downloadingModel(p.fractionCompleted)) }) { try await request.downloadAndInstall() }
        }
        let env: AudioEnvelope
        if let envelope { env = envelope } else { env = try await AudioEnvelope.analyze(AVURLAsset(url: url)) }
        let threshold = env.suggestedThreshold
        let voiced: (Double, Double) -> Double = { a, b in
            let i = max(0, Int(a / env.windowSeconds)), j = min(env.levels.count, Int(b / env.windowSeconds))
            guard j > i else { return 0 }
            return Double(env.levels[i..<j].filter { $0 >= threshold }.count) / Double(j - i)
        }
        let found = stretches(phrases: phrases, voiced: voiced, duration: env.duration)
        guard !found.isEmpty else { return target ?? phrases }

        // Stretches are independent: recognize several at once.
        let width = max(1, min(6, ProcessInfo.processInfo.activeProcessorCount / 2))
        var heardAll = [Int: (String, Double, ClosedRange<Double>)]()
        var done = 0
        try await withThrowingTaskGroup(of: (Int, (String, Double, ClosedRange<Double>)?).self) { group in
            var next = 0
            func add() {
                guard next < found.count else { return }
                let i = next, s = found[i]
                next += 1
                let padded = Stretch(start: max(0, s.start - 0.2), end: min(env.duration, s.end + 0.2), mainConfidence: s.mainConfidence, words: s.words)
                group.addTask { (i, try await recognize(url: url, range: padded, locale: locale)) }
            }
            for _ in 0..<width { add() }
            for try await (i, heard) in group {
                if let heard { heardAll[i] = heard }
                done += 1
                progress(.secondLanguage(Double(done) / Double(found.count)))
                add()
            }
        }
        var removed = IndexSet(), removedTarget = IndexSet()
        var added: [TranscriptBuilder.Phrase] = []
        for (n, s) in found.enumerated() {
            let heard = heardAll[n]
            var ok = heard.map { accept(text: $0.0, confidence: $0.1, mainConfidence: s.mainConfidence, locale: locale) } ?? false
            var covered: [Int] = []
            if let target, let (text, _, span) = heard {
                let window = span.lowerBound - 0.15...span.upperBound + 0.15
                covered = target.indices.filter { window.contains((target[$0].start + target[$0].end) / 2) }
                // Whisper understood English here: the second recognizer heard English as Arabic.
                // A stray Latin word in the "Arabic" means it was guessing, and Whisper's text is better.
                if ok, EnglishWords.hasLatinWord(text) { ok = false }
                if ok, await EnglishWords.heardEnglish(covered.map { target[$0] }, over: span.upperBound - span.lowerBound) { ok = false }
                // Whisper's own transliteration of the quotation can sit just outside it ("al-wadi wa").
                if ok, let first = covered.first, let last = covered.last {
                    var k = first - 1
                    while k >= 0, window.lowerBound - target[k].end < 1.5, EnglishWords.looksTransliterated(target[k].text) { covered.insert(k, at: 0); k -= 1 }
                    k = last + 1
                    while k < target.count, target[k].start - window.upperBound < 1.5, EnglishWords.looksTransliterated(target[k].text) { covered.append(k); k += 1 }
                }
            }
            NotesEngine.log(String(format: "second language %.1f–%.1f main=%.2f → %@ %@", s.start, s.end, s.mainConfidence,
                                   heard.map { String(format: "%.2f «%@»", $0.1, $0.0) } ?? "nothing", ok ? "KEPT" : "dropped"))
            guard ok, let (text, conf, span) = heard else { continue }
            // The quotation replaces the words the main recognizer made of that same time; words
            // outside what the second recognizer actually heard are kept. A short phrase stays
            // inside the sentence; a longer quotation gets its own line.
            if target != nil {
                covered.forEach { removedTarget.insert($0) }
            } else if let r = s.words {
                for k in r where (span.lowerBound - 0.15...span.upperBound + 0.15).contains((phrases[k].start + phrases[k].end) / 2) { removed.insert(k) }
            }
            let long = s.end - s.start >= 2.5 || text.split(separator: " ").count > 4
            // Against Whisper's word times, place it where the Arabic was actually heard, so a
            // one-word quotation lands between the right English words.
            let at = target == nil ? s.start...s.end : max(s.start, span.lowerBound)...max(max(s.start, span.lowerBound), min(s.end, span.upperBound))
            added.append(.init(start: at.lowerBound, end: at.upperBound, text: text, confidence: conf, isForeign: long))
        }
        progress(.secondLanguage(1))
        let kept = target.map { t in t.enumerated().filter { !removedTarget.contains($0.offset) }.map(\.element) }
            ?? phrases.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
        return (kept + added).sorted { $0.start < $1.start }
    }

    /// The text, its confidence, and the stretch of time (absolute) it actually covers.
    private static func recognize(url: URL, range s: Stretch, locale: Locale) async throws -> (String, Double, ClosedRange<Double>)? {
        let module = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                          reportingOptions: [], attributeOptions: [.transcriptionConfidence, .audioTimeRange])
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) ?? AudioPCMReader.pcmFormat()
        let range = CMTimeRange(start: CMTime(seconds: s.start, preferredTimescale: 600), end: CMTime(seconds: s.end, preferredTimescale: 600))
        let reader = try await AudioPCMReader(url: url, format: format, timeRange: range)
        let analyzer = SpeechAnalyzer(modules: [module])
        let collector = Task { () -> [(String, Double, CMTimeRange)] in
            var out: [(String, Double, CMTimeRange)] = []
            for try await r in module.results where r.isFinal {
                // The result's own range spans the whole input; its words' ranges say where speech really was.
                let spans = r.text.runs.compactMap { run -> CMTimeRange? in
                    String(r.text[run.range].characters).trimmingCharacters(in: .whitespaces).isEmpty ? nil : run.audioTimeRange
                }
                let range = spans.isEmpty ? r.range : CMTimeRange(start: spans.map(\.start).min()!, end: spans.map(\.end).max()!)
                out.append((String(r.text.characters), confidence(r.text), range))
            }
            return out
        }
        let last = try await analyzer.analyzeSequence(ModernEngine.Inputs(reader: reader))
        if let last { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
        let parts = try await collector.value.filter { !TextScript.clean($0.0).isEmpty }
        guard !parts.isEmpty else { return nil }
        let text = parts.map { TextScript.clean($0.0) }.joined(separator: " ")
        let conf = parts.map(\.1).reduce(0, +) / Double(parts.count)
        let from = s.start + (parts.map { $0.2.start.seconds }.min() ?? 0)
        let to = s.start + (parts.map { $0.2.end.seconds }.max() ?? (s.end - s.start))
        return (text, conf, from...max(from, to))
    }
}

// MARK: - macOS 15: SFSpeechRecognizer (on-device only)

private enum LegacyEngine {
    static let chunkTarget = 50.0, chunkMin = 38.0, chunkMax = 58.0

    static func run(url: URL, locale wanted: Locale,
                    progress: @escaping @Sendable (Transcriber.Phase) -> Void) async throws -> ([TranscriptBuilder.Phrase], Locale) {
        let status: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard status == .authorized else { throw Transcriber.Failure.notAuthorized }
        guard let recognizer = SFSpeechRecognizer(locale: wanted) else {
            throw Transcriber.Failure.unsupportedLanguage(Transcriber.displayName(wanted))
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw Transcriber.Failure.onDeviceUnavailable(Transcriber.displayName(wanted))
        }
        recognizer.defaultTaskHint = .dictation

        let format = AudioPCMReader.pcmFormat()
        let rate = format.sampleRate
        let reader = try await AudioPCMReader(url: url, format: format)
        var phrases: [TranscriptBuilder.Phrase] = []
        var pending: [Float] = []
        var offset = 0.0

        func flush(_ count: Int) async throws {
            let slice = Array(pending.prefix(count))
            pending.removeFirst(min(count, pending.count))
            phrases += try await recognize(slice, rate: rate, offset: offset, recognizer: recognizer, format: format)
            offset += Double(slice.count) / rate
            progress(.transcribing(reader.fraction))
        }

        while let buf = reader.next() {
            try Task.checkCancellation()
            if let ch = buf.floatChannelData { pending.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength))) }
            if Double(pending.count) / rate >= chunkMax {
                try await flush(quietestCut(pending, rate: rate))
            }
        }
        while !pending.isEmpty { try await flush(pending.count) }
        progress(.transcribing(1))
        return (phrases, recognizer.locale)
    }

    /// Cut at the quietest 100 ms between `chunkMin` and `chunkMax`, so words aren't split.
    static func quietestCut(_ s: [Float], rate: Double) -> Int {
        let win = Int(rate / 10)
        let lo = Int(chunkMin * rate), hi = min(s.count - win, Int(chunkMax * rate))
        guard hi > lo else { return min(s.count, Int(chunkTarget * rate)) }
        var best = lo, bestE = Float.greatestFiniteMagnitude
        var i = lo
        while i < hi {
            var e: Float = 0
            for j in i..<(i + win) { e += s[j] * s[j] }
            if e < bestE { bestE = e; best = i + win / 2 }
            i += win / 2
        }
        return best
    }

    static func recognize(_ samples: [Float], rate: Double, offset: Double, recognizer: SFSpeechRecognizer,
                          format: AVAudioFormat) async throws -> [TranscriptBuilder.Phrase] {
        guard samples.count > Int(rate / 2), let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return [] }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count) }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.append(buf)
        request.endAudio()

        final class Once: @unchecked Sendable { var done = false; var task: SFSpeechRecognitionTask? }
        let once = Once()
        let result: SFSpeechRecognitionResult? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                once.task = recognizer.recognitionTask(with: request) { result, error in
                    guard !once.done else { return }
                    if let result, result.isFinal { once.done = true; c.resume(returning: result); return }
                    if let error {
                        once.done = true
                        // "No speech detected" is not a failure: the chunk was silent.
                        let ns = error as NSError
                        if ns.domain == "kAFAssistantErrorDomain" && [1110, 1101].contains(ns.code) { c.resume(returning: nil) }
                        else { c.resume(throwing: error) }
                    }
                }
            }
        } onCancel: { once.task?.cancel() }

        guard let result else { return [] }
        return result.bestTranscription.segments.map {
            .init(start: offset + $0.timestamp, end: offset + $0.timestamp + $0.duration, text: $0.substring)
        }
    }
}

// MARK: - Queue

/// Runs transcriptions one at a time and tells the UI how far along each one is.
@MainActor @Observable
final class TranscriptionCenter {
    enum Status: Equatable {
        case queued
        case working(Transcriber.Phase)
        case failed(String)

        var label: String {
            switch self {
            case .queued: return "Waiting to transcribe…"
            case .working(.preparing): return "Preparing…"
            case .working(.downloadingModel(let p)): return "Downloading the speech model… \(Int(p * 100))%"
            case .working(.transcribing(let p)): return "Transcribing… \(Int(p * 100))%"
            case .working(.secondLanguage(let p)): return "Listening for quotations in the second language… \(Int(p * 100))%"
            case .failed(let m): return m
            }
        }
        var fraction: Double? {
            switch self {
            case .working(.downloadingModel(let p)), .working(.transcribing(let p)), .working(.secondLanguage(let p)): return p
            default: return nil
            }
        }
        var isActive: Bool { if case .failed = self { return false }; return true }
    }

    private(set) var status: [URL: Status] = [:]
    /// Bumped whenever a transcript is written, so views reload.
    private(set) var revision = 0

    @ObservationIgnored var language: () -> String = { "" }
    @ObservationIgnored var secondLanguage: () -> String = { "" }
    /// Called after a transcript is saved (used to start class notes).
    @ObservationIgnored var onTranscribed: ((URL) -> Void)?
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var current: (url: URL, task: Task<Void, Never>)?
    @ObservationIgnored private var cache: [URL: (stamp: Date, transcript: Transcript)] = [:]
    @ObservationIgnored private var lastTick = Date.distantPast

    var activeCount: Int { status.values.filter(\.isActive).count }

    func transcribe(_ url: URL) {
        if let s = status[url], s.isActive { return }
        status[url] = .queued
        queue.append(url)
        pump()
    }

    func cancel(_ url: URL) {
        if current?.url == url { current?.task.cancel() }
        queue.removeAll { $0 == url }
        status[url] = nil
    }

    private func pump() {
        guard current == nil, !queue.isEmpty else { return }
        let url = queue.removeFirst()
        let language = language(), second = secondLanguage()
        status[url] = .working(.preparing)
        let task = Task { [weak self] in
            do {
                let t = try await Transcriber.transcribe(url: url, language: language, secondLanguage: second,
                                                        title: url.deletingPathExtension().lastPathComponent) { phase in
                    Task { @MainActor in
                        guard let self, self.status[url]?.isActive == true else { return }
                        if case .transcribing(let p) = phase, p < 1, Date().timeIntervalSince(self.lastTick) < 0.2 { return }
                        self.lastTick = Date()
                        self.status[url] = .working(phase)
                    }
                }
                guard let self else { return }
                if FileManager.default.fileExists(atPath: url.path) {
                    try TranscriptFile.save(t, for: url)
                }
                self.status[url] = nil
                self.cache[url] = nil
                self.revision += 1
                self.onTranscribed?(url)
            } catch is CancellationError {
                self?.status[url] = nil
            } catch {
                self?.status[url] = .failed(error.localizedDescription)
            }
            self?.current = nil
            self?.pump()
        }
        current = (url, task)
    }

    /// Cached by modification date, so edits to the text file show up.
    func transcript(for url: URL) -> Transcript? {
        let file = TranscriptFile.url(for: url)
        guard let mod = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            cache[url] = nil
            return nil
        }
        if let c = cache[url], c.stamp == mod { return c.transcript }
        guard let t = TranscriptFile.load(for: url) else { return nil }
        cache[url] = (mod, t)
        return t
    }

    /// For library search: the sentence that matches, if the transcript mentions `query`.
    func match(_ query: String, in url: URL) -> String? {
        guard let t = transcript(for: url) else { return nil }
        return t.segments.first { $0.text.localizedCaseInsensitiveContains(query) }?.text
    }

    /// After the transcript file was edited (e.g. word fixes): views reload it.
    func reload(_ url: URL) {
        cache[url] = nil
        revision += 1
    }

    func forget(_ url: URL) {
        cache[url] = nil
        cancel(url)
    }
}
