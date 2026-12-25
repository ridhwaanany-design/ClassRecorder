import Foundation
import os

enum Fmt {
    /// 75 → "01:15", 3725 → "1:02:05".
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.isFinite ? seconds : 0))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    /// 3725 → "1h 2m", 75 → "1m 15s", 9 → "9s".
    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int((seconds.isFinite ? seconds : 0).rounded()))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
        if m > 0 { return sec > 0 ? "\(m)m \(sec)s" : "\(m)m" }
        return "\(sec)s"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    static func bitrate(_ bps: Double) -> String {
        if bps >= 1_000_000 { return String(format: "%.1f Mbps", bps / 1_000_000) }
        return String(format: "%.0f kbps", bps / 1000)
    }

    /// Removes characters that are illegal or awkward in file names.
    static func sanitizeFilename(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters).union(.newlines)
        var cleaned = raw.components(separatedBy: illegal).joined(separator: "-")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 120 { cleaned = String(cleaned.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return cleaned
    }

    static let fileDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    static let listDate: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}

enum FileNaming {
    /// "Biology Week 4 2026-12-01 at 14.03.22.mov", or "Recording 2026-12-01 at …" without a title.
    static func baseName(title: String, date: Date) -> String {
        let t = Fmt.sanitizeFilename(title)
        let stamp = Fmt.fileDate.string(from: date)
        return t.isEmpty ? "Recording \(stamp)" : "\(t) \(stamp)"
    }

    /// First URL in `folder` named `base.ext`, `base 2.ext`, … that does not exist yet.
    static func uniqueURL(in folder: URL, base: String, ext: String) -> URL {
        let fm = FileManager.default
        var candidate = folder.appendingPathComponent(base).appendingPathExtension(ext)
        var n = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }

    static let inProgressPrefix = ".inprogress-"
}

enum DiskSpace {
    static func available(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        if let plain = values?.volumeAvailableCapacity { return Int64(plain) }
        return nil
    }
}

/// Writes outputs without ever destroying something that isn't ours: render into a temporary
/// sibling, then move it into place only once it's complete.
enum SafeOutput {
    enum Problem: LocalizedError {
        case isDirectory(String), sameAsSource
        var errorDescription: String? {
            switch self {
            case .isDirectory(let p): return "“\(p)” is a folder. Give a file name to save to."
            case .sameAsSource: return "The output can't be the recording itself. Use --replace to replace the original, or choose another name."
            }
        }
    }

    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let ra = a.resolvingSymlinksInPath().standardizedFileURL, rb = b.resolvingSymlinksInPath().standardizedFileURL
        if ra.path == rb.path { return true }
        let ka = (try? ra.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject
        let kb = (try? rb.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier as? NSObject
        return ka != nil && ka == kb // hard links
    }

    static func validate(destination: URL, source: URL?) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDir), isDir.boolValue {
            throw Problem.isDirectory(destination.path)
        }
        if let source, sameFile(source, destination) { throw Problem.sameAsSource }
    }

    /// Temporary files this process is writing right now.
    private static let inProgress = OSAllocatedUnfairLock(initialState: Set<URL>())

    static func temporary(for destination: URL) -> URL {
        let url = destination.deletingLastPathComponent()
            .appendingPathComponent(".partial-\(UUID().uuidString.prefix(8))-\(destination.lastPathComponent)")
        inProgress.withLock { _ = $0.insert(url) }
        return url
    }

    /// Removes a temporary file and the ".sb-…" scratch file AVFoundation writes beside it when a
    /// movie is optimized for network use. AVFoundation deletes that one lazily, so a command-line
    /// export that exits straight away left a hidden copy as big as the video.
    /// The temporary name is unique to one export, so nothing else can match.
    static func discard(_ temp: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: temp)
        let folder = temp.deletingLastPathComponent()
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(temp.lastPathComponent + ".sb-") {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
        inProgress.withLock { _ = $0.remove(temp) }
    }

    /// For a command stopped with Ctrl-C.
    static func discardAll() { inProgress.withLock { $0 }.forEach(discard) }

    /// Puts a finished file in place, replacing an existing regular file at the destination.
    /// Whatever happens, no temporary file is left.
    static func commit(_ temp: URL, to destination: URL) throws {
        defer { discard(temp) }
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: destination)
        }
    }
}
