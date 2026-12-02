import AppKit
import ScreenCaptureKit
import CoreMedia

/// Wraps an SCStream. Video frames and system audio arrive on the shared media queue.
final class ScreenCaptureSource: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue: DispatchQueue
    private var stream: SCStream?

    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onSystemAudio: ((CMSampleBuffer) -> Void)?
    /// The stream stopped on its own (display unplugged, user clicked "Stop sharing", …).
    var onStopped: ((Error) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    func start(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if configuration.capturesAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        try await stream.startCapture()
        self.stream = stream
    }

    func update(filter: SCContentFilter) async {
        try? await stream?.updateContentFilter(filter)
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            // Only complete frames carry pixels; idle/blank frames are skipped.
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let rawStatus = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: rawStatus), status == .complete,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            onVideoFrame?(pixelBuffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        case .audio:
            onSystemAudio?(sampleBuffer)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStopped?(error)
    }
}

struct DisplayInfo: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int
    var label: String { "\(name) — \(pixelWidth)×\(pixelHeight)" }
}

struct WindowInfo: Identifiable, Hashable {
    let id: CGWindowID
    let title: String
    let appName: String
    let pixelWidth: Int
    let pixelHeight: Int
    var label: String { title.isEmpty ? appName : "\(appName) — \(title)" }
}

enum ScreenContent {
    enum ContentError: LocalizedError {
        case noDisplay
        case windowGone
        var errorDescription: String? {
            switch self {
            case .noDisplay: return "No display is available to record."
            case .windowGone: return "The selected window is no longer open. Pick another window or record the whole display."
            }
        }
    }

    static func fetch() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    @MainActor
    static func displays(in content: SCShareableContent) -> [DisplayInfo] {
        content.displays.map { d in
            let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID }
            let scale = screen?.backingScaleFactor ?? 2
            let name = screen?.localizedName ?? "Display \(d.displayID)"
            return DisplayInfo(id: d.displayID, name: name,
                               pixelWidth: Int(CGFloat(d.width) * scale), pixelHeight: Int(CGFloat(d.height) * scale))
        }
        .sorted { a, b in a.id == CGMainDisplayID() ? true : (b.id == CGMainDisplayID() ? false : a.id < b.id) }
    }

    static func windows(in content: SCShareableContent) -> [WindowInfo] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let hidden: Set<String> = ["com.apple.dock", "com.apple.WindowManager", "com.apple.controlcenter", "com.apple.notificationcenterui"]
        return content.windows.compactMap { w -> WindowInfo? in
            guard let app = w.owningApplication, app.processID != myPID, !hidden.contains(app.bundleIdentifier),
                  w.windowLayer == 0, w.frame.width >= 120, w.frame.height >= 80, w.isOnScreen else { return nil }
            return WindowInfo(id: w.windowID, title: w.title ?? "", appName: app.applicationName,
                              pixelWidth: Int(w.frame.width * 2), pixelHeight: Int(w.frame.height * 2))
        }
        .sorted { ($0.appName, $0.title) < ($1.appName, $1.title) }
    }

    /// Display capture hides every ClassRecorder window except the camera bubble,
    /// including windows opened later (popovers, alerts), because it excludes the app itself.
    static func makeFilter(options: RecordingOptions, content: SCShareableContent, exceptWindowIDs: [CGWindowID]) throws -> SCContentFilter {
        if options.mode.capturesScreen && options.screenSource == .window {
            guard let id = options.windowID, let window = content.windows.first(where: { $0.windowID == id }) else {
                throw ContentError.windowGone
            }
            return SCContentFilter(desktopIndependentWindow: window)
        }
        guard let display = content.displays.first(where: { $0.displayID == options.displayID })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else { throw ContentError.noDisplay }
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let me = content.applications.first(where: { $0.processID == myPID }) {
            let excepted = content.windows.filter { exceptWindowIDs.contains($0.windowID) }
            return SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: excepted)
        }
        return SCContentFilter(display: display, excludingWindows: [])
    }

    static func makeConfiguration(options: RecordingOptions, filter: SCContentFilter, videoWanted: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        if videoWanted {
            let scale = Double(filter.pointPixelScale)
            let size = VideoMath.outputSize(sourceWidth: filter.contentRect.width * scale,
                                            sourceHeight: filter.contentRect.height * scale,
                                            maxHeight: options.resolution.maxHeight)
            config.width = size.width
            config.height = size.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(options.frameRate, 1)))
            config.showsCursor = options.showCursor
            config.showMouseClicks = options.highlightClicks
            config.captureResolution = .best
            config.scalesToFit = true
            config.preservesAspectRatio = true
        } else {
            // Audio-only: ScreenCaptureKit still needs a video stream; keep it tiny and slow.
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            config.showsCursor = false
        }
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 6
        config.capturesAudio = options.systemAudioEnabled
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        return config
    }
}
