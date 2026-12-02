import Foundation
@preconcurrency import AVFoundation
import CoreGraphics

/// What the recording captures.
enum CaptureMode: String, CaseIterable, Codable, Identifiable {
    case screen
    case screenAndCamera
    case camera
    case audioOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screen: return "Screen"
        case .screenAndCamera: return "Screen + Camera"
        case .camera: return "Camera"
        case .audioOnly: return "Audio Only"
        }
    }

    var subtitle: String {
        switch self {
        case .screen: return "Online classes, slides, Zoom"
        case .screenAndCamera: return "Screen with your face in a bubble"
        case .camera: return "In-person class via webcam or iPhone"
        case .audioOnly: return "Just the lecture audio"
        }
    }

    var symbol: String {
        switch self {
        case .screen: return "display"
        case .screenAndCamera: return "pip"
        case .camera: return "video.fill"
        case .audioOnly: return "waveform"
        }
    }

    var capturesScreen: Bool { self == .screen || self == .screenAndCamera }
    var showsCameraBubble: Bool { self == .screenAndCamera }
    var recordsCameraFrames: Bool { self == .camera }
    var usesCamera: Bool { self == .screenAndCamera || self == .camera }
    var hasVideo: Bool { self != .audioOnly }
}

enum ScreenSourceKind: String, Codable, CaseIterable, Identifiable {
    case display, window
    var id: String { rawValue }
    var title: String { self == .display ? "Entire Display" : "Single Window" }
}

enum ResolutionCap: String, Codable, CaseIterable, Identifiable {
    case native, p1440, p1080, p720
    var id: String { rawValue }
    var title: String {
        switch self {
        case .native: return "Native (sharpest)"
        case .p1440: return "1440p"
        case .p1080: return "1080p (Full HD)"
        case .p720: return "720p"
        }
    }
    var maxHeight: Int? {
        switch self {
        case .native: return nil
        case .p1440: return 1440
        case .p1080: return 1080
        case .p720: return 720
        }
    }
}

enum VideoCodecOption: String, Codable, CaseIterable, Identifiable {
    case hevc, h264
    var id: String { rawValue }
    var title: String { self == .hevc ? "HEVC (smaller files)" : "H.264 (most compatible)" }
    var shortTitle: String { self == .hevc ? "HEVC" : "H.264" }
    var avCodec: AVVideoCodecType { self == .hevc ? .hevc : .h264 }
}

enum QualityOption: String, Codable, CaseIterable, Identifiable {
    case high, standard, compact
    var id: String { rawValue }
    var title: String {
        switch self {
        case .high: return "High"
        case .standard: return "Standard"
        case .compact: return "Compact"
        }
    }
    /// Average encoded bits per pixel per frame (H.264 reference; HEVC is scaled down).
    var bitsPerPixel: Double {
        switch self {
        case .high: return 0.10
        case .standard: return 0.05
        case .compact: return 0.025
        }
    }
}

enum OutputContainer: String, Codable, CaseIterable, Identifiable {
    case mov, mp4
    var id: String { rawValue }
    var title: String { self == .mov ? "MOV (QuickTime)" : "MP4 (share anywhere)" }
    var fileType: AVFileType { self == .mov ? .mov : .mp4 }
    var fileExtension: String { rawValue }
}

enum BubbleSize: String, Codable, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var points: CGFloat {
        switch self {
        case .small: return 150
        case .medium: return 210
        case .large: return 290
        }
    }
}

/// Every knob of a recording. Persisted as JSON; decoding tolerates missing keys so
/// adding options never wipes a user's saved settings.
struct RecordingOptions: Codable, Equatable {
    var mode: CaptureMode = .screen
    var screenSource: ScreenSourceKind = .display
    var displayID: UInt32? = nil
    var windowID: UInt32? = nil
    var resolution: ResolutionCap = .native
    var frameRate: Int = 30
    var codec: VideoCodecOption = .hevc
    var quality: QualityOption = .standard
    var container: OutputContainer = .mov
    var micEnabled: Bool = true
    var micDeviceID: String? = nil
    var systemAudioEnabled: Bool = true
    var cameraDeviceID: String? = nil
    var showCursor: Bool = true
    var highlightClicks: Bool = false
    var mixAudioTracks: Bool = true
    var countdownSeconds: Int = 3
    var autoStopMinutes: Int = 0
    var bubbleSize: BubbleSize = .medium
    var title: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RecordingOptions()
        mode = (try? c.decodeIfPresent(CaptureMode.self, forKey: .mode)) ?? d.mode
        screenSource = (try? c.decodeIfPresent(ScreenSourceKind.self, forKey: .screenSource)) ?? d.screenSource
        displayID = try? c.decodeIfPresent(UInt32.self, forKey: .displayID)
        windowID = try? c.decodeIfPresent(UInt32.self, forKey: .windowID)
        resolution = (try? c.decodeIfPresent(ResolutionCap.self, forKey: .resolution)) ?? d.resolution
        frameRate = (try? c.decodeIfPresent(Int.self, forKey: .frameRate)) ?? d.frameRate
        codec = (try? c.decodeIfPresent(VideoCodecOption.self, forKey: .codec)) ?? d.codec
        quality = (try? c.decodeIfPresent(QualityOption.self, forKey: .quality)) ?? d.quality
        container = (try? c.decodeIfPresent(OutputContainer.self, forKey: .container)) ?? d.container
        micEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .micEnabled)) ?? d.micEnabled
        micDeviceID = try? c.decodeIfPresent(String.self, forKey: .micDeviceID)
        systemAudioEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .systemAudioEnabled)) ?? d.systemAudioEnabled
        cameraDeviceID = try? c.decodeIfPresent(String.self, forKey: .cameraDeviceID)
        showCursor = (try? c.decodeIfPresent(Bool.self, forKey: .showCursor)) ?? d.showCursor
        highlightClicks = (try? c.decodeIfPresent(Bool.self, forKey: .highlightClicks)) ?? d.highlightClicks
        mixAudioTracks = (try? c.decodeIfPresent(Bool.self, forKey: .mixAudioTracks)) ?? d.mixAudioTracks
        countdownSeconds = (try? c.decodeIfPresent(Int.self, forKey: .countdownSeconds)) ?? d.countdownSeconds
        autoStopMinutes = (try? c.decodeIfPresent(Int.self, forKey: .autoStopMinutes)) ?? d.autoStopMinutes
        bubbleSize = (try? c.decodeIfPresent(BubbleSize.self, forKey: .bubbleSize)) ?? d.bubbleSize
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? d.title
    }

    /// System audio is captured through ScreenCaptureKit, so it needs Screen Recording access.
    var needsScreenPermission: Bool { mode.capturesScreen || systemAudioEnabled }
    var needsCameraPermission: Bool { mode.usesCamera }
    var needsMicPermission: Bool { micEnabled }

    var audioTrackCount: Int { (micEnabled ? 1 : 0) + (systemAudioEnabled ? 1 : 0) }

    /// A short human summary, e.g. "Screen · Mic · System audio".
    var sourceSummary: String {
        var parts = [mode.title]
        if micEnabled { parts.append("Mic") }
        if systemAudioEnabled { parts.append("System audio") }
        return parts.joined(separator: " · ")
    }
}

/// Pure functions for sizes and bitrates, unit tested.
enum VideoMath {
    /// Round down to an even number (encoders need even dimensions), minimum 2.
    static func even(_ v: Double) -> Int { max(2, Int(v) & ~1) }

    /// Fit a source pixel size under an optional max height, preserving aspect ratio. Never upscales.
    static func outputSize(sourceWidth: Double, sourceHeight: Double, maxHeight: Int?) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else { return (2, 2) }
        var w = sourceWidth, h = sourceHeight
        if let maxH = maxHeight, h > Double(maxH) {
            let scale = Double(maxH) / h
            w *= scale
            h = Double(maxH)
        }
        return (even(w.rounded()), even(h.rounded()))
    }

    static func videoBitrate(width: Int, height: Int, fps: Int, codec: VideoCodecOption, quality: QualityOption) -> Int {
        let pixelsPerSecond = Double(width * height * max(fps, 1))
        var bps = pixelsPerSecond * quality.bitsPerPixel
        if codec == .hevc { bps *= 0.65 }
        return Int(min(max(bps, 600_000), 80_000_000))
    }

    static let audioBitratePerTrack = 128_000
    static let mixedAudioBitrate = 192_000

    /// Rough upper bound on file size for one hour of recording.
    static func bytesPerHour(videoBitrate: Int?, audioTracks: Int) -> Int64 {
        let audio = audioTracks > 0 ? (audioTracks > 1 ? mixedAudioBitrate : audioBitratePerTrack) : 0
        let total = Double((videoBitrate ?? 0) + audio)
        return Int64(total / 8.0 * 3600.0)
    }
}
