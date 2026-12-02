import Foundation
@preconcurrency import AVFoundation
import AppKit
import CryptoKit
import whisper

/// OpenAI's Whisper (large-v3-turbo) running on this Mac's GPU through whisper.cpp.
///
/// Apple's recognizers hear one language at a time and turn unfamiliar terms into English words
/// ("much the head" for mujtahid, "clios" for qiyās). Whisper was trained on speech in ~100
/// languages, so a lecture that mixes English with Arabic terms comes out right. It's an optional
/// one-time download; without it, transcripts use Apple's recognizer as before.
enum WhisperModel {
    static let name = "Whisper large-v3-turbo"
    static let fileName = "ggml-large-v3-turbo-q5_0.bin"
    static let remote = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
    /// Published by Hugging Face for this file; a download that doesn't match is thrown away.
    static let sha256 = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
    static let bytes: Int64 = 574_041_195

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClassRecorder/Models", isDirectory: true)
    }
    static var url: URL { directory.appendingPathComponent(fileName) }

    static var isInstalled: Bool {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value == bytes
    }

    /// Installed, and not switched off in Settings (`whisperDisabled`).
    static var isEnabled: Bool { isInstalled && !UserDefaults.standard.bool(forKey: "whisperDisabled") }

    enum Failure: LocalizedError {
        case damaged, http(Int), unavailable
        var errorDescription: String? {
            switch self {
            case .damaged: return "The Whisper download was damaged. Please try again."
            case .http(let code): return "The Whisper model couldn't be downloaded (error \(code)). Please try again later."
            case .unavailable: return "The Whisper model couldn't be loaded. Remove it in Settings and download it again."
            }
        }
    }

    /// Downloads, checks the SHA-256, then moves the model into place. Safe to cancel.
    static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        if isInstalled { progress(1); return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let part = try await download(progress)
        defer { try? FileManager.default.removeItem(at: part) }
        try Task.checkCancellation()
        guard try hash(part) == sha256 else { throw Failure.damaged }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: part, to: url)
        progress(1)
    }

    static func remove() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    static func hash(_ file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var sha = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { sha.update(data: chunk) }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class Box: @unchecked Sendable {
        var task: URLSessionDownloadTask?
        var observation: NSKeyValueObservation?
    }

    private static func download(_ progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let box = Box()
        let part = directory.appendingPathComponent(fileName + ".part")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<URL, Error>) in
                let task = URLSession.shared.downloadTask(with: remote) { tmp, response, error in
                    box.observation = nil
                    if let error { done.resume(throwing: error); return }
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard let tmp, code == 200 else { done.resume(throwing: Failure.http(code)); return }
                    // The system deletes `tmp` as soon as this handler returns.
                    do {
                        try? FileManager.default.removeItem(at: part)
                        try FileManager.default.moveItem(at: tmp, to: part)
                        done.resume(returning: part)
                    } catch { done.resume(throwing: error) }
                }
                box.task = task
                box.observation = task.progress.observe(\.fractionCompleted) { p, _ in progress(min(0.99, p.fractionCompleted)) }
                task.resume()
            }
        } onCancel: {
            box.task?.cancel()
        }
    }
}

enum WhisperEngine {
    /// One piece of a word as Whisper produced it. Text stays as bytes: an Arabic letter can be
    /// split across two tokens, so it's decoded only once the whole word is together.
    struct Token: Equatable {
        var bytes: [UInt8]
        var start: Double
        var end: Double
        var p: Double
    }

    struct Segment: Equatable {
        var start: Double
        var end: Double
        var noSpeech: Double
        var tokens: [Token]
        var text: String { String(decoding: tokens.flatMap(\.bytes), as: UTF8.self).trimmingCharacters(in: .whitespaces) }
    }

    /// Lines Whisper is known to invent over silence or music (subtitle credits it saw in training).
    static let inventions = ["thank you.", "thank you", "thanks for watching!", "thanks for watching.", "thank you for watching.",
                             "please subscribe.", "subtitles by the amara.org community", "you", "bye.", ".",
                             "ترجمة نانسي قنقر", "اشتركوا في القناة", "شكرا لكم على المشاهدة", "شكرا للمشاهدة"]

    /// Drops what Whisper made up: lines over near-silence, its stock subtitle credits where the
    /// audio is quiet, and a line repeated over and over (a decoding loop).
    static func keep(_ segments: [Segment], voiced: (Double, Double) -> Double) -> [Segment] {
        var out: [Segment] = []
        var repeats = 0
        for s in segments {
            let text = s.text
            let key = text.lowercased().filter { $0.isLetter || $0.isNumber }
            guard !key.isEmpty, !(text.hasPrefix("[") && text.hasSuffix("]")), !(text.hasPrefix("(") && text.hasSuffix(")")) else { continue }
            let v = voiced(s.start, max(s.end, s.start + 0.5))
            if v < 0.08 { continue }
            if inventions.contains(text.lowercased()), v < 0.35 || s.noSpeech > 0.5 { continue }
            if let last = out.last, last.text.lowercased().filter({ $0.isLetter || $0.isNumber }) == key {
                repeats += 1
                if repeats >= 2 { continue }
            } else {
                repeats = 0
            }
            out.append(s)
        }
        return out
    }

    /// Joins tokens into words (a token that starts with a space starts a word), each with its
    /// time and the mean token probability as its confidence.
    static func words(_ segments: [Segment], offset: Double) -> [TranscriptBuilder.Phrase] {
        var out: [TranscriptBuilder.Phrase] = []
        for s in segments {
            var bytes: [UInt8] = [], start = 0.0, end = 0.0, probs: [Double] = []
            func flush() {
                let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    let a = (start.clamped(s.start, s.end)) + offset
                    let b = max(a, end.clamped(s.start, s.end) + offset)
                    out.append(.init(start: a, end: b, text: text, confidence: probs.reduce(0, +) / Double(max(1, probs.count))))
                }
                bytes = []; probs = []
            }
            for t in s.tokens {
                if t.bytes.first == 0x20, !bytes.isEmpty { flush() }
                if bytes.isEmpty { start = t.start }
                bytes += t.bytes
                end = max(end, t.end)
                probs.append(t.p)
            }
            flush()
        }
        return out
    }

    /// The prompt Whisper continues from: the class's name and the user's own spellings steer its
    /// vocabulary, and a normal punctuated sentence keeps its output punctuated.
    static func prompt(title: String, vocabulary: [String], language: String) -> String {
        var parts: [String] = []
        let name = title.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        if !name.isEmpty, !name.hasPrefix("Recording ") { parts.append(name + ".") }
        var seen = Set<String>()
        let words = vocabulary.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }.prefix(40)
        if !words.isEmpty { parts.append(words.joined(separator: ", ") + ".") }
        if language.hasPrefix("en") { parts.append("Okay, so let's begin today's class.") }
        return parts.joined(separator: " ")
    }

    /// Whole file → words. Long files go in ~10-minute pieces cut at quiet moments, so only one
    /// piece of audio is in memory at a time.
    static func run(url: URL, language: String, prompt: String, envelope: AudioEnvelope,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> [TranscriptBuilder.Phrase] {
        guard WhisperModel.isInstalled else { throw WhisperModel.Failure.unavailable }
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        guard duration > 0 else { throw Transcriber.Failure.noAudio }
        let pieces = max(1, Int((duration / 600).rounded(.up)))
        let bounds = [0.0] + envelope.quietCuts(pieces: pieces) + [duration]
        let started = Date()
        let context = try await Task.detached(priority: .userInitiated) { try WhisperContext(model: WhisperModel.url) }.value
        let voiced = envelope.voicedShare
        var out: [TranscriptBuilder.Phrase] = []
        for (a, b) in zip(bounds, bounds.dropFirst()) where b - a > 0.05 {
            try Task.checkCancellation()
            let samples = try await samples(url: url, from: a, to: b)
            let segments = try await context.transcribe(samples, language: language, prompt: prompt) { p in
                progress(min(1, (a + p * (b - a)) / duration))
            }
            out += words(keep(segments, voiced: { voiced($0 + a, $1 + a) }), offset: a)
        }
        progress(1)
        NotesEngine.log(String(format: "whisper: %.0f s of audio in %.1f s (%d piece%@)", duration, Date().timeIntervalSince(started), pieces, pieces == 1 ? "" : "s"))
        return out
    }

    static func samples(url: URL, from a: Double, to b: Double) async throws -> [Float] {
        let range = CMTimeRange(start: CMTime(seconds: a, preferredTimescale: 600), end: CMTime(seconds: b, preferredTimescale: 600))
        let reader = try await AudioPCMReader(url: url, format: AudioPCMReader.pcmFormat(.pcmFormatFloat32, rate: 16_000), timeRange: range)
        var out: [Float] = []
        out.reserveCapacity(Int((b - a) * 16_000) + 16_000)
        while let buf = reader.next() {
            guard let ch = buf.floatChannelData else { continue }
            out.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
        }
        return out
    }
}

/// One loaded model. Freed (with its ~1 GB) when the transcription ends.
final class WhisperContext: @unchecked Sendable {
    private let ctx: OpaquePointer
    private static let quiet: Void = { whisper_log_set({ _, _, _ in }, nil) }()

    init(model: URL) throws {
        _ = Self.quiet
        var params = whisper_context_default_params()
        params.use_gpu = true
        params.flash_attn = true
        guard let ctx = whisper_init_from_file_with_params(model.path, params) else { throw WhisperModel.Failure.unavailable }
        self.ctx = ctx
    }

    deinit { whisper_free(ctx) }

    private final class Hooks: @unchecked Sendable {
        let progress: (Double) -> Void
        var cancelled = false
        init(progress: @escaping (Double) -> Void) { self.progress = progress }
    }

    /// Runs on its own thread (whisper.cpp blocks for the whole piece); cancelling the task stops it.
    func transcribe(_ samples: [Float], language: String, prompt: String,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> [WhisperEngine.Segment] {
        let hooks = Hooks(progress: progress)
        let result: [WhisperEngine.Segment]? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                Thread.detachNewThread { [self] in
                    done.resume(returning: self.run(samples, language: language, prompt: prompt, hooks: hooks))
                }
            }
        } onCancel: {
            hooks.cancelled = true
        }
        try Task.checkCancellation()
        guard let result else { throw WhisperModel.Failure.unavailable }
        return result
    }

    private func run(_ samples: [Float], language: String, prompt: String, hooks: Hooks) -> [WhisperEngine.Segment]? {
        var p = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
        p.beam_search.beam_size = 5
        p.greedy.best_of = 5
        p.n_threads = Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        p.translate = false
        // Each 30 s window starts fresh (no loops feeding on earlier text) but keeps the prompt.
        p.no_context = true
        p.carry_initial_prompt = true
        p.token_timestamps = true
        p.suppress_nst = true
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        p.print_special = false
        let user = Unmanaged.passUnretained(hooks).toOpaque()
        p.progress_callback = { _, _, percent, user in
            guard let user else { return }
            Unmanaged<Hooks>.fromOpaque(user).takeUnretainedValue().progress(Double(percent) / 100)
        }
        p.progress_callback_user_data = user
        p.abort_callback = { user in
            guard let user else { return false }
            return Unmanaged<Hooks>.fromOpaque(user).takeUnretainedValue().cancelled
        }
        p.abort_callback_user_data = user
        p.encoder_begin_callback = { _, _, user in
            guard let user else { return true }
            return !Unmanaged<Hooks>.fromOpaque(user).takeUnretainedValue().cancelled
        }
        p.encoder_begin_callback_user_data = user

        let status: Int32 = language.withCString { lang in
            prompt.withCString { text in
                p.language = lang
                p.initial_prompt = prompt.isEmpty ? nil : text
                return samples.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
            }
        }
        guard status == 0, !hooks.cancelled else { return hooks.cancelled ? [] : nil }
        let eot = whisper_token_eot(ctx)
        var out: [WhisperEngine.Segment] = []
        for i in 0..<whisper_full_n_segments(ctx) {
            var tokens: [WhisperEngine.Token] = []
            for j in 0..<whisper_full_n_tokens(ctx, i) {
                let d = whisper_full_get_token_data(ctx, i, j)
                guard d.id < eot, let c = whisper_full_get_token_text(ctx, i, j) else { continue }
                let bytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(c).assumingMemoryBound(to: UInt8.self), count: strlen(c)))
                tokens.append(.init(bytes: bytes, start: Double(d.t0) / 100, end: Double(d.t1) / 100, p: Double(d.p)))
            }
            out.append(.init(start: Double(whisper_full_get_segment_t0(ctx, i)) / 100, end: Double(whisper_full_get_segment_t1(ctx, i)) / 100,
                             noSpeech: Double(whisper_full_get_segment_no_speech_prob(ctx, i)), tokens: tokens))
        }
        return out
    }
}

/// Is a word English? Used to tell a real quotation from English the second-language recognizer
/// misheard as Arabic ("you'll find Ibn Abidin" written as "يو فايند ابن عابدين").
enum EnglishWords {
    /// Arabic words that also happen to be English spellings, or that show up transliterated.
    static let arabic: Set<String> = ["al", "wa", "ala", "fi", "min", "bi", "ibn", "bin", "abu", "la", "ma", "an", "inna", "qala", "ya", "li",
                                      "wal", "fil", "bil", "lil", "huwa", "hiya", "allah", "bismillah", "rahman", "rahim", "subhanahu", "taala",
                                      "alayhi", "salam", "sallallahu", "wasallam", "rasul", "nabi", "quran", "sunnah", "hadith", "fiqh"]

    @MainActor static func isEnglish(_ word: String) -> Bool {
        let w = word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard w.count >= 2, w.unicodeScalars.allSatisfy({ $0.isASCII }), !w.contains("-"), !arabic.contains(w) else { return false }
        let miss = NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        return miss.location == NSNotFound
    }

    /// Whisper heard English through much of this time: at least two English words it was sure
    /// of, filling a third of it. Words lasting seconds don't count — that is Whisper skipping
    /// speech it didn't understand (a 20 s reading came back as "Yeah. Yeah. Okay,").
    @MainActor static func heardEnglish(_ words: [TranscriptBuilder.Phrase], over seconds: Double) -> Bool {
        let english = words.filter { $0.end - $0.start <= 1.2 && $0.confidence >= 0.4 && isEnglish($0.text) }
        let time = english.reduce(0) { $0 + max(0.25, $1.end - $1.start) }
        return english.count >= 2 && time >= 0.33 * max(seconds, 0.5)
    }

    /// Arabic written in Latin letters: "al-wajib", "wa", "ar-Rahman".
    static func looksTransliterated(_ word: String) -> Bool {
        let w = word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !w.isEmpty, w.unicodeScalars.allSatisfy({ $0.isASCII }) else { return false }
        if arabic.contains(w) { return true }
        return ["al-", "ar-", "as-", "an-", "at-", "ad-", "ash-", "az-", "adh-", "wa-", "bi-", "li-", "fi-"].contains { w.hasPrefix($0) }
    }

    /// Latin words inside text that should be all Arabic: the recognizer was guessing.
    static func hasLatinWord(_ text: String) -> Bool {
        text.split(separator: " ").contains { w in w.contains { $0.isASCII && $0.isLetter } }
    }
}

extension AudioEnvelope {
    /// Share of 20 ms windows between two times that are louder than the recording's speech threshold.
    var voicedShare: (Double, Double) -> Double {
        let threshold = suggestedThreshold, w = windowSeconds, levels = self.levels
        return { a, b in
            let i = max(0, Int(a / w)), j = min(levels.count, Int(b / w))
            guard j > i else { return levels.isEmpty ? 1 : 0 }
            var n = 0
            for k in i..<j where levels[k] >= threshold { n += 1 }
            return Double(n) / Double(j - i)
        }
    }

    /// Cut points at the quietest moment near each even split, so no word is cut in half.
    func quietCuts(pieces: Int) -> [Double] {
        guard pieces > 1, !levels.isEmpty else { return [] }
        let w = windowSeconds, span = Int(20 / w), win = max(1, Int(0.3 / w))
        return (1..<pieces).map { k in
            let target = Int(duration * Double(k) / Double(pieces) / w)
            let lo = max(0, target - span), hi = min(levels.count - win, target + span)
            var best = target, bestE = Float.greatestFiniteMagnitude
            var i = lo
            while i < hi {
                let e = levels[i..<(i + win)].reduce(0, +)
                if e < bestE { bestE = e; best = i + win / 2 }
                i += max(1, win / 3)
            }
            return Double(best) * w
        }
    }
}
