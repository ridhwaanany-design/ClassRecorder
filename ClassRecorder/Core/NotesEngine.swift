import Foundation
@preconcurrency import AVFoundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Turns a transcript into class notes with Apple's on-device model, in passes:
///
/// 1. Understand — read the whole class in pieces, then decide subject, topic, title and key terms.
/// 2. Clean — fix misheard words, punctuation and fillers line by line, guided by what pass 1 learned.
/// 3. Proofread — a second look at the cleaned text for wrong words and inconsistent spellings.
/// 4. Write — notes for each part (key points, definitions, examples, a diagram when it helps),
///    then takeaways and review questions for the whole class.
///
/// The model has a small context window (~4K tokens), so every pass works on chunks. Every answer
/// is checked: a line that comes back missing, much longer or much shorter than it went in is
/// replaced with a safe mechanical clean-up, so the model can never silently drop or invent speech.
/// Quotations in another script (e.g. Arabic verses) never go through the model and are kept verbatim.
enum NotesEngine {
    enum Phase: Equatable, Sendable {
        case understanding(Double), cleaning(Double), proofreading(Double), writing(Double), finishing

        var label: String {
            switch self {
            case .understanding(let p): return "Understanding the class… \(Int(p * 100))%"
            case .cleaning(let p): return "Cleaning up the transcript… \(Int(p * 100))%"
            case .proofreading(let p): return "Proofreading… \(Int(p * 100))%"
            case .writing(let p): return "Writing notes… \(Int(p * 100))%"
            case .finishing: return "Finishing…"
            }
        }
        /// Overall progress across all passes.
        var overall: Double {
            switch self {
            case .understanding(let p): return 0.12 * p
            case .cleaning(let p): return 0.12 + 0.40 * p
            case .proofreading(let p): return 0.52 + 0.20 * p
            case .writing(let p): return 0.72 + 0.26 * p
            case .finishing: return 0.98
            }
        }
    }

    enum Failure: LocalizedError {
        case unavailable(String), emptyTranscript, unsupportedLanguage
        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return why
            case .emptyTranscript: return "There's no speech in the transcript to make notes from."
            case .unsupportedLanguage: return "Apple Intelligence doesn't support this class's language yet, so notes can't be made. The transcript is still available."
            }
        }
    }

    static let modelName = "Apple Intelligence (on-device)"

    /// Timings, for tuning: `defaults write com.ridhwaanany.classrecorder notesLog -bool YES`.
    static func log(_ s: String) {
        if UserDefaults.standard.bool(forKey: "notesLog") || ProcessInfo.processInfo.environment["CR_NOTES_LOG"] != nil {
            FileHandle.standardError.write(Data("[notes] \(s)\n".utf8))
        }
    }

    /// nil when notes can be made; otherwise why not, in words a student understands.
    static var unavailableReason: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.deviceNotEligible): return "Class notes need a Mac that supports Apple Intelligence."
            case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings → Apple Intelligence & Siri to make class notes."
            case .unavailable(.modelNotReady): return "Apple Intelligence is still downloading. Class notes will work once it's ready."
            case .unavailable: return "Apple Intelligence isn't available right now."
            }
        }
        #endif
        return "Class notes need macOS 26 with Apple Intelligence."
    }

    static func make(media: URL, transcript: Transcript, title: String, arabicPhrases: Bool = false,
                     progress: @escaping @Sendable (Phase) -> Void) async throws -> ClassNotes {
        if let why = unavailableReason { throw Failure.unavailable(why) }
        let lines = transcript.segments
        guard lines.contains(where: { !TextScript.isRightToLeft($0.text) && !$0.text.isEmpty }) else { throw Failure.emptyTranscript }
        let duration = (try? await AVURLAsset(url: media).load(.duration).seconds) ?? (lines.last?.end ?? 0)
        let activity = (try? await AudioEnvelope.analyze(AVURLAsset(url: media))).map { NotesAssembly.activity($0, buckets: 72) } ?? []
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let arabic = arabicPhrases || lines.contains { TextScript.arabicRatio($0.text) > 0 }
            return try await Pipeline(lines: lines, title: title, duration: duration, activity: activity, arabic: arabic, progress: progress).run()
        }
        #endif
        throw Failure.unavailable("Class notes need macOS 26 with Apple Intelligence.")
    }
}

// MARK: - Model-independent pieces (unit tested)

enum NotesAssembly {
    /// Rough token count for budgeting chunks (the on-device tokenizer averages ~3.5 characters a token in English).
    static func estimateTokens(_ s: String) -> Int {
        max(s.count / 3, Int(Double(s.split(whereSeparator: \.isWhitespace).count) * 1.4)) + 4
    }

    /// Consecutive line indices whose text fits in `budget` tokens. Lines are never split.
    static func chunks(_ lines: [TranscriptSegment], budget: Int) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start = 0, used = 0
        for (i, l) in lines.enumerated() {
            let cost = estimateTokens(l.text) + 4
            if i > start, used + cost > budget {
                out.append(start..<i)
                start = i; used = 0
            }
            used += cost
        }
        if start < lines.count { out.append(start..<lines.count) }
        return out
    }

    static let stopwords: Set<String> = ["the", "a", "an", "and", "or", "but", "so", "of", "to", "in", "on", "at", "by", "for", "with",
        "is", "are", "was", "were", "be", "been", "it", "its", "this", "that", "these", "those", "you", "we", "i", "he", "she",
        "they", "them", "his", "her", "our", "your", "their", "then", "there", "here", "if", "as", "do", "does", "did", "not",
        "have", "has", "had", "what", "which", "who", "okay", "right", "like", "just", "very", "also", "now", "up", "out", "about"]
    static let fillers: Set<String> = ["um", "uh", "erm", "uhm", "umm", "uhh", "hmm", "mm", "er", "ah"]

    /// Safe, mechanical clean-up used when the model's answer for a line can't be trusted.
    static func basicClean(_ s: String) -> String {
        var words: [Substring] = []
        for w in s.split(separator: " ") {
            let bare = w.lowercased().trimmingCharacters(in: .punctuationCharacters)
            if fillers.contains(bare) { continue }
            if let last = words.last, last.lowercased() == w.lowercased(), w.count > 1 { continue } // "the the"
            words.append(w)
        }
        var out = words.joined(separator: " ").replacingOccurrences(of: " ,", with: ",")
        out = out.replacingOccurrences(of: ",,", with: ",").trimmingCharacters(in: CharacterSet(charactersIn: ", ").union(.whitespaces))
        if let f = out.first, f.isLowercase { out = f.uppercased() + out.dropFirst() }
        return out
    }

    /// Parses `12| text` lines. Ignores anything else the model says.
    static func parseNumbered(_ reply: String) -> [Int: String] {
        var out: [Int: String] = [:]
        for raw in reply.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let bar = line.firstIndex(where: { $0 == "|" }), let n = Int(line[..<bar].trimmingCharacters(in: .whitespaces)) else { continue }
            let text = line[line.index(after: bar)...].trimmingCharacters(in: .whitespaces)
            if !text.isEmpty, out[n] == nil { out[n] = text }
        }
        return out
    }

    /// Yes/no answers to `count` numbered questions. Small models also write them all on one
    /// line ("1| yes| no| yes") or echo the numbers first: then the answers are read in order.
    static func yesNo(_ reply: String, count: Int) -> [Bool?] {
        var out = [Bool?](repeating: nil, count: count)
        for (n, text) in parseNumbered(reply) where (1...max(count, 1)).contains(n) {
            let t = text.lowercased()
            if t.hasPrefix("yes") { out[n - 1] = true } else if t.hasPrefix("no") { out[n - 1] = false }
        }
        let tokens = reply.lowercased().split { !$0.isLetter }.compactMap { $0 == "yes" ? true : $0 == "no" ? false : nil }
        if out.contains(where: { $0 == nil }), tokens.count == count { return tokens.map { Optional($0) } }
        return out
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Accepts an edited line only if it still plausibly says the same thing: similar length,
    /// mostly the same words (a line shifted to the wrong number fails this), and every
    /// protected marker («A1»…) kept.
    static func acceptEdit(original: String, edited: String) -> Bool {
        let a = Double(original.split(whereSeparator: \.isWhitespace).count)
        let b = Double(edited.split(whereSeparator: \.isWhitespace).count)
        guard a > 0, b > 0 else { return false }
        if a <= 4 { guard b <= a + 4 else { return false } }
        else { guard b / a >= 0.45 && b / a <= 1.4 else { return false } }
        // Exact invariants: the model may fix words, never meaning-bearing facts.
        guard markers(original) == markers(edited),          // Arabic kept, same order, no copies
              numbers(original) == numbers(edited),          // 5 mg must not become 50 mg
              negations(original) == negations(edited) else { return false } // "not" can't vanish
        // Compare content words: "the", "so", "is" overlap by chance even between unrelated lines.
        let all = words(original).filter { !fillers.contains($0) }
        let content = all.filter { !stopwords.contains($0) }
        let wa = Set(content.count >= 3 ? content : all), wb = Set(words(edited))
        guard !wa.isEmpty else { return true }
        return Double(wa.intersection(wb).count) / Double(wa.count) >= 0.5
    }

    static func markers(_ s: String) -> [String] { s.matches(of: /«A\d+»/).map { String($0.output) } }

    private static let numberWords: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18,
        "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
        "hundred": 100, "thousand": 1000, "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
    ]

    /// The numbers in a line, digits and simple number words alike ("four" = "4", "1st" = "first").
    static func numbers(_ s: String) -> [Double] {
        var out: [Double] = []
        for m in s.lowercased().matches(of: /\d+(?:[.,]\d+)?|[a-z]+/) {
            let w = String(m.output)
            if let d = Double(w.replacingOccurrences(of: ",", with: "")) { out.append(d) }
            else if let n = numberWords[w] { out.append(Double(n)) }
        }
        return out.sorted()
    }

    static func negations(_ s: String) -> Int {
        let t = s.lowercased().replacingOccurrences(of: "’", with: "'")
        let words: Set<String> = ["not", "no", "never", "none", "nor", "neither", "nothing", "nobody", "without", "cannot",
                                  // contractions as speech recognition often writes them, without the apostrophe
                                  "dont", "doesnt", "didnt", "isnt", "arent", "wasnt", "werent", "cant", "couldnt", "wont",
                                  "wouldnt", "shouldnt", "havent", "hasnt", "hadnt", "mustnt", "neednt", "aint"]
        return t.split { !$0.isLetter && $0 != "'" }.reduce(0) { n, w in n + ((words.contains(String(w)) || w.hasSuffix("n't")) ? 1 : 0) }
    }

    /// Hides Arabic-script phrases inside a mostly-English line behind «A1» markers (the model
    /// doesn't read Arabic and must not touch it), and returns how to put them back.
    static func mask(_ s: String) -> (String, [String: String]) {
        var out = "", map: [String: String] = [:], run = "", n = 0
        func flush() {
            guard !run.isEmpty else { return }
            let trimmed = run.trimmingCharacters(in: .whitespaces)
            if TextScript.arabicRatio(trimmed) > 0.5 || trimmed == "ﷺ" {
                n += 1
                let key = "«A\(n)»"
                map[key] = trimmed
                out += (run.hasPrefix(" ") ? " " : "") + key + (run.hasSuffix(" ") ? " " : "")
            } else { out += run }
            run = ""
        }
        for ch in s {
            let isArabic = ch.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) || (0xFB50...0xFDFF).contains($0.value) || (0xFE70...0xFEFF).contains($0.value) || (0x0750...0x077F).contains($0.value) }
            if isArabic || (!run.isEmpty && (ch == " " || ch.isPunctuation) && TextScript.arabicRatio(run) > 0.5) { run.append(ch) }
            else { flush(); out.append(ch) }
        }
        flush()
        return (out, map)
    }

    static func unmask(_ s: String, _ map: [String: String]) -> String {
        map.reduce(s) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    }

    /// Starts each sentence with a capital letter across line breaks.
    static func capitalizeSentences(_ lines: inout [TranscriptSegment]) {
        var sentenceEnded = true
        for i in lines.indices where !TextScript.isRightToLeft(lines[i].text) {
            if sentenceEnded, let f = lines[i].text.first, f.isLowercase {
                lines[i].text = f.uppercased() + lines[i].text.dropFirst()
            }
            sentenceEnded = TranscriptBuilder.endsSentence(lines[i].text)
        }
    }

    /// Applies a pass's answers; untrusted or missing lines get the mechanical clean-up instead.
    /// `keepUnanswered`: for passes that only return the lines they changed.
    static func merge(_ lines: [TranscriptSegment], range: Range<Int>, answers: [Int: String],
                      keepUnanswered: Bool = false) -> (lines: [TranscriptSegment], rejected: Int) {
        var out = lines, rejected = 0
        for i in range where !TextScript.isRightToLeft(lines[i].text) {
            if keepUnanswered && answers[i] == nil { continue }
            let (masked, map) = mask(lines[i].text)
            if keepUnanswered, let e = answers[i], !(acceptEdit(original: masked, edited: e) && TextScript.arabicRatio(e) < 0.2) {
                rejected += 1 // a doubtful correction is simply not applied
                continue
            }
            if let e = answers[i], acceptEdit(original: masked, edited: e), TextScript.arabicRatio(e) < 0.2 {
                out[i].text = unmask(e, map)
            } else {
                out[i].text = unmask(basicClean(masked), map)
                rejected += 1
            }
        }
        return (out, rejected)
    }

    /// The lines of a chunk the model sees, numbered 1, 2, 3… with no gaps (quotations left out),
    /// and how those numbers map back to transcript lines.
    static func numbered(_ lines: [TranscriptSegment], range: Range<Int>) -> (prompt: String, index: [Int: Int]) {
        var out: [String] = [], index: [Int: Int] = [:], n = 0
        for i in range where !TextScript.isRightToLeft(lines[i].text) {
            n += 1
            index[n] = i
            out.append("\(n)| \(mask(lines[i].text).0)")
        }
        return (out.joined(separator: "\n"), index)
    }

    /// Something the model says happened in class must actually be there: most of its content
    /// words have to appear in the transcript of that part.
    static func grounded(_ claim: String, in source: String) -> Bool {
        let have = Set(words(source))
        let need = words(claim).filter { !stopwords.contains($0) && $0.count > 2 }
        guard !need.isEmpty else { return false }
        return Double(need.filter { have.contains($0) || have.contains(String($0.dropLast())) || have.contains($0 + "s") }.count) / Double(need.count) >= 0.6
    }

    /// Charted numbers must have been said; otherwise the chart is dropped.
    static func groundedVisual(_ v: ClassNotes.Visual, in source: String) -> ClassNotes.Visual? {
        guard v.kind == .figures else { return v }
        let digits = Set(source.matches(of: /\d+(?:[.,]\d+)?/).map { $0.output.replacingOccurrences(of: ",", with: "") })
        let ok = v.items.allSatisfy { it in it.number.map { digits.contains(NotesRenderer.fmtNumber($0)) } ?? false }
        return ok ? v : nil
    }

    /// The student's own title wins, unless the recording just has the automatic name.
    static func title(recording: String, suggested: String, topic: String = "") -> String {
        // The automatic name, or a file-style name like "Week_3_Biology".
        let generic = recording.isEmpty || recording.hasPrefix("Recording ") || (recording.contains("_") && !recording.contains(" "))
        let strip = CharacterSet(charactersIn: "\"'“”# ").union(.whitespaces)
        let key = { (x: String) in x.lowercased().filter { $0.isLetter || $0.isNumber } }
        var s = suggested.trimmingCharacters(in: strip)
        // The model may just repeat the file name ("Lecture notes for Week_3_Biology"): use the topic then.
        if s.isEmpty || s.contains("_") || (!key(recording).isEmpty && key(s).contains(key(recording))) { s = topic.trimmingCharacters(in: strip) }
        guard generic, !s.isEmpty else { return recording }
        // The model sometimes writes "lecture on fiqh": start it with a capital, keep the rest as written.
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// Removes spoken fillers but keeps the sentence's punctuation: "so, um, to" → "so, to".
    static func removeFillers(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"(?i)\b(?:u+m+|u+h+|uhm|erm|ah|hmm+|mm+)\b[,.]?\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+,"#, with: ",", options: .regularExpression)
        t = t.replacingOccurrences(of: #",\s*,"#, with: ",", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        if t.hasPrefix(",") { t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return t
    }

    /// A rough sound-alike key: consonants that are confused in speech merged, vowels and h dropped.
    /// "voodoo" → "wd" = "wudu"; "Fodger" → "fjr" = "Fajr"; "Gosl" → "gsl" = "Ghusl".
    static func soundKey(_ s: String) -> String {
        var t = s.lowercased().filter { $0.isLetter || $0 == " " }
        for (a, b) in [("ph", "f"), ("gh", "g"), ("kh", "k"), ("ck", "k"), ("dh", "d"), ("th", "t"), ("sh", "s"), ("ch", "j"), ("dg", "j"),
                       ("q", "k"), ("c", "k"), ("v", "w"), ("z", "s"), ("x", "ks"), ("' ", " ")] {
            t = t.replacingOccurrences(of: a, with: b)
        }
        var out = ""
        for (i, ch) in t.enumerated() {
            if ch == " " { continue }
            let vowel = "aeiouyh".contains(ch)
            if vowel { if i == 0 { out.append("a") }; continue }
            if out.last != ch { out.append(ch) }
        }
        return out
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty else { return y.count }
        guard !y.isEmpty else { return x.count }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + Array(repeating: 0, count: y.count)
            for j in 1...y.count { cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1)) }
            prev = cur
        }
        return prev[y.count]
    }

    /// Speech recognition swaps a word for one that sounds similar; a "correction" that doesn't
    /// sound like what was heard is the model rewriting, not fixing.
    static func soundsAlike(_ heard: String, _ meant: String) -> Bool {
        let a = soundKey(heard), b = soundKey(meant)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        return Double(distance(a, b)) / Double(max(a.count, b.count)) <= 0.34
    }

    struct Correction: Equatable { var heard: String; var meant: String }

    /// "he doing" → "he is doing" keeps every heard word: that is grammar, not a misheard word,
    /// and the clean-up pass handles grammar line by line.
    static func onlyAddsWords(_ heard: String, _ meant: String) -> Bool {
        var rest = words(meant)[...]
        for w in words(heard) {
            guard let i = rest.firstIndex(of: w) else { return false }
            rest = rest[(i + 1)...]
        }
        return true
    }

    /// "misheard => correct" items, kept only when plausible: the misheard text is in the
    /// transcript, isn't a tiny common word, sounds like the fix, and the fix isn't a no-op.
    static func candidateCorrections(_ items: [String], in source: String) -> [Correction] {
        var out: [Correction] = []
        for it in items {
            guard let r = it.range(of: "=>") ?? it.range(of: "→") ?? it.range(of: "->") else { continue }
            let clean = { (x: Substring) in x.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’ ").union(.whitespaces)) }
            let heard = clean(it[..<r.lowerBound]), meant = clean(it[r.upperBound...])
            guard heard.count >= 3, !meant.isEmpty, heard.lowercased() != meant.lowercased(),
                  !stopwords.contains(heard.lowercased()), heard.split(separator: " ").count <= 4,
                  source.range(of: heard, options: [.caseInsensitive]) != nil,
                  soundsAlike(heard, meant), !onlyAddsWords(heard, meant), !out.contains(where: { $0.heard.lowercased() == heard.lowercased() }) else { continue }
            out.append(Correction(heard: heard, meant: meant))
        }
        return out
    }

    /// Replaces whole-word occurrences; Arabic and «A1» markers are never touched.
    static func apply(_ corrections: [Correction], to line: String) -> String {
        guard !TextScript.isRightToLeft(line) else { return line }
        var t = line
        for c in corrections {
            let pattern = "(?<![\\p{L}])" + NSRegularExpression.escapedPattern(for: c.heard) + "(?![\\p{L}])"
            t = t.replacingOccurrences(of: pattern, with: c.meant, options: [.regularExpression, .caseInsensitive])
        }
        return t
    }

    /// Turns topic starts (line numbers) into sections that are neither tiny nor too big for the model.
    static func sections(_ lines: [TranscriptSegment], starts: [Int], budget: Int, minSeconds: Double = 45) -> [Range<Int>] {
        var cuts = Array(Set(starts.filter { $0 > 0 && $0 < lines.count })).sorted()
        // Drop a cut that would leave a section shorter than minSeconds.
        var kept: [Int] = []
        var last = 0
        for c in cuts where lines[c].start - lines[last].start >= minSeconds { kept.append(c); last = c }
        if let l = kept.last, let end = lines.last?.end, end - lines[l].start < minSeconds { kept.removeLast() }
        cuts = kept
        var out: [Range<Int>] = []
        var a = 0
        for c in cuts + [lines.count] where c > a {
            // Too long for one answer: split by budget.
            for r in chunks(Array(lines[a..<c]), budget: budget) { out.append((a + r.lowerBound)..<(a + r.upperBound)) }
            a = c
        }
        return out
    }

    /// Fillers out, stutters collapsed ("I, I, I, I, right" → "I, right"; "the the" → "the").
    static func preClean(_ s: String) -> String {
        var t = removeFillers(s)
        t = t.replacingOccurrences(of: #"(?i)\b([\w']+)(?:,?\s+\1\b)+"#, with: "$1", options: .regularExpression)
        return t.isEmpty ? s : t
    }

    static func plausibleTopicStarts(_ starts: [Int], lineCount: Int) -> Bool {
        let unique = Array(Set(starts)).sorted()
        guard !unique.isEmpty else { return true }
        if Double(unique.count) > max(3, Double(lineCount) * 0.2) { return false }
        // Evenly spaced runs (152, 155, 158, …) are the model counting, not reading.
        let gaps = zip(unique, unique.dropFirst()).map { $1 - $0 }
        if gaps.count >= 4, Set(gaps).count == 1 { return false }
        return true
    }

    /// Fraction of each time bucket where someone is speaking.
    static func activity(_ env: AudioEnvelope, buckets: Int) -> [Double] {
        guard !env.levels.isEmpty else { return [] }
        let threshold = env.suggestedThreshold
        let per = max(1, env.levels.count / buckets)
        return stride(from: 0, to: env.levels.count, by: per).map { i in
            let slice = env.levels[i..<min(env.levels.count, i + per)]
            return Double(slice.filter { $0 >= threshold }.count) / Double(slice.count)
        }
    }

    /// Unique terms, first spelling wins.
    static func dedupe(_ terms: [ClassNotes.Term]) -> [ClassNotes.Term] {
        var seen = Set<String>(), out: [ClassNotes.Term] = []
        for t in terms {
            let k = t.term.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard !k.isEmpty, !t.meaning.isEmpty, seen.insert(k).inserted else { continue }
            out.append(t)
        }
        return out
    }

    /// Keeps a diagram only if it has enough real content to be worth drawing.
    static func validVisual(_ v: ClassNotes.Visual?) -> ClassNotes.Visual? {
        guard var v else { return nil }
        v.items = v.items.filter { !$0.label.trimmingCharacters(in: .whitespaces).isEmpty }
        guard v.items.count >= 2, !v.title.isEmpty else { return nil }
        switch v.kind {
        case .figures:
            let nums = v.items.compactMap(\.number).filter { $0 != 0 && $0.isFinite }
            guard nums.count >= 2 else { return nil }
        case .comparison:
            guard !v.columns.isEmpty, v.items.allSatisfy({ !$0.values.isEmpty }) else { return nil }
        case .hierarchy:
            guard v.items.count >= 3 else { return nil }
        default: break
        }
        return v
    }

    static func stats(lines: [TranscriptSegment], duration: Double, activity: [Double]) -> ClassNotes.Stats {
        let words = lines.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        let quotes = lines.filter { TextScript.isRightToLeft($0.text) }.count
        let speaking = activity.isEmpty ? duration : duration * activity.reduce(0, +) / Double(activity.count)
        return ClassNotes.Stats(words: words, wordsPerMinute: speaking > 0 ? Double(words) / (speaking / 60) : 0,
                                quotes: quotes, activity: activity)
    }

    /// What the model reads of a line when writing notes: Arabic hidden.
    static func readable(_ l: TranscriptSegment) -> String {
        if TextScript.isRightToLeft(l.text) { return "(a quotation in Arabic or another language)" }
        let (m, map) = mask(l.text)
        return map.isEmpty ? m : m.replacingOccurrences(of: #"«A\d+»"#, with: "(Arabic phrase)", options: .regularExpression)
    }
}

/// Reads the model's labelled plain-text answers. Plain text is used instead of guided
/// generation because the on-device safety filter refuses structured answers about some
/// subjects (religion, medicine, history) that it accepts as text.
enum NotesText {
    /// `KEY: value` lines start a section; following lines (bullets stripped) belong to it.
    static func sections(_ reply: String, keys: [String]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        var current: String?
        let known = keys.map { $0.uppercased() }.sorted { $0.count > $1.count }
        for raw in reply.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            line = line.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespaces))
            guard !line.isEmpty else { continue }
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).uppercased()
                if known.contains(key) {
                    current = key
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    out[key, default: []] += value.isEmpty ? [] : [value]
                    continue
                }
            }
            guard let k = current else { continue }
            let item = stripBullet(line)
            if !item.isEmpty { out[k, default: []].append(item) }
        }
        return out.mapValues { $0.filter { !isNone($0) } }
    }

    static func stripBullet(_ s: String) -> String {
        var t = Substring(s)
        if let f = t.first, "-*•–".contains(f) { t = t.dropFirst() }
        else if let dot = t.firstIndex(where: { $0 == "." || $0 == ")" }), t[..<dot].allSatisfy(\.isNumber), !t[..<dot].isEmpty { t = t[t.index(after: dot)...] }
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func isNone(_ s: String) -> Bool {
        ["none", "n/a", "none.", "no examples", "no definitions", "-", "nothing"].contains(s.lowercased().trimmingCharacters(in: .whitespaces))
    }

    static func first(_ d: [String: [String]], _ key: String) -> String { d[key]?.first ?? "" }

    /// "term: meaning" items.
    static func terms(_ items: [String]) -> [ClassNotes.Term] {
        items.compactMap { it in
            guard let i = it.firstIndex(where: { $0 == ":" || $0 == "—" }) else { return nil }
            let term = it[..<i].trimmingCharacters(in: .whitespaces), meaning = it[it.index(after: i)...].trimmingCharacters(in: .whitespaces)
            return term.isEmpty || meaning.isEmpty ? nil : .init(term: term, meaning: meaning)
        }
    }

    /// "a; b; c" or one per line.
    static func list(_ items: [String]) -> [String] {
        items.flatMap { $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) } }.filter { !$0.isEmpty && !isNone($0) }
    }

    static func number(_ s: String) -> Double? {
        let t = s.replacingOccurrences(of: ",", with: "").filter { $0.isNumber || $0 == "." || $0 == "-" }
        return Double(t)
    }

    /// DIAGRAM / DIAGRAM TITLE / COLUMNS / ITEMS ("label | detail | v1; v2 | number").
    static func visual(_ d: [String: [String]]) -> ClassNotes.Visual? {
        guard let kind = ClassNotes.Visual.Kind(rawValue: first(d, "DIAGRAM").lowercased().trimmingCharacters(in: .punctuationCharacters)) else { return nil }
        let items: [ClassNotes.Visual.Item] = (d["ITEMS"] ?? []).map { raw in
            let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            return .init(label: parts.first ?? "", detail: parts.count > 1 ? parts[1] : "",
                         values: parts.count > 2 ? list([parts[2]]) : [],
                         number: kind == .figures ? (parts.count > 3 ? number(parts[3]) : nil) ?? (parts.count > 1 ? number(parts[1]) : nil) : nil)
        }
        return .init(kind: kind, title: first(d, "DIAGRAM TITLE"), columns: list(d["COLUMNS"] ?? []), items: items)
    }

    /// Items that are questions but got no answer in `questions(_:)`.
    static func unansweredQuestions(_ items: [String], answered: [ClassNotes.QA]) -> [String] {
        let have = Set(answered.map { $0.question.lowercased() })
        return items.compactMap { it -> String? in
            var q = it
            if q.uppercased().hasPrefix("Q:") { q = String(q.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            guard q.hasSuffix("?"), !q.contains("=>"), !have.contains(q.lowercased()) else { return nil }
            return q
        }
    }

    /// "question => answer" or Q:/A: pairs.
    static func questions(_ items: [String]) -> [ClassNotes.QA] {
        var out: [ClassNotes.QA] = []
        var pendingQ: String?
        for it in items {
            if let r = it.range(of: "=>") {
                let q = it[..<r.lowerBound].trimmingCharacters(in: .whitespaces), a = it[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !q.isEmpty && !a.isEmpty { out.append(.init(question: q, answer: a)) }
            } else if it.uppercased().hasPrefix("Q:") {
                pendingQ = String(it.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if it.uppercased().hasPrefix("A:"), let q = pendingQ {
                out.append(.init(question: q, answer: String(it.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
                pendingQ = nil
            } else if it.hasSuffix("?") {
                pendingQ = it
            } else if let q = pendingQ {
                out.append(.init(question: q, answer: it)); pendingQ = nil
            }
        }
        return out
    }
}

// MARK: - The passes

#if canImport(FoundationModels)
@available(macOS 26.0, *)
private struct Pipeline {
    var lines: [TranscriptSegment]
    let title: String
    let duration: Double
    let activity: [Double]
    /// The class has Arabic in it: ask for standard transliterations, then write them in Arabic script.
    let arabic: Bool
    let progress: @Sendable (NotesEngine.Phase) -> Void

    /// Lectures on religion, medicine, history or law can trip the default safety filter; these
    /// passes only rework the user's own recording, which is what this mode is for.
    private let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    func run() async throws -> ClassNotes {
        var lines = self.lines
        LanguageModelSession(model: model).prewarm()

        // Pass 1: understand.
        // Mechanical clean-up first (fillers, stutters): instant and certain, so the model only
        // has to touch lines that really need a human-level fix.
        for i in lines.indices where !TextScript.isRightToLeft(lines[i].text) { lines[i].text = NotesAssembly.preClean(lines[i].text) }
        let profile = try await understand(lines)
        for i in lines.indices { lines[i].text = NotesAssembly.apply(profile.corrections, to: lines[i].text) }
        let terms = profile.terms.joined(separator: ", ")
        let context = "Class: \(profile.subject) — \(profile.topic).\(terms.isEmpty ? "" : " Correct spellings of terms used in this class: \(terms).")"

        // Pass 2: clean.
        let cleanBudget = 1_000
        let cleanChunks = NotesAssembly.chunks(lines, budget: cleanBudget)
        for (n, r) in cleanChunks.enumerated() {
            try Task.checkCancellation()
            progress(.cleaning(Double(n) / Double(cleanChunks.count)))
            let answers = try await edit(lines, range: r, outputShare: 0.6, instructions: """
            You edit lecture transcripts made by speech recognition. \(context)
            Check each numbered line and fix it if needed:
            - fix words the recognizer misheard, using the subject and the terms above
            - fix punctuation, capital letters and sentence breaks
            - remove filler words (um, uh, you know, like, sort of), stutters and false starts
            - keep the speaker's meaning, order and wording; never summarise, explain, merge, split or add anything\(arabic ? "\n- write Arabic phrases in their standard English spelling, e.g. sallallahu alayhi wa sallam, subhanahu wa ta'ala, rahimahullah, radiallahu anhu, insha'Allah, jazakallahu khairan" : "")
            Keep markers like «A1» exactly as they are, in the same place. Write in the same language as the line.
            Answer only with the lines you changed, exactly as: number| edited line
            If no line needs a change, answer: none
            """)
            lines = NotesAssembly.merge(lines, range: r, answers: answers, keepUnanswered: true).lines
        }
        progress(.cleaning(1))

        // Pass 3: proofread the cleaned text with fresh eyes.
        let proofChunks = NotesAssembly.chunks(lines, budget: cleanBudget)
        for (n, r) in proofChunks.enumerated() {
            try Task.checkCancellation()
            progress(.proofreading(Double(n) / Double(proofChunks.count)))
            let answers = try await edit(lines, range: r, outputShare: 0.45, instructions: """
            You proofread a cleaned-up lecture transcript. \(context)
            Look for clear mistakes only: a word that doesn't fit the context (misheard), a term spelled differently
            from the list above, or grammar that breaks the meaning. Never shorten, summarise or add anything.
            Keep markers like «A1» exactly as they are.
            Answer only with the lines you corrected, exactly as: number| corrected line
            If every line is already right, answer: none
            """)
            lines = NotesAssembly.merge(lines, range: r, answers: answers, keepUnanswered: true).lines
        }
        progress(.proofreading(1))
        for i in lines.indices where !TextScript.isRightToLeft(lines[i].text) { lines[i].text = NotesAssembly.removeFillers(lines[i].text) }
        NotesAssembly.capitalizeSentences(&lines)
        if arabic {
            for i in lines.indices where !TextScript.isRightToLeft(lines[i].text) { lines[i].text = ArabicPhrases.apply(lines[i].text) }
        }

        // Pass 4: notes for each part, then the whole-class wrap-up.
        let noteChunks = NotesAssembly.sections(lines, starts: try await topicStarts(lines, context: context), budget: 1_500, minSeconds: 120)
        var sections: [ClassNotes.Section] = []
        for (n, r) in noteChunks.enumerated() {
            try Task.checkCancellation()
            progress(.writing(Double(n) / Double(noteChunks.count + 1)))
            sections.append(await notes(lines, range: r, context: context, part: n + 1, of: noteChunks.count))
        }
        progress(.writing(Double(noteChunks.count) / Double(noteChunks.count + 1)))
        let wrap = await wrapUp(sections, profile: profile)

        progress(.finishing)
        let glossary = NotesAssembly.dedupe(sections.flatMap(\.definitions))
        return ClassNotes(
            title: NotesAssembly.title(recording: title, suggested: profile.title, topic: profile.topic), subject: profile.subject, topic: profile.topic,
            overview: wrap.overview.isEmpty ? profile.overview : wrap.overview, createdAt: Date(), model: NotesEngine.modelName, duration: duration,
            sections: sections, takeaways: wrap.takeaways, glossary: glossary, reviewQuestions: wrap.questions,
            transcript: lines.map { .init(start: $0.start, text: $0.text, rtl: TextScript.isRightToLeft($0.text)) },
            stats: NotesAssembly.stats(lines: lines, duration: duration, activity: activity))
    }

    // MARK: Pass 1

    struct Profile {
        var subject = "", topic = "", title = "", overview = ""
        var terms: [String] = []
        var corrections: [NotesAssembly.Correction] = []
    }

    private func understand(_ lines: [TranscriptSegment]) async throws -> Profile {
        let parts = NotesAssembly.chunks(lines, budget: 2_000)
        var digests: [String] = []
        var candidates: [NotesAssembly.Correction] = [], terms: [String] = []
        for (n, r) in parts.enumerated() {
            try Task.checkCancellation()
            progress(.understanding(Double(n) / Double(parts.count + 1)))
            let text = r.map { NotesAssembly.readable(lines[$0]) }.joined(separator: " ")
            guard let reply = try await ask(maxTokens: 260, instructions: """
                You read raw lecture transcripts made by speech recognition, which mishears unusual words and names.
                Speech recognition turns unfamiliar terms into similar-sounding English words or odd spellings.
                Work out what is really being taught. Answer in exactly this format:
                SUMMARY: two or three sentences on what this part teaches
                TERMS: up to 8 key terms, names and titles, in their correct standard spelling, separated by semicolons
                CORRECTIONS:
                - misheard words => what the teacher really said (only clear mishearings, copied exactly from the text)
                """, prompt: "Part \(n + 1) of \(parts.count) of a class transcript:\n\n\(text)") else { continue }
            let d = NotesText.sections(reply, keys: ["SUMMARY", "TERMS", "CORRECTIONS"])
            candidates += NotesAssembly.candidateCorrections(d["CORRECTIONS"] ?? [], in: text)
            terms += NotesText.list(d["TERMS"] ?? [])
            let summary = d["SUMMARY"]?.joined(separator: " ") ?? ""
            if !summary.isEmpty { digests.append("Part \(n + 1): \(summary) Terms: \(NotesText.list(d["TERMS"] ?? []).joined(separator: ", "))") }
        }
        progress(.understanding(Double(parts.count) / Double(parts.count + 1)))
        var all = ""
        for d in digests where NotesAssembly.estimateTokens(all + d) < 2_200 { all += d + "\n" }
        let reply = try await ask(maxTokens: 700, instructions: """
            You understand classes from notes about their parts. Correct obvious speech-recognition misspellings of names and terms.
            Answer in exactly this format:
            SUBJECT: the academic subject, e.g. Biology, Islamic jurisprudence, Calculus
            TOPIC: the specific topic of this class in a few words
            TITLE: a clear, specific title for these class notes
            OVERVIEW: three or four sentences describing the whole class for a student
            """, prompt: "The recording is called “\(title)”. Here is what each part of the class covers:\n\n\(all.isEmpty ? "(no summary)" : all)")
        progress(.understanding(1))
        var profile = Profile(title: title)
        if let reply {
            let d = NotesText.sections(reply, keys: ["SUBJECT", "TOPIC", "TITLE", "OVERVIEW"])
            profile = Profile(subject: NotesText.first(d, "SUBJECT"), topic: NotesText.first(d, "TOPIC"), title: NotesText.first(d, "TITLE"),
                              overview: d["OVERVIEW"]?.joined(separator: " ") ?? "")
        }
        let source = lines.map(\.text).joined(separator: " ")
        var seenTerm = Set<String>()
        let grounded = terms.filter { source.range(of: $0, options: .caseInsensitive) != nil && seenTerm.insert($0.lowercased()).inserted }
        if !profile.subject.isEmpty, !grounded.isEmpty {
            // Once the subject is known the model can recognise its own vocabulary in a misspelling
            // ("Kawai" in a fiqh class is qawāʿid); a part read on its own rarely gives it that.
            let about = profile.topic.isEmpty ? profile.subject : "\(profile.subject) (\(profile.topic))"
            if let reply = try await ask(maxTokens: 40 + 14 * min(grounded.count, 30), instructions: """
                These words were written by speech recognition during a class on \(about). It spells unfamiliar terms of the subject
                as similar-sounding English words or odd spellings. For each word that is really a misspelled term of the subject,
                give the term in its usual English spelling. Leave out words that are already right.
                Answer one per line as: number| the correct term, or number| same
                """, prompt: grounded.prefix(30).enumerated().map { "\($0 + 1)| \($1)" }.joined(separator: "\n")) {
                let pairs = NotesAssembly.parseNumbered(reply).sorted { $0.key < $1.key }.compactMap { n, meant -> String? in
                    n >= 1 && n <= min(grounded.count, 30) && !NotesText.isNone(meant) && meant.lowercased() != "same" ? "\(grounded[n - 1]) => \(meant)" : nil
                }
                for c in NotesAssembly.candidateCorrections(pairs, in: source) where !candidates.contains(where: { $0.heard.lowercased() == c.heard.lowercased() }) {
                    candidates.append(c)
                }
            }
        }
        profile.corrections = try await verify(candidates, lines: lines, profile: profile)
        // Spelling hints for the clean-up: verified corrections, and terms that really occur.
        var seen = Set<String>()
        profile.terms = (profile.corrections.map(\.meant) + grounded).filter { seen.insert($0.lowercased()).inserted }.prefix(20).map { $0 }
        NotesEngine.log("corrections kept: \(profile.corrections.map { "\($0.heard)→\($0.meant)" }) of \(candidates.count)")
        return profile
    }

    /// Second opinion: each candidate fix is checked against the sentence it came from.
    private func verify(_ candidates: [NotesAssembly.Correction], lines: [TranscriptSegment], profile: Profile) async throws -> [NotesAssembly.Correction] {
        guard !candidates.isEmpty else { return [] }
        var kept: [NotesAssembly.Correction] = []
        for batch in stride(from: 0, to: candidates.count, by: 12).map({ Array(candidates[$0..<min($0 + 12, candidates.count)]) }) {
            let numbered = batch.enumerated().map { i, c -> String in
                let sentence = lines.first { $0.text.range(of: c.heard, options: .caseInsensitive) != nil }?.text ?? ""
                return "\(i + 1)| \"\(c.heard)\" → \"\(c.meant)\" in: \"\(NotesAssembly.readable(.init(start: 0, end: 0, text: sentence)))\""
            }.joined(separator: "\n")
            guard let reply = try await ask(maxTokens: 30 + 8 * batch.count, instructions: """
                Class: \(profile.subject) — \(profile.topic). Speech recognition may have misheard some words.
                For each numbered suggestion, decide whether the suggested words are really what the teacher said in that sentence
                (a misheard word sounds like the real one). Answer each as: number| yes or no
                """, prompt: numbered) else { continue }
            for (c, ok) in zip(batch, NotesAssembly.yesNo(reply, count: batch.count)) where ok == true { kept.append(c) }
        }
        return kept
    }

    // MARK: Passes 2 and 3

    /// Sends numbered lines, returns edited lines by number. Splits the chunk if it's too big.
    private func edit(_ lines: [TranscriptSegment], range r: Range<Int>, outputShare: Double = 1.0, instructions: String) async throws -> [Int: String] {
        let (prompt, index) = NotesAssembly.numbered(lines, range: r)
        guard !index.isEmpty else { return [:] }
        let started = Date()
        defer { NotesEngine.log("edit: \(String(format: "%.1f", Date().timeIntervalSince(started))) s for \(index.count) lines, \(prompt.count) chars") }
        do {
            let session = LanguageModelSession(model: model, instructions: instructions)
            // A cleaned line is never much longer than the original; capping the answer stops a
            // runaway, repeating reply in seconds instead of letting it fill the context window.
            let cap = Int(Double(NotesAssembly.estimateTokens(prompt)) * 1.35 * outputShare) + 60
            let reply = try await withRetry { try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.2, maximumResponseTokens: cap)) }
            if ProcessInfo.processInfo.environment["CR_NOTES_REPLIES"] != nil { NotesEngine.log("edit reply:\n\(reply.content)") }
            var answers: [Int: String] = [:]
            for (n, text) in NotesAssembly.parseNumbered(reply.content) { if let i = index[n] { answers[i] = text } }
            return answers
        } catch let e as LanguageModelSession.GenerationError {
            switch e {
            case .exceededContextWindowSize where r.count > 1:
                let mid = r.lowerBound + r.count / 2
                let a = try await edit(lines, range: r.lowerBound..<mid, outputShare: outputShare, instructions: instructions)
                let b = try await edit(lines, range: mid..<r.upperBound, outputShare: outputShare, instructions: instructions)
                return a.merging(b) { x, _ in x }
            case .unsupportedLanguageOrLocale:
                throw NotesEngine.Failure.unsupportedLanguage
            default:
                NotesEngine.log("edit failed: \(e)")
                return [:] // guardrails or a bad answer: these lines get the mechanical clean-up.
            }
        }
    }

    // MARK: Topics

    /// Line numbers where the teacher moves to a new topic, so sections follow the class.
    private func topicStarts(_ lines: [TranscriptSegment], context: String) async throws -> [Int] {
        var starts: [Int] = []
        // Lines shortened to their opening words: enough to spot a change of topic, cheap to read.
        let short = lines.map { l -> TranscriptSegment in
            var c = l
            c.text = NotesAssembly.readable(l).split(separator: " ").prefix(16).joined(separator: " ")
            return c
        }
        for r in NotesAssembly.chunks(short, budget: 2_200) {
            try Task.checkCancellation()
            let (prompt, index) = NotesAssembly.numbered(short, range: r)
            guard index.count > 3, let reply = try await ask(maxTokens: 120, instructions: """
                You divide a class transcript into its topics. \(context)
                Give the numbers of the lines where the teacher clearly starts a new topic or a new main point
                (not the first line). Answer in exactly this format:
                STARTS: number; number; number
                """, prompt: prompt) else { continue }
            let d = NotesText.sections(reply, keys: ["STARTS"])
            let proposed = NotesText.list(d["STARTS"] ?? []).compactMap { Int($0.filter(\.isNumber)) }.compactMap { index[$0] }
            // A list that marks a large share of lines (or a regular every-N pattern) isn't topic changes.
            guard NotesAssembly.plausibleTopicStarts(proposed, lineCount: index.count) else { continue }
            starts += proposed
            starts.append(r.lowerBound)
        }
        NotesEngine.log("topic starts: \(starts.sorted())")
        return starts
    }

    // MARK: Pass 4

    private func notes(_ lines: [TranscriptSegment], range r: Range<Int>, context: String, part: Int, of total: Int) async -> ClassNotes.Section {
        let start = lines[r.lowerBound].start
        let end = r.upperBound < lines.count ? lines[r.upperBound].start : max(duration, lines[r.upperBound - 1].end)
        let quotes = r.filter { TextScript.isRightToLeft(lines[$0].text) }.map { ClassNotes.Line(start: lines[$0].start, text: lines[$0].text, rtl: true) }
        let text = r.map { "[\(TranscriptFile.stamp(lines[$0].start))] \(NotesAssembly.readable(lines[$0]))" }.joined(separator: "\n")
        let reply = try? await ask(maxTokens: 1_000, instructions: """
            You write clear, accurate class notes for students. \(context)
            Use only what the teacher said. Write in the language of the transcript. Answer in exactly this format:
            HEADING: a short heading for this part, like a textbook section title
            SUMMARY: one or two sentences summarising this part
            POINTS:
            - a key point a student must remember, as a full sentence (2 to 6 points)
            DEFINITIONS:
            - term: meaning (only terms the teacher explained; write none if none)
            EXAMPLES:
            - an example the teacher actually gave (write none if none; never make one up)
            DIAGRAM: none, steps, comparison, timeline, hierarchy or figures (only if a diagram clearly helps)
            DIAGRAM TITLE: title of the diagram
            COLUMNS: for a comparison, the features compared, separated by semicolons
            ITEMS:
            - label | short detail | for a comparison, one value per column separated by semicolons | for figures, the number
            Steps are a process in order; hierarchy is the main idea first, then its parts; figures are numbers the teacher stated.
            """, prompt: "Part \(part) of \(total) of the class (timestamps in brackets):\n\n\(text)")
        let d = NotesText.sections((reply ?? nil) ?? "", keys: ["HEADING", "SUMMARY", "POINTS", "DEFINITIONS", "EXAMPLES", "DIAGRAM", "DIAGRAM TITLE", "COLUMNS", "ITEMS"])
        let source = r.map { lines[$0].text }.joined(separator: " ")
        let points = Array((d["POINTS"] ?? []).prefix(7))
        guard !points.isEmpty || !NotesText.first(d, "SUMMARY").isEmpty else {
            let first = lines[r].first { !TextScript.isRightToLeft($0.text) }?.text ?? ""
            return .init(heading: "Part \(part)", start: start, end: end, summary: String(first.prefix(220)),
                         points: [], definitions: [], examples: [], quotes: quotes, visual: nil)
        }
        let heading = NotesText.first(d, "HEADING")
        return .init(heading: heading.isEmpty ? "Part \(part)" : heading, start: start, end: end,
                     summary: d["SUMMARY"]?.joined(separator: " ") ?? "", points: points,
                     definitions: Array(NotesText.terms(d["DEFINITIONS"] ?? []).filter { source.range(of: $0.term, options: .caseInsensitive) != nil }.prefix(5)),
                     examples: Array((d["EXAMPLES"] ?? []).filter { NotesAssembly.grounded($0, in: source) }.prefix(3)), quotes: quotes,
                     visual: NotesAssembly.validVisual(NotesText.visual(d)).flatMap { NotesAssembly.groundedVisual($0, in: source) })
    }

    private func wrapUp(_ sections: [ClassNotes.Section], profile: Profile) async -> (overview: String, takeaways: [String], questions: [ClassNotes.QA]) {
        var body = ""
        for s in sections {
            let part = "## \(s.heading)\n\(s.summary)\n" + s.points.map { "- \($0)" }.joined(separator: "\n") + "\n"
            if NotesAssembly.estimateTokens(body + part) > 2_200 { break }
            body += part
        }
        let instructions = "You help students study. Class: \(profile.subject) — \(profile.topic). Use only the notes given."
        let reply = try? await ask(maxTokens: 1_000, instructions: instructions + """

            Answer in exactly this format:
            OVERVIEW: three or four sentences describing the whole class for a student who missed it
            TAKEAWAYS:
            - one of the most important takeaways of the whole class (4 to 7)
            QUESTIONS:
            - a review question that tests understanding => its short, correct answer (4 to 8)
            """, prompt: "Notes from the class:\n\n\(body)")
        let d = NotesText.sections((reply ?? nil) ?? "", keys: ["OVERVIEW", "TAKEAWAYS", "QUESTIONS", "KEY TAKEAWAYS", "REVIEW QUESTIONS"])
        let items = (d["QUESTIONS"] ?? []) + (d["REVIEW QUESTIONS"] ?? [])
        var questions = NotesText.questions(items)
        // Questions that came back without answers get answered in a second, short call.
        let open = NotesText.unansweredQuestions(items, answered: questions)
        if !open.isEmpty, questions.count < 4 {
            let numbered = open.prefix(8).enumerated().map { "\($0.offset + 1)| \($0.element)" }.joined(separator: "\n")
            if let r = try? await ask(maxTokens: 500, instructions: instructions + "\nAnswer each numbered question in one short, correct sentence, exactly as: number| answer",
                                      prompt: "Notes:\n\(body)\n\nQuestions:\n\(numbered)") {
                let answers = NotesAssembly.parseNumbered(r ?? "")
                for (i, q) in open.prefix(8).enumerated() { if let a = answers[i + 1] { questions.append(.init(question: q, answer: a)) } }
            }
        }
        let takeaways = (d["TAKEAWAYS"] ?? []) + (d["KEY TAKEAWAYS"] ?? [])
        return (d["OVERVIEW"]?.joined(separator: " ") ?? "", Array(takeaways.prefix(7)), Array(questions.prefix(8)))
    }

    // MARK: Model calls

    private func ask(maxTokens: Int, instructions: String, prompt: String) async throws -> String? {
        let started = Date()
        defer { NotesEngine.log("ask: \(String(format: "%.1f", Date().timeIntervalSince(started))) s for \(prompt.count) chars") }
        do {
            let session = LanguageModelSession(model: model, instructions: instructions)
            let reply = try await withRetry {
                try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.3, maximumResponseTokens: maxTokens))
            }.content
            if ProcessInfo.processInfo.environment["CR_NOTES_REPLIES"] != nil { NotesEngine.log("reply:\n\(reply)") }
            return reply
        } catch let e as LanguageModelSession.GenerationError {
            NotesEngine.log("ask failed: \(e)")
            if case .unsupportedLanguageOrLocale = e { throw NotesEngine.Failure.unsupportedLanguage }
            return nil
        }
    }

    /// The system may briefly rate-limit or be busy with another request: wait and try again.
    private func withRetry<T>(_ body: () async throws -> T) async throws -> T {
        var delay: UInt64 = 1_000_000_000
        for attempt in 0..<5 {
            do { return try await body() } catch let e as LanguageModelSession.GenerationError {
                switch e {
                case .rateLimited where attempt < 4, .concurrentRequests where attempt < 4:
                    try await Task.sleep(nanoseconds: delay)
                    delay *= 2
                default: throw e
                }
            }
        }
        return try await body()
    }
}
#endif

// MARK: - Queue

@MainActor @Observable
final class NotesCenter {
    enum Status: Equatable {
        case queued, working(NotesEngine.Phase), failed(String)
        var label: String {
            switch self {
            case .queued: return "Waiting to make notes…"
            case .working(let p): return p.label
            case .failed(let m): return m
            }
        }
        var isActive: Bool { if case .failed = self { return false }; return true }
    }

    private(set) var status: [URL: Status] = [:]
    private(set) var revision = 0
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var current: (url: URL, task: Task<Void, Never>)?
    @ObservationIgnored private var cache: [URL: (stamp: Date, notes: ClassNotes)] = [:]
    @ObservationIgnored private var lastTick = Date.distantPast

    var unavailableReason: String? { NotesEngine.unavailableReason }

    func make(_ url: URL) {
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
        guard let transcript = TranscriptFile.load(for: url) else {
            status[url] = .failed("Transcribe this recording first.")
            pump()
            return
        }
        status[url] = .working(.understanding(0))
        let title = url.deletingPathExtension().lastPathComponent
        let task = Task { [weak self] in
            do {
                let notes = try await NotesEngine.make(media: url, transcript: transcript, title: title,
                                                       arabicPhrases: UserDefaults.standard.string(forKey: "transcriptSecondLanguage")?.hasPrefix("ar") == true) { phase in
                    Task { @MainActor in
                        guard let self, self.status[url]?.isActive == true else { return }
                        if Date().timeIntervalSince(self.lastTick) < 0.2, phase != .finishing { return }
                        self.lastTick = Date()
                        self.status[url] = .working(phase)
                    }
                }
                guard let self else { return }
                if FileManager.default.fileExists(atPath: url.path) { try NotesFile.save(notes, for: url) }
                self.status[url] = nil
                self.cache[url] = nil
                self.revision += 1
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

    @ObservationIgnored private var cleanedCache: [URL: (stamp: Date, transcript: Transcript)] = [:]

    /// The cleaned-up transcript from the notes, built once per notes file (the transcript tab asks 4× a second).
    func cleanedTranscript(for url: URL, like raw: Transcript) -> Transcript? {
        guard let n = notes(for: url), let stamp = cache[url]?.stamp else { return nil }
        if let c = cleanedCache[url], c.stamp == stamp { return c.transcript }
        var segs = n.transcript.map { TranscriptSegment(start: $0.start, end: $0.start, text: $0.text) }
        for i in segs.indices { segs[i].end = i + 1 < segs.count ? segs[i + 1].start : max(n.duration, segs[i].start + 5) }
        let t = Transcript(title: raw.title, language: raw.language, createdAt: n.createdAt, segments: segs)
        cleanedCache[url] = (stamp, t)
        return t
    }

    func notes(for url: URL) -> ClassNotes? {
        let file = NotesFile.jsonURL(for: url)
        guard let mod = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            cache[url] = nil
            return nil
        }
        if let c = cache[url], c.stamp == mod { return c.notes }
        guard let n = NotesFile.load(for: url) else { return nil }
        cache[url] = (mod, n)
        return n
    }
}
