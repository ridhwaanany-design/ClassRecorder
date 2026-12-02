import AppKit
@preconcurrency import AVFoundation
import SwiftUI

/// A floating, draggable round camera preview. In Screen + Camera mode it is deliberately
/// left visible to the screen capture, so it appears in the recording (Loom-style).
@MainActor
final class CameraBubble {
    static let shared = CameraBubble()

    private var panel: NSPanel?
    private var session: AVCaptureSession?
    private var currentCameraID: String?

    var windowID: CGWindowID? { panel.map { CGWindowID($0.windowNumber) } }
    var isVisible: Bool { panel?.isVisible ?? false }

    /// Shows the bubble and returns the window IDs that screen capture must keep visible.
    @discardableResult
    func show(camera: AVCaptureDevice, size: BubbleSize, displayID: UInt32?, previewOnly: Bool = false) async -> [CGWindowID] {
        let side = size.points
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID } ?? NSScreen.main ?? NSScreen.screens[0]

        if panel == nil || currentCameraID != camera.uniqueID {
            hide()
            let session = AVCaptureSession()
            session.sessionPreset = .high
            if let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) { session.addInput(input) }
            let view = BubbleView(frame: NSRect(x: 0, y: 0, width: side, height: side), session: session)
            let panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.contentView = view
            panel.title = "Camera"
            self.panel = panel
            self.session = session
            self.currentCameraID = camera.uniqueID
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async { session.startRunning(); c.resume() }
            }
        }
        guard let panel else { return [] }
        let frame = screen.visibleFrame
        let saved = UserDefaults.standard.string(forKey: "bubbleOrigin").map(NSPointFromString)
        var origin = saved ?? NSPoint(x: frame.maxX - side - 32, y: frame.minY + 32)
        if !frame.insetBy(dx: -side / 2, dy: -side / 2).contains(origin) { origin = NSPoint(x: frame.maxX - side - 32, y: frame.minY + 32) }
        panel.setFrame(NSRect(x: origin.x, y: origin.y, width: side, height: side), display: true)
        (panel.contentView as? BubbleView)?.layoutPreview()
        panel.orderFrontRegardless()
        // Give the window server a moment so ScreenCaptureKit can see the new window.
        try? await Task.sleep(nanoseconds: 350_000_000)
        return previewOnly ? [] : [CGWindowID(panel.windowNumber)]
    }

    func hide() {
        if let panel {
            UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: "bubbleOrigin")
            panel.orderOut(nil)
        }
        let session = self.session
        DispatchQueue.global(qos: .utility).async { session?.stopRunning() }
        panel = nil
        self.session = nil
        currentCameraID = nil
    }

    private final class BubbleView: NSView {
        private let preview: AVCaptureVideoPreviewLayer

        init(frame: NSRect, session: AVCaptureSession) {
            preview = AVCaptureVideoPreviewLayer(session: session)
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
            layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
            layer?.borderWidth = 4
            preview.videoGravity = .resizeAspectFill
            layer?.addSublayer(preview)
            layoutPreview()
        }
        required init?(coder: NSCoder) { fatalError() }

        func layoutPreview() {
            layer?.cornerRadius = bounds.width / 2
            preview.frame = bounds
        }
        override func layout() { super.layout(); layoutPreview() }
        override var mouseDownCanMoveWindow: Bool { true }
    }
}

/// Big translucent 3-2-1 in the middle of the screen. Never captured (app windows are excluded).
@MainActor
final class CountdownOverlay {
    static let shared = CountdownOverlay()
    private var panel: NSPanel?
    private var label: NSTextField?

    func update(_ n: Int?) {
        guard let n else { hide(); return }
        if panel == nil { build() }
        label?.stringValue = "\(n)"
        panel?.orderFrontRegardless()
    }

    private func build() {
        let side: CGFloat = 220
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let rect = NSRect(x: screen.frame.midX - side / 2, y: screen.frame.midY - side / 2, width: side, height: side)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
        blur.material = .hudWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 44
        let label = NSTextField(labelWithString: "3")
        label.font = .monospacedDigitSystemFont(ofSize: 120, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.frame = NSRect(x: 0, y: (side - 150) / 2, width: side, height: 150)
        blur.addSubview(label)
        let caption = NSTextField(labelWithString: "Recording starts…")
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .white.withAlphaComponent(0.7)
        caption.alignment = .center
        caption.frame = NSRect(x: 8, y: 16, width: side - 16, height: 16)
        blur.addSubview(caption)
        panel.contentView = blur
        self.panel = panel
        self.label = label
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        label = nil
    }
}

/// Small always-on-top pill with the timer and Pause / Stop.
@MainActor
final class FloatingControls {
    static let shared = FloatingControls()
    private var panel: NSPanel?

    func show(app: AppModel) {
        if panel == nil {
            let host = NSHostingView(rootView: FloatingControlsView().environment(app))
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 52)
            let panel = NSPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.contentView = host
            panel.title = "Recording Controls"
            self.panel = panel
        }
        guard let panel else { return }
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let saved = UserDefaults.standard.string(forKey: "hudOrigin").map(NSPointFromString)
        var origin = saved ?? NSPoint(x: screen.visibleFrame.midX - 150, y: screen.visibleFrame.maxY - 70)
        if !NSScreen.screens.contains(where: { $0.visibleFrame.contains(NSPoint(x: origin.x + 20, y: origin.y + 20)) }) {
            origin = NSPoint(x: screen.visibleFrame.midX - 150, y: screen.visibleFrame.maxY - 70)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    func hide() {
        if let panel { UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: "hudOrigin") }
        panel?.orderOut(nil)
        panel = nil
    }

    var isVisible: Bool { panel?.isVisible ?? false }
}
