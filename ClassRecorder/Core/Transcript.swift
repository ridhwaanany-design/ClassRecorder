import Foundation

/// One line of a transcript: a sentence or a few, starting at `start` seconds.
struct TranscriptSegment: Equatable, Codable, Identifiable {
    var start: Double
    var end: Double
    var text: String
    var id: Double { start }
}

/// A recording's transcript. Saved next to the recording as plain text with timestamps:
///
///     # Biology — Week 4
///     # Transcribed on this Mac by ClassRecorder · Language: en-US · 2 Dec 2026 at 9:41
///
///     [00:00:03] Okay, let's get started.
///     [00:00:09] Today is photosynthesis.
///
/// The file is readable by people, searchable by Spotlight, and parsed back for click-to-seek.
struct Transcript: Equatable {
    var title: String
    var language: String
    var createdAt: Date
    var segments: [TranscriptSegment]

    var text: String { segments.map(\.text).joined(separator: " ") }
    var wordCount: Int { segments.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count } }
    var isEmpty: Bool { segments.isEmpty }

    /// The segment playing at `time`, if any.
    func segmentIndex(at time: Double) -> Int? {
        guard !segments.isEmpty else { return nil }
        var lo = 0, hi = segments.count - 1, found: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if segments[mid].start <= time { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard let i = found, time < segments[i].end + 1.0 else { return nil }
        return i
    }
}

enum TranscriptFile {
    static let suffix = ".transcript.txt"

    /// `Biology.mov` → `Biology.mov.transcript.txt` in the same folder. The extension is kept so
    /// `class.mov` and `class.mp4` never share (and overwrite) one transcript.
    static func url(for media: URL) -> URL {
        media.appendingPathExtension("transcript").appendingPathExtension("txt")
    }

    /// Exact timings (fractions of a second, end times), hidden next to the readable text.
    static func timingURL(for media: URL) -> URL {
        media.deletingLastPathComponent().appendingPathComponent(".classrecorder", isDirectory: true)
            .appendingPathComponent(media.lastPathComponent + ".transcript.json")
    }

    static func exists(for media: URL) -> Bool { FileManager.default.fileExists(atPath: url(for: media).path) }

    private struct Timing: Codable { var textHash: UInt64; var segments: [TranscriptSegment] }

    /// FNV-1a: a stable fingerprint of the text file, to tell whether someone edited it.
    static func fingerprint(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }

    static func load(for media: URL) -> Transcript? {
        guard let s = try? String(contentsOf: url(for: media), encoding: .utf8) else { return nil }
        var t = parse(s, fallbackTitle: media.deletingPathExtension().lastPathComponent)
        // Untouched since we wrote it: use the exact timings. Edited by hand: the text wins.
        if let data = try? Data(contentsOf: timingURL(for: media)), let timing = try? JSONDecoder().decode(Timing.self, from: data),
           timing.textHash == fingerprint(s), timing.segments.count == t.segments.count {
            t.segments = zip(t.segments, timing.segments).map { TranscriptSegment(start: $1.start, end: $1.end, text: $0.text) }
        }
        return t
    }

    static func save(_ t: Transcript, for media: URL) throws {
        let text = serialize(t)
        try text.write(to: url(for: media), atomically: true, encoding: .utf8)
        let timing = timingURL(for: media)
        try? FileManager.default.createDirectory(at: timing.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Timing(textHash: fingerprint(text), segments: t.segments)) {
            try? data.write(to: timing, options: .atomic)
        }
    }

    // MARK: Format

    private static let headerDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    static func serialize(_ t: Transcript) -> String {
        var out = "# \(t.title.components(separatedBy: .newlines).joined(separator: " "))\n"
        out += "# Transcribed on this Mac by ClassRecorder · Language: \(t.language) · \(headerDate.string(from: t.createdAt))\n\n"
        for s in t.segments { out += "[\(stamp(s.start))] \(s.text)\n" }
        return out
    }

    /// Lenient: header lines start with `#`, text lines without a timestamp join the line before.
    static func parse(_ s: String, fallbackTitle: String) -> Transcript {
        var title = fallbackTitle, language = "", created = Date.distantPast
        var segs: [TranscriptSegment] = []
        for raw in s.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                let body = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                if body.hasPrefix("Transcribed") {
                    if let r = body.range(of: "Language: ") {
                        language = String(body[r.upperBound...].prefix { $0 != " " && $0 != "·" })
                    }
                    if let last = body.components(separatedBy: " · ").last, let d = headerDate.date(from: last) { created = d }
                } else if title == fallbackTitle, !body.isEmpty {
                    title = body
                }
                continue
            }
            if let (t, text) = splitStamp(line) {
                segs.append(TranscriptSegment(start: t, end: t, text: text))
            } else if !segs.isEmpty {
                segs[segs.count - 1].text += " " + line
            } else {
                segs.append(TranscriptSegment(start: 0, end: 0, text: line))
            }
        }
        // Each line ends where the next begins, or after a natural speaking time for the last one.
        for i in segs.indices {
            let estimate = segs[i].start + estimatedSpeechSeconds(segs[i].text)
            if i + 1 < segs.count, segs[i + 1].start > segs[i].start {
                segs[i].end = min(estimate, segs[i + 1].start)
            } else {
                segs[i].end = estimate
            }
        }
        return Transcript(title: title, language: language, createdAt: created, segments: segs)
    }

    static func estimatedSpeechSeconds(_ text: String) -> Double {
        Double(text.split(whereSeparator: \.isWhitespace).count) * 0.42 + 1.2
    }

    /// `[01:02:03] text` or `[02:03] text`.
    static func splitStamp(_ line: String) -> (Double, String)? {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let inside = line[line.index(after: line.startIndex)..<close]
        // Digits only (optional decimals): "nan", "inf" or "1e30" are not timestamps.
        let parts = inside.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.allSatisfy { $0.isNumber || $0 == "." } && $0.filter { $0 == "." }.count <= 1 }) else { return nil }
        let n = parts.compactMap { Double($0) }
        guard n.count == parts.count else { return nil }
        let seconds = n.count == 3 ? n[0] * 3600 + n[1] * 60 + n[2] : n[0] * 60 + n[1]
        guard seconds.isFinite, seconds >= 0, seconds < 1_000_000 else { return nil }
        return (seconds, line[line.index(after: close)...].trimmingCharacters(in: .whitespaces))
    }

    /// Seconds as an Int, safe for any Double (NaN, infinities, huge values).
    static func safeSeconds(_ t: Double) -> Int {
        guard t.isFinite else { return 0 }
        return Int(min(max(t, 0), 9_999_999))
    }

    static func stamp(_ t: Double) -> String {
        let s = safeSeconds(t.rounded(.down))
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    // MARK: Exports

    enum Format: String, CaseIterable, Identifiable {
        case text, timestamps, srt, vtt, markdown
        var id: String { rawValue }
        var title: String {
            switch self {
            case .text: return "Plain Text"
            case .timestamps: return "Text with Timestamps"
            case .srt: return "Subtitles (SRT)"
            case .vtt: return "Web Subtitles (WebVTT)"
            case .markdown: return "Markdown"
            }
        }
        var fileExtension: String {
            switch self {
            case .text, .timestamps: return "txt"
            case .srt: return "srt"
            case .vtt: return "vtt"
            case .markdown: return "md"
            }
        }
    }

    static func render(_ t: Transcript, as format: Format) -> String {
        switch format {
        case .text:
            return paragraphs(t).joined(separator: "\n\n") + "\n"
        case .timestamps:
            return serialize(t)
        case .markdown:
            var out = "# \(t.title)\n\n"
            for s in t.segments { out += "**\(stamp(s.start))** \(s.text)\n\n" }
            return out
        case .srt:
            return cues(t).enumerated().map { i, c in
                "\(i + 1)\n\(cueStamp(c.start, ",")) --> \(cueStamp(c.end, ","))\n\(c.text)\n"
            }.joined(separator: "\n")
        case .vtt:
            return "WEBVTT\n\n" + cues(t).map { c in "\(cueStamp(c.start, ".")) --> \(cueStamp(c.end, "."))\n\(c.text)\n" }.joined(separator: "\n")
        }
    }

    /// Groups lines into readable paragraphs, breaking at pauses of 4 s or more, or every ~90 s.
    static func paragraphs(_ t: Transcript) -> [String] {
        var out: [String] = [], cur: [String] = [], curStart = 0.0, lastEnd = 0.0
        for s in t.segments {
            if !cur.isEmpty && (s.start - lastEnd >= 4 || s.start - curStart >= 90) {
                out.append(cur.joined(separator: " ")); cur = []
            }
            if cur.isEmpty { curStart = s.start }
            cur.append(s.text); lastEnd = s.end
        }
        if !cur.isEmpty { out.append(cur.joined(separator: " ")) }
        return out
    }

    /// Subtitle cues: at most two short lines (~84 characters) each.
    static func cues(_ t: Transcript) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        for s in t.segments {
            let words = s.text.split(separator: " ").map(String.init)
            var chunks: [[String]] = [[]]
            for w in words {
                if (chunks[chunks.count - 1] + [w]).joined(separator: " ").count > 84, !chunks[chunks.count - 1].isEmpty { chunks.append([]) }
                chunks[chunks.count - 1].append(w)
            }
            let total = max(1, words.count)
            var t0 = s.start
            for c in chunks where !c.isEmpty {
                let dur = (s.end - s.start) * Double(c.count) / Double(total)
                out.append(TranscriptSegment(start: t0, end: t0 + dur, text: wrap(c.joined(separator: " "))))
                t0 += dur
            }
        }
        return out
    }

    private static func wrap(_ s: String) -> String {
        guard s.count > 42 else { return s }
        let words = s.split(separator: " ")
        var best = s, bestDiff = Int.max, left = ""
        for (i, w) in words.enumerated() where i < words.count - 1 {
            left += (left.isEmpty ? "" : " ") + w
            let right = words[(i + 1)...].joined(separator: " ")
            let diff = abs(left.count - right.count)
            if diff < bestDiff { bestDiff = diff; best = left + "\n" + right }
        }
        return best
    }

    private static func cueStamp(_ t: Double, _ sep: String) -> String {
        let ms = safeSeconds(t) * 1000 + Int(((t.isFinite ? t : 0) - Double(safeSeconds(t))).clamped(0, 0.999) * 1000)
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, sep, ms % 1000)
    }
}

/// Turns the recognizer's short phrases into readable lines with start times.
enum TranscriptBuilder {
    struct Phrase: Equatable {
        var start: Double
        var end: Double
        var text: String
        /// Recognizer confidence, 0…1 (1 when unknown).
        var confidence: Double = 1
        /// Recognized in the second language (e.g. an Arabic quotation): always its own line.
        var isForeign = false
    }

    /// A line ends at the end of a sentence once it has run for a few seconds, at a long pause,
    /// or after ~20 s whatever happens.
    static func segments(from phrases: [Phrase]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        var cur: TranscriptSegment?
        for p in phrases {
            let text = TextScript.clean(p.text)
            guard !text.isEmpty else { continue }
            if p.isForeign {
                if let c = cur { out.append(c); cur = nil }
                out.append(TranscriptSegment(start: p.start, end: p.end, text: text))
                continue
            }
            if let c = cur, p.start - c.end >= 1.5 || c.end - c.start >= 20 {
                out.append(c); cur = nil
            }
            if cur == nil {
                cur = TranscriptSegment(start: p.start, end: p.end, text: text)
            } else {
                cur!.text += " " + text
                cur!.end = p.end
            }
            if let c = cur, endsSentence(c.text), c.end - c.start >= 4 {
                out.append(c); cur = nil
            }
        }
        if let c = cur { out.append(c) }
        return out
    }

    static func endsSentence(_ s: String) -> Bool {
        guard let last = s.last(where: { !$0.isWhitespace && $0 != "\"" && $0 != "”" && $0 != ")" }) else { return false }
        return ".?!…。？！".contains(last)
    }
}

/// Script helpers for mixed-language transcripts.
enum TextScript {
    /// Share of letters that are Arabic script (Arabic, Persian, Urdu).
    static func arabicRatio(_ s: String) -> Double {
        var arabic = 0, letters = 0
        for u in s.unicodeScalars where CharacterSet.letters.contains(u) {
            letters += 1
            if (0x0600...0x06FF).contains(u.value) || (0x0750...0x077F).contains(u.value) || (0x08A0...0x08FF).contains(u.value)
                || (0xFB50...0xFDFF).contains(u.value) || (0xFE70...0xFEFF).contains(u.value) { arabic += 1 }
        }
        return letters == 0 ? 0 : Double(arabic) / Double(letters)
    }

    static func isRightToLeft(_ s: String) -> Bool { arabicRatio(s) > 0.5 }

    /// Trims whitespace and the invisible direction marks recognizers add.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{200F}", with: "").replacingOccurrences(of: "\u{200E}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Common Arabic phrases said inside English classes, written in Arabic script instead of
/// transliteration. A fixed list (not AI), so the Arabic is always exactly right.
enum ArabicPhrases {
    static let table: [(String, String)] = [
        ("bismillahir rahmanir rahim", "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ"),
        ("bismillah ir rahman ir rahim", "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ"),
        ("audhu billahi minash shaytanir rajim", "أَعُوذُ بِاللَّهِ مِنَ الشَّيْطَانِ الرَّجِيمِ"),
        ("assalamu alaikum wa rahmatullahi wa barakatuh", "السَّلَامُ عَلَيْكُمْ وَرَحْمَةُ اللَّهِ وَبَرَكَاتُهُ"),
        ("sallallahu alaihi wa sallam", "ﷺ"),
        ("salallahu alaihi wasalam", "ﷺ"),
        ("subhanahu wa taala", "سُبْحَانَهُ وَتَعَالَىٰ"),
        ("tabaraka wa taala", "تَبَارَكَ وَتَعَالَىٰ"),
        ("radiallahu anhuma", "رَضِيَ اللَّهُ عَنْهُمَا"),
        ("radiallahu anhum", "رَضِيَ اللَّهُ عَنْهُمْ"),
        ("radiallahu anha", "رَضِيَ اللَّهُ عَنْهَا"),
        ("radiallahu anhu", "رَضِيَ اللَّهُ عَنْهُ"),
        ("alaihis salam", "عَلَيْهِ السَّلَامُ"),
        ("rahimahullah", "رَحِمَهُ اللَّهُ"),
        ("assalamu alaikum", "السَّلَامُ عَلَيْكُمْ"),
        ("jazakallahu khairan", "جَزَاكَ اللَّهُ خَيْرًا"),
        ("barakallahu feek", "بَارَكَ اللَّهُ فِيكَ"),
        ("la ilaha illallah", "لَا إِلَٰهَ إِلَّا اللَّهُ"),
        ("astaghfirullah", "أَسْتَغْفِرُ اللَّهَ"),
        ("alhamdulillah", "الْحَمْدُ لِلَّهِ"),
        ("subhanallah", "سُبْحَانَ اللَّهِ"),
        ("allahu akbar", "اللَّهُ أَكْبَرُ"),
        ("wallahu alam", "وَاللَّهُ أَعْلَمُ"),
        ("insha allah", "إِنْ شَاءَ اللَّهُ"),
        ("inshallah", "إِنْ شَاءَ اللَّهُ"),
        ("masha allah", "مَا شَاءَ اللَّهُ"),
        ("mashallah", "مَا شَاءَ اللَّهُ"),
        ("azza wa jal", "عَزَّ وَجَلَّ"),
    ]

    /// Builds a pattern that tolerates the usual spelling variants of a transliteration:
    /// doubled or single consonants, a/e, i/ee/y, u/oo/o, optional apostrophes, hyphens and spaces.
    static func pattern(_ key: String) -> String {
        var p = "(?<![A-Za-z])"
        let chars = Array(key)
        var i = 0
        let gap = "[\\s'’ʿʾ`\\-]*"
        while i < chars.count {
            let c = chars[i]
            var run = 1
            // Consonant runs collapse (ll → l{1,2}); vowels are matched one by one (ta'ala ≠ tala).
            while !"aiu ".contains(c), i + run < chars.count, chars[i + run] == c { run += 1 }
            switch c {
            case " ": p += gap
            case "a": p += "(?:[aeā]h?)" + gap
            case "i": p += "(?:ee|ie|[iīye])" + gap
            case "u": p += "(?:oo|ou|[uūo])" + gap
            default: p += NSRegularExpression.escapedPattern(for: String(c)) + "{1,2}" + gap
            }
            i += run
        }
        return p + "(?![A-Za-z])"
    }

    private static let compiled: [(NSRegularExpression, String)] = table.compactMap { key, arabic in
        (try? NSRegularExpression(pattern: pattern(key), options: [.caseInsensitive])).map { ($0, arabic) }
    }

    static func apply(_ s: String) -> String {
        var out = s
        for (re, arabic) in compiled {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: NSRegularExpression.escapedTemplate(for: arabic))
        }
        return out.replacingOccurrences(of: "  ", with: " ")
    }
}

/// "Heard → meant" corrections the user (or an AI agent) teaches the app, applied to every new
/// transcript. Speech recognition has no idea how to spell "qiyas" or "mujtahid"; once told
/// that it writes "clios", it never gets it wrong again. Stored in preferences so the app, the
/// command line and MCP share one list.
enum WordFixes {
    static let key = "wordFixes"

    static func all(_ defaults: UserDefaults = .standard) -> [(heard: String, meant: String)] {
        (defaults.dictionary(forKey: key) as? [String: String] ?? [:]).map { ($0.key, $0.value) }.sorted { $0.heard.lowercased() < $1.heard.lowercased() }
    }

    static func set(_ heard: String, _ meant: String, _ defaults: UserDefaults = .standard) {
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines), m = meant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !m.isEmpty, h != m else { return }
        var d = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        d = d.filter { $0.key.lowercased() != h.lowercased() }
        d[h] = m
        defaults.set(d, forKey: key)
    }

    static func remove(_ heard: String, _ defaults: UserDefaults = .standard) {
        var d = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        d = d.filter { $0.key.lowercased() != heard.lowercased() }
        defaults.set(d, forKey: key)
    }

    /// Whole words or phrases, any capitalisation; Arabic-script lines are left alone.
    static func apply(_ fixes: [(heard: String, meant: String)], to text: String) -> String {
        guard !fixes.isEmpty, !TextScript.isRightToLeft(text) else { return text }
        var t = text
        // Longest first, so "HD had" is fixed before "had".
        for f in fixes.sorted(by: { $0.heard.count > $1.heard.count }) {
            let pattern = "(?<![\\p{L}])" + NSRegularExpression.escapedPattern(for: f.heard) + "(?![\\p{L}])"
            t = t.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: f.meant), options: [.regularExpression, .caseInsensitive])
        }
        return t
    }

    /// Re-applies the current fixes to a saved transcript. Returns how many lines changed.
    @discardableResult
    static func rewrite(transcriptOf media: URL, _ defaults: UserDefaults = .standard) throws -> Int {
        guard var t = TranscriptFile.load(for: media) else { return 0 }
        let fixes = all(defaults)
        var changed = 0
        for i in t.segments.indices {
            let new = apply(fixes, to: t.segments[i].text)
            if new != t.segments[i].text { t.segments[i].text = new; changed += 1 }
        }
        if changed > 0 { try TranscriptFile.save(t, for: media) }
        return changed
    }
}

extension Comparable {
    func clamped(_ lo: Self, _ hi: Self) -> Self { min(max(self, lo), hi) }
}
