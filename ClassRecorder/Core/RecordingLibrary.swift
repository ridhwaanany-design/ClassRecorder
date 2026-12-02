import AppKit
@preconcurrency import AVFoundation

struct Recording: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let title: String
    let createdAt: Date
    let size: Int64
    let duration: Double
    let width: Int?
    let height: Int?
    let videoCodec: String?
    let frameRate: Double?
    let audioTracks: Int
    let bitrate: Double
    var hasTranscript = false
    var hasNotes = false

    var hasVideo: Bool { width != nil }
    var resolutionLabel: String? {
        guard let w = width, let h = height else { return nil }
        return "\(w)×\(h)"
    }
    var kindLabel: String { hasVideo ? "Video" : "Audio" }
    var fileExtension: String { url.pathExtension.uppercased() }
}

/// Media facts read from a file. Cached by path + size + modification date.
struct MediaInfo: Codable, Equatable {
    var duration: Double
    var width: Int?
    var height: Int?
    var codec: String?
    var frameRate: Double?
    var audioTracks: Int
    var bitrate: Double

    static func read(_ url: URL) async -> MediaInfo? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite else { return nil }
        let videos = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let audios = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var info = MediaInfo(duration: duration.seconds, audioTracks: audios.count, bitrate: 0)
        if let v = videos.first {
            if let size = try? await v.load(.naturalSize), let t = try? await v.load(.preferredTransform) {
                let r = CGRect(origin: .zero, size: size).applying(t)
                info.width = Int(abs(r.width).rounded())
                info.height = Int(abs(r.height).rounded())
            }
            info.frameRate = (try? await v.load(.nominalFrameRate)).map(Double.init)
            if let fmt = try? await v.load(.formatDescriptions).first {
                info.codec = Self.codecName(CMFormatDescriptionGetMediaSubType(fmt))
            }
        }
        var rate: Float = 0
        for t in videos + audios { rate += (try? await t.load(.estimatedDataRate)) ?? 0 }
        info.bitrate = Double(rate)
        return info
    }

    static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_HEVC: return "HEVC"
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_AppleProRes422: return "ProRes 422"
        default:
            let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
            return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
        }
    }
}

@MainActor @Observable
final class RecordingLibrary {
    enum SortOrder: String, CaseIterable, Identifiable {
        case newest, oldest, longest, largest, name
        var id: String { rawValue }
        var title: String {
            switch self {
            case .newest: return "Newest First"
            case .oldest: return "Oldest First"
            case .longest: return "Longest First"
            case .largest: return "Largest First"
            case .name: return "Name"
            }
        }
    }

    nonisolated static let mediaExtensions: Set<String> = ["mov", "mp4", "m4a", "m4v"]

    private(set) var recordings: [Recording] = []
    private(set) var isLoading = false
    private(set) var folder: URL
    var sortOrder: SortOrder = .newest { didSet { applySort() } }

    @ObservationIgnored private var cache: [String: MediaInfo] = [:]
    @ObservationIgnored private var cacheURL: URL
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRefresh: DispatchWorkItem?
    @ObservationIgnored private let thumbnails = NSCache<NSURL, NSImage>()

    init(folder: URL, cacheDirectory: URL? = nil) {
        self.folder = folder
        let support = cacheDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClassRecorder", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        cacheURL = support.appendingPathComponent("media-cache.json")
        if let data = try? Data(contentsOf: cacheURL), let c = try? JSONDecoder().decode([String: MediaInfo].self, from: data) {
            cache = c
        }
        startWatching()
    }

    var totalSize: Int64 { recordings.reduce(0) { $0 + $1.size } }
    var totalDuration: Double { recordings.reduce(0) { $0 + $1.duration } }

    func setFolder(_ url: URL) {
        folder = url
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        startWatching()
        refresh()
    }

    func recording(at url: URL) -> Recording? { recordings.first { $0.url == url } }

    // MARK: Scanning

    func refresh() {
        refreshTask?.cancel()
        isLoading = true
        let folder = self.folder
        let snapshot = cache
        refreshTask = Task { [weak self] in
            let (items, newCache) = await Self.scan(folder: folder, cache: snapshot)
            guard !Task.isCancelled, let self else { return }
            self.recordings = items
            self.cache = newCache
            self.applySort()
            self.isLoading = false
            self.saveCache()
        }
    }

    /// Await a full refresh (used by tests and right after saving a recording).
    func refreshNow() async {
        refreshTask?.cancel()
        let (items, newCache) = await Self.scan(folder: folder, cache: cache)
        recordings = items
        cache = newCache
        applySort()
        isLoading = false
        saveCache()
    }

    nonisolated static func scan(folder: URL, cache: [String: MediaInfo]) async -> ([Recording], [String: MediaInfo]) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return ([], cache)
        }
        var out: [Recording] = []
        var newCache: [String: MediaInfo] = [:]
        for url in urls where mediaExtensions.contains(url.pathExtension.lowercased()) {
            guard var v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            // A symlink to a recording counts as that recording.
            if v.isSymbolicLink == true, let r = try? url.resolvingSymlinksInPath().resourceValues(forKeys: Set(keys)) { v = r }
            guard v.isRegularFile == true else { continue }
            let size = Int64(v.fileSize ?? 0)
            let modified = v.contentModificationDate ?? .distantPast
            // Full path and millisecond time: two folders' "class.mp4" never share cached facts.
            let key = "\(url.standardizedFileURL.path)|\(size)|\(Int64(modified.timeIntervalSince1970 * 1000))"
            var info = cache[key]
            if info == nil { info = await MediaInfo.read(url) }
            guard let info else { continue }
            newCache[key] = info
            out.append(Recording(url: url, title: url.deletingPathExtension().lastPathComponent,
                                 createdAt: v.creationDate ?? modified, size: size, duration: info.duration,
                                 width: info.width, height: info.height, videoCodec: info.codec,
                                 frameRate: info.frameRate, audioTracks: info.audioTracks, bitrate: info.bitrate,
                                 hasTranscript: TranscriptFile.exists(for: url), hasNotes: NotesFile.exists(for: url)))
        }
        return (out, newCache)
    }

    private func applySort() {
        switch sortOrder {
        case .newest: recordings.sort { $0.createdAt > $1.createdAt }
        case .oldest: recordings.sort { $0.createdAt < $1.createdAt }
        case .longest: recordings.sort { $0.duration > $1.duration }
        case .largest: recordings.sort { $0.size > $1.size }
        case .name: recordings.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
    }

    private func saveCache() {
        if let data = try? JSONEncoder().encode(cache) { try? data.write(to: cacheURL, options: .atomic) }
    }

    private func startWatching() {
        watcher?.cancel()
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    // MARK: Actions

    enum LibraryError: LocalizedError {
        case emptyName, exists(String)
        var errorDescription: String? {
            switch self {
            case .emptyName: return "The name can't be empty."
            case .exists(let n): return "A recording named “\(n)” already exists."
            }
        }
    }

    @discardableResult
    func rename(_ recording: Recording, to newTitle: String) throws -> URL {
        let clean = Fmt.sanitizeFilename(newTitle)
        guard !clean.isEmpty else { throw LibraryError.emptyName }
        let dest = recording.url.deletingLastPathComponent().appendingPathComponent(clean).appendingPathExtension(recording.url.pathExtension)
        if dest == recording.url { return dest }
        if FileManager.default.fileExists(atPath: dest.path) { throw LibraryError.exists(clean) }
        try FileManager.default.moveItem(at: recording.url, to: dest)
        Sidecars.move(from: recording.url, to: dest)
        thumbnails.removeObject(forKey: recording.url as NSURL)
        if let i = recordings.firstIndex(of: recording) {
            let r = recording
            recordings[i] = Recording(url: dest, title: clean, createdAt: r.createdAt, size: r.size, duration: r.duration,
                                      width: r.width, height: r.height, videoCodec: r.videoCodec, frameRate: r.frameRate,
                                      audioTracks: r.audioTracks, bitrate: r.bitrate, hasTranscript: r.hasTranscript, hasNotes: r.hasNotes)
        }
        return dest
    }

    func moveToTrash(_ recording: Recording) throws {
        try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil)
        Sidecars.trash(for: recording.url)
        recordings.removeAll { $0.url == recording.url }
        thumbnails.removeObject(forKey: recording.url as NSURL)
    }

    func thumbnail(for recording: Recording) async -> NSImage? {
        guard recording.hasVideo else { return nil }
        if let cached = thumbnails.object(forKey: recording.url as NSURL) { return cached }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: recording.url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 300)
        let t = CMTime(seconds: min(1.0, recording.duration / 2), preferredTimescale: 600)
        guard let (cg, _) = try? await generator.image(at: t) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbnails.setObject(image, forKey: recording.url as NSURL)
        return image
    }
}
