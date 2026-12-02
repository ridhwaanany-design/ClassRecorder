import SwiftUI
@preconcurrency import AVFoundation
import AVKit

/// Horizontal audio meter: green → yellow → red, with a peak tick.
struct LevelMeter: View {
    var level: AudioUtils.Level
    var height: CGFloat = 8

    private func fraction(_ db: Float) -> CGFloat {
        CGFloat(min(max((db + 60) / 60, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .frame(width: geo.size.width)
                    .mask(alignment: .leading) {
                        Capsule().frame(width: geo.size.width * fraction(level.rmsDB + 6))
                    }
                Rectangle()
                    .fill(Color.primary.opacity(0.6))
                    .frame(width: 2)
                    .offset(x: max(0, geo.size.width * fraction(level.peakDB) - 2))
                    .opacity(level.peakDB > -60 ? 1 : 0)
            }
        }
        .frame(height: height)
        .animation(.linear(duration: 0.12), value: level)
        .accessibilityLabel("Audio level")
        .accessibilityValue(level.peakDB > -60 ? "\(Int(level.peakDB)) decibels" : "silent")
    }
}

/// Pulsing red dot.
struct RecordingDot: View {
    var paused = false
    var size: CGFloat = 12
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(paused ? Color.orange : Color.red)
            .frame(width: size, height: size)
            .opacity(paused ? 1 : (pulse ? 0.35 : 1))
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            }
    }
}

/// Live mic meter before a recording starts, so you can check the mic works.
@MainActor @Observable
final class MicMonitor {
    static let shared = MicMonitor()
    private(set) var level = AudioUtils.Level.silent
    private(set) var deviceName: String?
    @ObservationIgnored private var session: AVCaptureSession?
    @ObservationIgnored private var delegate: Delegate?
    @ObservationIgnored private var deviceID: String?
    @ObservationIgnored private var users = 0

    private final class Delegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        var onLevel: ((AudioUtils.Level) -> Void)?
        private var lastSent = 0.0
        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            let now = CACurrentMediaTime()
            guard now - lastSent > 0.08, let level = AudioUtils.level(of: sampleBuffer) else { return }
            lastSent = now
            onLevel?(level)
        }
    }

    func acquire(device: AVCaptureDevice?) {
        users += 1
        start(device: device)
    }

    func release() {
        users = max(0, users - 1)
        if users == 0 { stop() }
    }

    func start(device: AVCaptureDevice?) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, let device else { stop(); return }
        if session != nil && deviceID == device.uniqueID { return }
        stop()
        let session = AVCaptureSession()
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        let delegate = Delegate()
        delegate.onLevel = { [weak self] level in
            DispatchQueue.main.async { self?.level = level }
        }
        output.setSampleBufferDelegate(delegate, queue: DispatchQueue(label: "mic.monitor"))
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        self.session = session
        self.delegate = delegate
        deviceID = device.uniqueID
        deviceName = device.localizedName
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
    }

    func stop() {
        let s = session
        session = nil
        delegate = nil
        deviceID = nil
        level = .silent
        DispatchQueue.global(qos: .utility).async { s?.stopRunning() }
    }
}

/// Live camera preview inside a SwiftUI view.
struct CameraPreview: NSViewRepresentable {
    var device: AVCaptureDevice?

    final class PreviewView: NSView {
        let session = AVCaptureSession()
        let layerPreview: AVCaptureVideoPreviewLayer
        var deviceID: String?
        override init(frame: NSRect) {
            layerPreview = AVCaptureVideoPreviewLayer(session: session)
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layerPreview.videoGravity = .resizeAspectFill
            layer?.addSublayer(layerPreview)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() { super.layout(); layerPreview.frame = bounds }

        func use(_ device: AVCaptureDevice?) {
            guard device?.uniqueID != deviceID else { return }
            deviceID = device?.uniqueID
            let session = self.session
            DispatchQueue.global(qos: .userInitiated).async {
                session.beginConfiguration()
                session.inputs.forEach(session.removeInput)
                if let device, AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
                   let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                    session.addInput(input)
                }
                session.commitConfiguration()
                if !session.isRunning { session.startRunning() }
            }
        }
        func shutdown() {
            let session = self.session
            DispatchQueue.global(qos: .utility).async { session.stopRunning() }
        }
    }

    func makeNSView(context: Context) -> PreviewView {
        let v = PreviewView(frame: .zero)
        v.use(device)
        return v
    }
    func updateNSView(_ v: PreviewView, context: Context) { v.use(device) }
    static func dismantleNSView(_ v: PreviewView, coordinator: ()) { v.shutdown() }
}

/// AVKit player with native controls (scrubbing, speed, PiP, full screen).
struct PlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .floating
        v.showsFullScreenToggleButton = true
        v.allowsPictureInPicturePlayback = true
        v.showsSharingServiceButton = true
        v.player = AVPlayer(url: url)
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if (v.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            v.player?.pause()
            v.player = AVPlayer(url: url)
        }
    }

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}

struct SectionCard<Content: View>: View {
    let title: String
    var symbol: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
                Text(title).font(.headline)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}
