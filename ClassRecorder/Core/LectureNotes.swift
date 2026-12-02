import Foundation

/// Class notes made from a transcript on this Mac. Saved as JSON (the source for every export)
/// plus a Markdown copy next to the recording.
struct ClassNotes: Codable, Equatable {
    var version = 1
    var title: String
    var subject: String
    var topic: String
    var overview: String
    var createdAt: Date
    var model: String
    var duration: Double
    var sections: [Section]
    var takeaways: [String]
    var glossary: [Term]
    var reviewQuestions: [QA]
    /// The cleaned-up transcript.
    var transcript: [Line]
    var stats: Stats

    struct Section: Codable, Equatable {
        var heading: String
        var start: Double
        var end: Double
        var summary: String
        var points: [String]
        var definitions: [Term]
        var examples: [String]
        /// Quotations in another script (e.g. Arabic verses) spoken in this section.
        var quotes: [Line]
        var visual: Visual?
    }

    struct Term: Codable, Equatable { var term: String; var meaning: String }
    struct QA: Codable, Equatable { var question: String; var answer: String }

    struct Line: Codable, Equatable {
        var start: Double
        var text: String
        var rtl: Bool
    }

    struct Visual: Codable, Equatable {
        enum Kind: String, Codable, CaseIterable { case steps, comparison, timeline, hierarchy, figures }
        var kind: Kind
        var title: String
        /// Column headings (comparison).
        var columns: [String]
        var items: [Item]
        struct Item: Codable, Equatable {
            var label: String
            var detail: String
            /// One value per column (comparison).
            var values: [String]
            /// A number to chart (figures).
            var number: Double?
        }
    }

    struct Stats: Codable, Equatable {
        var words: Int
        var wordsPerMinute: Double
        var quotes: Int
        /// How much talking happened across the class, 0…1 in equal time buckets.
        var activity: [Double]
    }
}

enum NotesFile {
    /// `Biology.mov` → `Biology.mov.notes.md` (extension kept so sidecars never collide).
    static func markdownURL(for media: URL) -> URL {
        media.appendingPathExtension("notes").appendingPathExtension("md")
    }

    /// Hidden next to the recordings so the folder stays tidy.
    static func jsonURL(for media: URL) -> URL {
        media.deletingLastPathComponent().appendingPathComponent(".classrecorder", isDirectory: true)
            .appendingPathComponent(media.lastPathComponent + ".notes.json")
    }

    static func exists(for media: URL) -> Bool { FileManager.default.fileExists(atPath: jsonURL(for: media).path) }

    static func load(for media: URL) -> ClassNotes? {
        guard let data = try? Data(contentsOf: jsonURL(for: media)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ClassNotes.self, from: data)
    }

    static func save(_ notes: ClassNotes, for media: URL) throws {
        let json = jsonURL(for: media)
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(notes).write(to: json, options: .atomic)
        try NotesRenderer.markdown(notes).write(to: markdownURL(for: media), atomically: true, encoding: .utf8)
    }

    /// Files that can be attached when sharing.
    static func exportables(for media: URL) -> [(title: String, url: URL)] {
        var out: [(String, URL)] = []
        let md = markdownURL(for: media), tx = TranscriptFile.url(for: media)
        if FileManager.default.fileExists(atPath: md.path) { out.append(("Class Notes (Markdown)", md)) }
        if FileManager.default.fileExists(atPath: tx.path) { out.append(("Transcript", tx)) }
        return out
    }
}

/// Every file that belongs to a recording, so renames and deletes keep them together.
enum Sidecars {
    static func urls(for media: URL) -> [URL] {
        [TranscriptFile.url(for: media), TranscriptFile.timingURL(for: media), NotesFile.markdownURL(for: media), NotesFile.jsonURL(for: media)]
    }

    static func move(from old: URL, to new: URL) {
        let fm = FileManager.default
        for (a, b) in zip(urls(for: old), urls(for: new)) where fm.fileExists(atPath: a.path) {
            try? fm.removeItem(at: b)
            try? fm.moveItem(at: a, to: b)
        }
    }

    static func trash(for media: URL) {
        for u in urls(for: media) where FileManager.default.fileExists(atPath: u.path) {
            try? FileManager.default.trashItem(at: u, resultingItemURL: nil)
        }
    }
}

// MARK: - Rendering

enum NotesRenderer {
    static func clock(_ t: Double) -> String {
        let s = TranscriptFile.safeSeconds(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private static let longDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return f
    }()

    // MARK: Markdown

    static func markdown(_ n: ClassNotes, includeTranscript: Bool = true) -> String {
        var md = "# \(n.title)\n\n"
        md += "*\([n.subject, n.topic].filter { !$0.isEmpty }.joined(separator: " · "))*  \n"
        md += "\(longDate.string(from: n.createdAt)) · \(Fmt.duration(n.duration)) · \(n.stats.words) words\n\n"
        if !n.overview.isEmpty { md += "> \(n.overview)\n\n" }

        if !n.takeaways.isEmpty {
            md += "## Key takeaways\n\n" + n.takeaways.map { "- \($0)" }.joined(separator: "\n") + "\n\n"
        }
        md += "## Contents\n\n"
        for (i, s) in n.sections.enumerated() { md += "\(i + 1). \(s.heading) — `\(clock(s.start))`\n" }
        md += "\n"

        for (i, s) in n.sections.enumerated() {
            md += "## \(i + 1). \(s.heading)\n\n`\(clock(s.start))–\(clock(s.end))`\n\n"
            if !s.summary.isEmpty { md += "\(s.summary)\n\n" }
            if !s.points.isEmpty { md += s.points.map { "- \($0)" }.joined(separator: "\n") + "\n\n" }
            for q in s.quotes { md += "> <div dir=\"rtl\">\(q.text)</div>\n>\n> — `\(clock(q.start))`\n\n" }
            if !s.definitions.isEmpty {
                md += s.definitions.map { "**\($0.term)** — \($0.meaning)" }.joined(separator: "  \n") + "\n\n"
            }
            if !s.examples.isEmpty { md += "*Examples:* " + s.examples.joined(separator: "; ") + "\n\n" }
            if let v = s.visual { md += markdown(v) + "\n" }
        }

        if !n.reviewQuestions.isEmpty {
            md += "## Review questions\n\n"
            for (i, q) in n.reviewQuestions.enumerated() {
                md += "\(i + 1). **\(q.question)**\n   <details><summary>Answer</summary>\(q.answer)</details>\n"
            }
            md += "\n"
        }
        if !n.glossary.isEmpty {
            md += "## Glossary\n\n| Term | Meaning |\n|---|---|\n"
            md += n.glossary.map { "| \(cell($0.term)) | \(cell($0.meaning)) |" }.joined(separator: "\n") + "\n\n"
        }
        if includeTranscript && !n.transcript.isEmpty {
            md += "## Transcript\n\n"
            for l in n.transcript {
                md += l.rtl ? "`\(clock(l.start))` <span dir=\"rtl\">\(l.text)</span>  \n" : "`\(clock(l.start))` \(l.text)  \n"
            }
            md += "\n"
        }
        md += "---\n*Notes made on this Mac by ClassRecorder with Apple Intelligence. Nothing was uploaded.*\n"
        return md
    }

    private static func cell(_ s: String) -> String { s.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }
    private static func mermaidLabel(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ") + "\""
    }

    static func markdown(_ v: ClassNotes.Visual) -> String {
        var md = "**\(v.title)**\n\n"
        switch v.kind {
        case .steps:
            md += "```mermaid\nflowchart TD\n"
            for (i, it) in v.items.enumerated() {
                md += "  S\(i)[\(mermaidLabel(it.label))]\n"
                if i > 0 { md += "  S\(i - 1) --> S\(i)\n" }
            }
            md += "```\n\n" + v.items.enumerated().map { "\($0 + 1). **\($1.label)**" + ($1.detail.isEmpty ? "" : " — \($1.detail)") }.joined(separator: "\n") + "\n"
        case .hierarchy:
            guard let root = v.items.first else { return md }
            md += "```mermaid\nflowchart TD\n  R[\(mermaidLabel(root.label))]\n"
            for (i, it) in v.items.dropFirst().enumerated() { md += "  R --> C\(i)[\(mermaidLabel(it.label))]\n" }
            md += "```\n\n- **\(root.label)**\n" + v.items.dropFirst().map { "  - \($0.label)" + ($0.detail.isEmpty ? "" : " — \($0.detail)") }.joined(separator: "\n") + "\n"
        case .timeline:
            md += v.items.map { "- **\($0.label)** — \($0.detail)" }.joined(separator: "\n") + "\n"
        case .comparison:
            let cols = v.columns.isEmpty ? ["Details"] : v.columns
            md += "| | " + cols.map(cell).joined(separator: " | ") + " |\n|---|" + cols.map { _ in "---" }.joined(separator: "|") + "|\n"
            for it in v.items {
                let vals = (0..<cols.count).map { $0 < it.values.count ? it.values[$0] : (cols.count == 1 ? it.detail : "") }
                md += "| **\(cell(it.label))** | " + vals.map(cell).joined(separator: " | ") + " |\n"
            }
        case .figures:
            md += "| | Value |\n|---|---|\n" + v.items.map { "| \(cell($0.label)) | \($0.number.map { fmtNumber($0) } ?? $0.detail) |" }.joined(separator: "\n") + "\n"
        }
        return md
    }

    static func fmtNumber(_ x: Double) -> String {
        x == x.rounded() && abs(x) < 1e15 ? String(Int(x)) : String(format: "%.2f", x)
    }

    // MARK: HTML (in-app view and PDF)

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static let palette = ["#5e5ce6", "#0a84ff", "#30b0c7", "#34c759", "#ff9f0a", "#ff6482", "#bf5af2", "#ac8e68"]

    /// `interactive`: timestamps become links (`seek:<seconds>`) the app intercepts to jump the player.
    static func html(_ n: ClassNotes, interactive: Bool, includeTranscript: Bool = true) -> String {
        func t(_ s: Double) -> String {
            interactive ? "<a class=\"ts\" href=\"seek:\(TranscriptFile.safeSeconds(s))\">\(clock(s))</a>" : "<span class=\"ts\">\(clock(s))</span>"
        }
        var h = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>\(esc(n.title))</title><style>\(css)</style></head><body><main>"
        h += "<header class=\"cover\"><div class=\"eyebrow\">\(esc([n.subject, n.topic].filter { !$0.isEmpty }.joined(separator: " · ")))</div>"
        h += "<h1>\(esc(n.title))</h1>"
        h += "<div class=\"meta\"><span>\(esc(longDate.string(from: n.createdAt)))</span><span>\(esc(Fmt.duration(n.duration)))</span>"
        h += "<span>\(n.stats.words.formatted()) words</span><span>\(Int(n.stats.wordsPerMinute)) words/min</span>"
        if n.stats.quotes > 0 { h += "<span>\(n.stats.quotes) quotation\(n.stats.quotes == 1 ? "" : "s")</span>" }
        h += "</div>"
        if !n.overview.isEmpty { h += "<p class=\"overview\">\(esc(n.overview))</p>" }
        h += "</header>"

        // Lecture map: where the time went, straight from the timestamps.
        if n.duration > 0, !n.sections.isEmpty {
            h += "<section class=\"card map\"><h2 class=\"small\">Lecture map</h2><div class=\"bar\">"
            for (i, s) in n.sections.enumerated() {
                let w = max(0.5, (s.end - s.start) / n.duration * 100)
                h += "<div style=\"width:\(String(format: "%.2f", w))%;background:\(palette[i % palette.count])\" title=\"\(esc(s.heading))\"></div>"
            }
            h += "</div>"
            if n.stats.activity.count > 1 { h += activitySVG(n.stats.activity) }
            h += "<ol class=\"legend\">"
            for (i, s) in n.sections.enumerated() {
                h += "<li><i style=\"background:\(palette[i % palette.count])\"></i><a href=\"#s\(i + 1)\">\(esc(s.heading))</a> \(t(s.start)) <small>\(Fmt.duration(s.end - s.start))</small></li>"
            }
            h += "</ol></section>"
        }

        if !n.takeaways.isEmpty {
            h += "<section class=\"card takeaways\"><h2 class=\"small\">Key takeaways</h2><ul>"
            h += n.takeaways.map { "<li>\(esc($0))</li>" }.joined()
            h += "</ul></section>"
        }

        for (i, s) in n.sections.enumerated() {
            let color = palette[i % palette.count]
            h += "<section class=\"sec\" id=\"s\(i + 1)\" style=\"--c:\(color)\"><div class=\"sechead\"><span class=\"num\">\(i + 1)</span><h2>\(esc(s.heading))</h2>\(t(s.start))</div>"
            if !s.summary.isEmpty { h += "<p class=\"summary\">\(esc(s.summary))</p>" }
            if !s.points.isEmpty { h += "<ul class=\"points\">" + s.points.map { "<li>\(esc($0))</li>" }.joined() + "</ul>" }
            for q in s.quotes {
                h += "<blockquote class=\"quote\" dir=\"rtl\" lang=\"ar\"><p>\(esc(q.text))</p><footer dir=\"ltr\">\(t(q.start))</footer></blockquote>"
            }
            if !s.definitions.isEmpty {
                h += "<dl class=\"defs\">" + s.definitions.map { "<div><dt>\(esc($0.term))</dt><dd>\(esc($0.meaning))</dd></div>" }.joined() + "</dl>"
            }
            if !s.examples.isEmpty {
                h += "<div class=\"examples\"><b>Examples</b><ul>" + s.examples.map { "<li>\(esc($0))</li>" }.joined() + "</ul></div>"
            }
            if let v = s.visual { h += visualHTML(v, color: color) }
            h += "</section>"
        }

        if !n.reviewQuestions.isEmpty {
            h += "<section class=\"card review\"><h2>Review questions</h2><ol>"
            for q in n.reviewQuestions {
                h += "<li><p class=\"q\">\(esc(q.question))</p><details><summary>Show answer</summary><p>\(esc(q.answer))</p></details><p class=\"a print\">\(esc(q.answer))</p></li>"
            }
            h += "</ol></section>"
        }
        if !n.glossary.isEmpty {
            h += "<section class=\"card\"><h2>Glossary</h2><table class=\"glossary\">"
            h += n.glossary.map { "<tr><th>\(esc($0.term))</th><td>\(esc($0.meaning))</td></tr>" }.joined()
            h += "</table></section>"
        }
        if includeTranscript && !n.transcript.isEmpty {
            h += "<section class=\"transcript\"><h2>Transcript</h2>"
            for l in n.transcript {
                h += l.rtl ? "<p class=\"rtl\">\(t(l.start)) <span dir=\"rtl\" lang=\"ar\">\(esc(l.text))</span></p>" : "<p>\(t(l.start)) \(esc(l.text))</p>"
            }
            h += "</section>"
        }
        h += "<footer class=\"foot\">Notes made on this Mac by ClassRecorder with Apple Intelligence. Nothing was uploaded.</footer>"
        h += "</main></body></html>"
        return h
    }

    static func activitySVG(_ a: [Double]) -> String {
        let w = 1000.0, hgt = 60.0
        let step = w / Double(max(1, a.count - 1))
        var pts = "0,\(hgt)"
        for (i, v) in a.enumerated() { pts += " \(String(format: "%.1f", Double(i) * step)),\(String(format: "%.1f", hgt - min(1, max(0, v)) * (hgt - 4)))" }
        pts += " \(w),\(hgt)"
        return "<svg class=\"activity\" viewBox=\"0 0 \(Int(w)) \(Int(hgt))\" preserveAspectRatio=\"none\" aria-label=\"Speaking activity across the class\"><polygon points=\"\(pts)\"/></svg><div class=\"caption\">Speaking activity across the class</div>"
    }

    static func visualHTML(_ v: ClassNotes.Visual, color: String) -> String {
        var h = "<figure class=\"visual \(v.kind.rawValue)\"><figcaption>\(esc(v.title))</figcaption>"
        switch v.kind {
        case .steps:
            h += "<ol class=\"flow\">" + v.items.map { "<li><b>\(esc($0.label))</b>\($0.detail.isEmpty ? "" : "<span>\(esc($0.detail))</span>")</li>" }.joined() + "</ol>"
        case .timeline:
            h += "<ol class=\"tline\">" + v.items.map { "<li><b>\(esc($0.label))</b><span>\(esc($0.detail))</span></li>" }.joined() + "</ol>"
        case .hierarchy:
            if let root = v.items.first {
                h += "<div class=\"tree\"><div class=\"root\">\(esc(root.label))</div><div class=\"kids\">"
                h += v.items.dropFirst().map { "<div><b>\(esc($0.label))</b>\($0.detail.isEmpty ? "" : "<span>\(esc($0.detail))</span>")</div>" }.joined()
                h += "</div></div>"
            }
        case .comparison:
            let cols = v.columns.isEmpty ? ["Details"] : v.columns
            h += "<table class=\"compare\"><tr><th></th>" + cols.map { "<th>\(esc($0))</th>" }.joined() + "</tr>"
            for it in v.items {
                let vals = (0..<cols.count).map { $0 < it.values.count ? it.values[$0] : (cols.count == 1 ? it.detail : "") }
                h += "<tr><th>\(esc(it.label))</th>" + vals.map { "<td>\(esc($0))</td>" }.joined() + "</tr>"
            }
            h += "</table>"
        case .figures:
            let nums = v.items.compactMap(\.number)
            let top = max(nums.map(abs).max() ?? 1, 1e-9)
            h += "<div class=\"bars\">"
            for it in v.items {
                let pct = it.number.map { abs($0) / top * 100 } ?? 0
                h += "<div class=\"row\"><span class=\"lbl\">\(esc(it.label))</span><span class=\"track\"><i style=\"width:\(String(format: "%.1f", pct))%\"></i></span><span class=\"val\">\(esc(it.number.map { fmtNumber($0) } ?? it.detail))</span></div>"
            }
            h += "</div>"
        }
        return h + "</figure>"
    }

    static let css = """
    :root { --ink:#1d1d1f; --muted:#6e6e73; --line:rgba(0,0,0,.09); --card:#f5f5f7; --accent:#5e5ce6; --bg:#fff; }
    @media (prefers-color-scheme: dark) { :root { --ink:#f5f5f7; --muted:#a1a1a6; --line:rgba(255,255,255,.12); --card:#1c1c1e; --bg:#141416; } }
    * { box-sizing: border-box; }
    html { background: var(--bg); }
    body { margin: 0; color: var(--ink); font: 15px/1.6 -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif; -webkit-font-smoothing: antialiased; }
    main { max-width: 780px; margin: 0 auto; padding: 36px 32px 60px; }
    h1, h2 { font-family: ui-serif, "New York", Georgia, serif; letter-spacing: -.01em; }
    h1 { font-size: 34px; line-height: 1.15; margin: 6px 0 10px; }
    h2 { font-size: 21px; margin: 0; }
    h2.small { font: 600 12px -apple-system, sans-serif; text-transform: uppercase; letter-spacing: .08em; color: var(--muted); margin-bottom: 12px; }
    .eyebrow { color: var(--accent); font-weight: 600; font-size: 13px; text-transform: uppercase; letter-spacing: .07em; }
    .meta { display: flex; flex-wrap: wrap; gap: 6px 16px; color: var(--muted); font-size: 13px; }
    .overview { font-size: 17px; line-height: 1.55; margin: 18px 0 0; padding: 16px 18px; border-radius: 14px; background: color-mix(in srgb, var(--accent) 9%, transparent); border-left: 4px solid var(--accent); }
    .cover { padding-bottom: 22px; border-bottom: 1px solid var(--line); margin-bottom: 22px; }
    .card { background: var(--card); border-radius: 16px; padding: 18px 20px; margin: 18px 0; break-inside: avoid; }
    .map .bar { display: flex; height: 16px; border-radius: 8px; overflow: hidden; gap: 2px; }
    .map .bar div { height: 100%; }
    .activity { width: 100%; height: 44px; margin-top: 10px; display: block; }
    .activity polygon { fill: color-mix(in srgb, var(--accent) 30%, transparent); stroke: var(--accent); stroke-width: 1.5; vector-effect: non-scaling-stroke; }
    .caption { font-size: 11px; color: var(--muted); margin-top: 2px; }
    .legend { list-style: none; padding: 0; margin: 14px 0 0; columns: 2; column-gap: 24px; font-size: 13px; }
    .legend li { break-inside: avoid; margin: 0 0 6px; display: flex; align-items: baseline; gap: 7px; }
    .legend i { width: 10px; height: 10px; border-radius: 3px; flex: none; transform: translateY(1px); }
    .legend a { color: inherit; text-decoration: none; }
    .legend small { color: var(--muted); margin-left: auto; white-space: nowrap; }
    .takeaways ul { margin: 0; padding-left: 20px; }
    .takeaways li { margin: 4px 0; font-weight: 500; }
    .sec { margin: 34px 0; padding-left: 16px; border-left: 3px solid var(--c); }
    .sechead { display: flex; align-items: center; gap: 10px; break-after: avoid; }
    .sechead h2 { flex: 1; }
    .num { width: 26px; height: 26px; border-radius: 50%; background: var(--c); color: #fff; display: grid; place-items: center; font: 600 13px -apple-system, sans-serif; flex: none; }
    .ts { font: 500 12px ui-monospace, "SF Mono", Menlo, monospace; color: var(--accent); background: color-mix(in srgb, var(--accent) 10%, transparent); padding: 2px 7px; border-radius: 6px; text-decoration: none; white-space: nowrap; }
    a.ts:hover { background: color-mix(in srgb, var(--accent) 22%, transparent); }
    .summary { color: var(--muted); margin: 10px 0; }
    .points { padding-left: 20px; margin: 8px 0; }
    .points li { margin: 5px 0; }
    .quote { margin: 14px 0; padding: 14px 18px; border-radius: 14px; background: var(--card); border-right: 4px solid var(--c); font: 22px/1.9 "Geeza Pro", "Damascus", "Noto Naskh Arabic", serif; break-inside: avoid; }
    .quote p { margin: 0; }
    .quote footer { margin-top: 6px; text-align: left; }
    .defs { display: grid; gap: 8px; margin: 12px 0; }
    .defs div { padding: 10px 14px; border-radius: 12px; border: 1px solid var(--line); break-inside: avoid; }
    .defs dt { font-weight: 600; }
    .defs dd { margin: 2px 0 0; color: var(--muted); }
    .examples { margin: 12px 0; font-size: 14px; }
    .examples ul { margin: 4px 0; padding-left: 20px; }
    figure.visual { margin: 16px 0; padding: 16px 18px; border-radius: 16px; background: var(--card); break-inside: avoid; }
    figcaption { font-weight: 600; margin-bottom: 12px; }
    .flow { list-style: none; padding: 0; margin: 0; counter-reset: step; }
    .flow li { position: relative; padding: 10px 14px 10px 46px; border-radius: 12px; background: var(--bg); border: 1px solid var(--line); margin-bottom: 18px; counter-increment: step; }
    .flow li::before { content: counter(step); position: absolute; left: 12px; top: 10px; width: 24px; height: 24px; border-radius: 50%; background: var(--c, var(--accent)); color: #fff; display: grid; place-items: center; font-size: 12px; font-weight: 700; }
    .flow li:not(:last-child)::after { content: ""; position: absolute; left: 50%; bottom: -15px; border: 6px solid transparent; border-top: 8px solid var(--muted); transform: translateX(-50%); }
    .flow span, .tline span, .kids span { display: block; color: var(--muted); font-size: 13px; }
    .tline { list-style: none; margin: 0; padding: 0 0 0 18px; border-left: 2px solid var(--c, var(--accent)); }
    .tline li { position: relative; margin: 0 0 12px; padding-left: 8px; }
    .tline li::before { content: ""; position: absolute; left: -26px; top: 6px; width: 12px; height: 12px; border-radius: 50%; background: var(--bg); border: 3px solid var(--c, var(--accent)); }
    .tree .root { margin: 0 auto 14px; width: fit-content; padding: 8px 16px; border-radius: 12px; background: var(--c, var(--accent)); color: #fff; font-weight: 600; }
    .tree .kids { display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 10px; }
    .tree .kids div { padding: 10px 12px; border-radius: 12px; background: var(--bg); border: 1px solid var(--line); border-top: 3px solid var(--c, var(--accent)); }
    table { border-collapse: collapse; width: 100%; font-size: 14px; }
    th, td { text-align: left; vertical-align: top; padding: 8px 10px; border-bottom: 1px solid var(--line); }
    .compare tr:first-child th { color: var(--muted); font-size: 12px; text-transform: uppercase; letter-spacing: .05em; }
    .bars .row { display: grid; grid-template-columns: minmax(90px, 30%) 1fr auto; gap: 10px; align-items: center; margin: 6px 0; font-size: 14px; }
    .bars .track { height: 12px; border-radius: 6px; background: color-mix(in srgb, var(--c, var(--accent)) 14%, transparent); overflow: hidden; }
    .bars .track i { display: block; height: 100%; border-radius: 6px; background: var(--c, var(--accent)); }
    .bars .val { font-variant-numeric: tabular-nums; font-weight: 600; }
    .review ol { padding-left: 20px; margin: 10px 0 0; }
    .review li { margin: 0 0 12px; }
    .review .q { margin: 0; font-weight: 600; }
    .review details summary { color: var(--accent); cursor: pointer; font-size: 13px; }
    .review .print { display: none; }
    .glossary th { width: 34%; }
    .transcript { margin-top: 40px; }
    .transcript h2 { margin-bottom: 12px; }
    .transcript p { margin: 0 0 8px; font-size: 14px; }
    .transcript .rtl span { font: 19px/1.8 "Geeza Pro", "Damascus", serif; }
    .foot { margin-top: 40px; padding-top: 14px; border-top: 1px solid var(--line); color: var(--muted); font-size: 12px; }
    @media print {
      :root { --ink:#1d1d1f; --muted:#5e5e63; --line:rgba(0,0,0,.12); --card:#f4f4f7; --bg:#fff; }
      main { max-width: none; padding: 0; }
      .review details { display: none; }
      .review .print { display: block; color: var(--muted); margin: 2px 0 0; }
      .transcript { break-before: page; }
      .sec { break-inside: auto; }
      a { color: inherit; }
    }
    """
}
