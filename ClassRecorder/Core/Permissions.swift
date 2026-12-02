import AppKit
@preconcurrency import AVFoundation
import ScreenCaptureKit

@MainActor @Observable
final class Permissions {
    enum Kind: String, CaseIterable, Identifiable {
        case screen, microphone, camera
        var id: String { rawValue }
        var title: String {
            switch self {
            case .screen: return "Screen & System Audio Recording"
            case .microphone: return "Microphone"
            case .camera: return "Camera"
            }
        }
        var detail: String {
            switch self {
            case .screen: return "Needed to record your screen and the sound from Zoom, browsers and other apps."
            case .microphone: return "Needed to record your voice or the lecture."
            case .camera: return "Needed for camera and screen + camera recordings."
            }
        }
        var symbol: String {
            switch self {
            case .screen: return "rectangle.dashed.badge.record"
            case .microphone: return "mic.fill"
            case .camera: return "camera.fill"
            }
        }
        var settingsURL: URL {
            let anchor: String
            switch self {
            case .screen: anchor = "Privacy_ScreenCapture"
            case .microphone: anchor = "Privacy_Microphone"
            case .camera: anchor = "Privacy_Camera"
            }
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
        }
    }

    enum Status: Equatable {
        case granted, denied, notDetermined
        /// Granted in System Settings, but macOS only applies it after a relaunch.
        case needsRelaunch
    }

    private(set) var screen: Status = .notDetermined
    private(set) var microphone: Status = .notDetermined
    private(set) var camera: Status = .notDetermined

    private let askedScreenKey = "askedScreenPermission"

    init() { refresh() }

    func status(_ kind: Kind) -> Status {
        switch kind {
        case .screen: return screen
        case .microphone: return microphone
        case .camera: return camera
        }
    }

    func refresh() {
        microphone = Self.map(AVCaptureDevice.authorizationStatus(for: .audio))
        camera = Self.map(AVCaptureDevice.authorizationStatus(for: .video))
        if CGPreflightScreenCaptureAccess() {
            screen = .granted
        } else if screen != .needsRelaunch {
            screen = UserDefaults.standard.bool(forKey: askedScreenKey) ? .denied : .notDetermined
        }
    }

    /// Screen permission can't be read reliably until relaunch; asking ScreenCaptureKit is the
    /// ground truth (it succeeds as soon as the toggle is on).
    func probeScreenAccess() async {
        if CGPreflightScreenCaptureAccess() { screen = .granted; return }
        guard UserDefaults.standard.bool(forKey: askedScreenKey) else { return }
        if (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)) != nil {
            screen = .granted
        }
    }

    private static func map(_ s: AVAuthorizationStatus) -> Status {
        switch s {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    /// Asks for a permission. Returns true if it is usable right now.
    @discardableResult
    func request(_ kind: Kind) async -> Bool {
        switch kind {
        case .microphone:
            if microphone == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .audio) }
            refresh()
            if microphone == .denied { openSettings(kind) }
            return microphone == .granted
        case .camera:
            if camera == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .video) }
            refresh()
            if camera == .denied { openSettings(kind) }
            return camera == .granted
        case .screen:
            if CGPreflightScreenCaptureAccess() { screen = .granted; return true }
            let firstAsk = !UserDefaults.standard.bool(forKey: askedScreenKey)
            UserDefaults.standard.set(true, forKey: askedScreenKey)
            if firstAsk {
                // Shows the system prompt the first time; afterwards macOS only offers Settings.
                if CGRequestScreenCaptureAccess() { screen = .granted; return true }
                await probeScreenAccess()
                if screen == .granted { return true }
                screen = .denied
                return false
            }
            await probeScreenAccess()
            if screen == .granted { return true }
            openSettings(kind)
            screen = .denied
            return false
        }
    }

    func markNeedsRelaunch() { screen = .needsRelaunch }

    func openSettings(_ kind: Kind) {
        NSWorkspace.shared.open(kind.settingsURL)
    }

    func missing(for options: RecordingOptions) -> [Kind] {
        var out: [Kind] = []
        if options.needsScreenPermission && screen != .granted { out.append(.screen) }
        if options.needsMicPermission && microphone != .granted { out.append(.microphone) }
        if options.needsCameraPermission && camera != .granted { out.append(.camera) }
        return out
    }

    static func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
