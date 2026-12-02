@preconcurrency import AVFoundation
import CoreMedia

/// Camera frames and microphone audio through AVCaptureSession, retimed onto the host clock
/// so they line up with ScreenCaptureKit buffers.
final class CaptureDeviceSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum SourceError: LocalizedError {
        case noCamera, noMicrophone, cannotUse(String)
        var errorDescription: String? {
            switch self {
            case .noCamera: return "No camera was found. Connect a camera or choose another mode."
            case .noMicrophone: return "No microphone was found."
            case .cannotUse(let name): return "Could not use \(name). It may be in use by another app."
            }
        }
    }

    let session = AVCaptureSession()
    private let queue: DispatchQueue
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var micInput: AVCaptureDeviceInput?
    private var observers: [NSObjectProtocol] = []
    private let micChannels: Int

    var onVideoFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onMicAudio: ((CMSampleBuffer) -> Void)?
    var onWarning: ((String) -> Void)?
    var onFatal: ((String) -> Void)?
    private(set) var cameraName: String?
    private(set) var micName: String?

    init(queue: DispatchQueue, micChannels: Int = 1) {
        self.queue = queue
        self.micChannels = micChannels
        super.init()
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func configure(camera: AVCaptureDevice?, microphone: AVCaptureDevice?, maxHeight: Int?) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let camera {
            let preset: AVCaptureSession.Preset
            if let h = maxHeight, h <= 720, session.canSetSessionPreset(.hd1280x720) { preset = .hd1280x720 }
            else if session.canSetSessionPreset(.hd1920x1080) { preset = .hd1920x1080 }
            else { preset = .high }
            session.sessionPreset = preset
            guard let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
                throw SourceError.cannotUse(camera.localizedName)
            }
            session.addInput(input)
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(videoOutput) else { throw SourceError.cannotUse(camera.localizedName) }
            session.addOutput(videoOutput)
            cameraName = camera.localizedName
        }

        if let microphone {
            try attachMic(microphone)
            // A fixed PCM format means the writer never has to guess (macOS-only property).
            audioOutput.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: micChannels,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            audioOutput.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(audioOutput) else { throw SourceError.cannotUse(microphone.localizedName) }
            session.addOutput(audioOutput)
        }

        observe()
    }

    private func attachMic(_ device: AVCaptureDevice) throws {
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            throw SourceError.cannotUse(device.localizedName)
        }
        session.addInput(input)
        micInput = input
        micName = device.localizedName
    }

    private func observe() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
            guard let self, let device = note.object as? AVCaptureDevice else { return }
            if device.uniqueID == self.micInput?.device.uniqueID {
                self.fallBackToDefaultMic(lost: device.localizedName)
            } else if device.localizedName == self.cameraName {
                self.onWarning?("Camera “\(device.localizedName)” was disconnected.")
            }
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.onWarning?("Capture problem: \(err?.localizedDescription ?? "unknown"). Trying to continue.")
            self?.restartIfNeeded()
        })
    }

    /// Unplugged a USB mic or AirPods mid-class? Keep recording on the built-in mic.
    private func fallBackToDefaultMic(lost name: String) {
        session.beginConfiguration()
        if let old = micInput { session.removeInput(old) }
        micInput = nil
        var switched: String?
        if let fallback = AVCaptureDevice.default(for: .audio), fallback.localizedName != name, (try? attachMic(fallback)) != nil {
            switched = fallback.localizedName
        }
        session.commitConfiguration()
        if let switched {
            onWarning?("Microphone “\(name)” disconnected — switched to “\(switched)”.")
        } else {
            onWarning?("Microphone “\(name)” disconnected and no other microphone is available.")
        }
    }

    private func restartIfNeeded() {
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            if !session.isRunning { session.startRunning() }
        }
    }

    /// startRunning blocks, so it runs off the main thread.
    func start() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { [session] in
                session.startRunning()
                cont.resume()
            }
        }
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        let session = self.session
        DispatchQueue.global(qos: .utility).async { session.stopRunning() }
    }

    private func hostTime(_ t: CMTime) -> CMTime {
        guard let clock = session.synchronizationClock else { return t }
        return CMSyncConvertTime(t, from: clock, to: CMClockGetHostTimeClock())
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let host = hostTime(pts)
        if output === videoOutput {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            onVideoFrame?(pb, host)
        } else if output === audioOutput {
            let delta = host - pts
            if abs(delta.seconds) < 0.0005 {
                onMicAudio?(sampleBuffer)
            } else if let shifted = AudioUtils.retimed(sampleBuffer, by: CMTimeMultiply(delta, multiplier: -1)) {
                onMicAudio?(shifted)
            }
        }
    }
}

/// Lists cameras and microphones; refreshes when devices come and go.
@MainActor @Observable
final class DeviceCatalog {
    private(set) var cameras: [AVCaptureDevice] = []
    private(set) var microphones: [AVCaptureDevice] = []
    private(set) var displays: [DisplayInfo] = []
    private(set) var windows: [WindowInfo] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        refreshDevices()
        let nc = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDevices() }
            })
        }
    }

    func refreshDevices() {
        cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video, position: .unspecified).devices
        var mics = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        var seen = Set<String>()
        mics = mics.filter { seen.insert($0.uniqueID).inserted }
        microphones = mics
    }

    /// Needs Screen Recording permission; silently leaves the lists empty without it.
    func refreshScreens() async {
        guard let content = try? await ScreenContent.fetch() else { return }
        displays = ScreenContent.displays(in: content)
        windows = ScreenContent.windows(in: content)
    }

    func camera(for id: String?) -> AVCaptureDevice? {
        if let id, let d = cameras.first(where: { $0.uniqueID == id }) { return d }
        return AVCaptureDevice.default(for: .video) ?? cameras.first
    }

    func microphone(for id: String?) -> AVCaptureDevice? {
        if let id, let d = microphones.first(where: { $0.uniqueID == id }) { return d }
        return AVCaptureDevice.default(for: .audio) ?? microphones.first
    }
}
