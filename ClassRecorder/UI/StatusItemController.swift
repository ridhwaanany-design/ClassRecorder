import AppKit
import SwiftUI

/// The menu bar item. Idle: a record glyph. Recording: a red pill with a live timer that is
/// impossible to miss. Paused: an orange pill. Click for controls; ⌥-click starts/stops instantly.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let item: NSStatusItem
    private let popover = NSPopover()
    private let app: AppModel
    private var timer: Timer?
    private var lastRendered = ""
    private var eventMonitor: Any?

    /// Exposed for the self-test, which verifies the menu bar really shows the live state.
    private(set) var renderedState = ""

    init(app: AppModel) {
        self.app = app
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        item.autosaveName = "ClassRecorderStatusItem"
        item.behavior = []
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("ClassRecorder")
        }
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: MenuBarView().environment(app))
        render()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    var buttonFrameOnScreen: NSRect? {
        guard let button = item.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.modifierFlags.contains(.option) == true {
            app.recorder.toggle()
            return
        }
        if event?.type == .rightMouseUp {
            showMenu()
            return
        }
        togglePopover()
    }

    func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = item.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate()
        }
    }

    func closePopover() { popover.performClose(nil) }

    private func showMenu() {
        let menu = NSMenu()
        let r = app.recorder
        let title = r.state == .idle ? "Start Recording" : (r.isRecording ? "Stop Recording" : "Cancel")
        menu.addItem(withTitle: title, action: #selector(menuToggle), keyEquivalent: "").target = self
        if r.isRecording {
            menu.addItem(withTitle: r.state == .paused ? "Resume" : "Pause", action: #selector(menuPause), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Open ClassRecorder", action: #selector(menuOpen), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Recordings", action: #selector(menuLibrary), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ClassRecorder", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func menuToggle() { app.recorder.toggle() }
    @objc private func menuPause() { app.recorder.togglePause() }
    @objc private func menuOpen() { app.showMain(.record) }
    @objc private func menuLibrary() { app.showMain(.library) }

    // MARK: Rendering

    func render() {
        guard let button = item.button else { return }
        let r = app.recorder
        let key: String
        switch r.state {
        case .idle: key = "idle"
        case .preparing: key = "preparing"
        case .countdown(let n): key = "countdown-\(n)"
        case .recording: key = "rec-\(Fmt.clock(r.elapsed))"
        case .paused: key = "paused-\(Fmt.clock(r.elapsed))"
        case .finishing(let p): key = "saving-\(Int(p * 100))"
        }
        renderedState = key
        guard key != lastRendered else { return }
        lastRendered = key

        switch r.state {
        case .idle:
            let image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "ClassRecorder")
            image?.isTemplate = true
            button.image = image
            button.title = ""
            button.toolTip = "ClassRecorder — click to record (⌥⇧⌘R)"
        case .preparing:
            button.image = Self.pill(text: "Starting…", color: .systemGray, symbol: nil)
            button.toolTip = "Getting ready…"
        case .countdown(let n):
            button.image = Self.pill(text: "Starting in \(n)", color: .systemRed.withAlphaComponent(0.75), symbol: nil)
            button.toolTip = "Recording starts in \(n). Click to cancel."
        case .recording:
            button.image = Self.pill(text: Fmt.clock(r.elapsed), color: .systemRed, symbol: "record.circle.fill")
            button.toolTip = "Recording — \(Fmt.clock(r.elapsed)). Click for controls, ⌥-click to stop."
        case .paused:
            button.image = Self.pill(text: Fmt.clock(r.elapsed), color: .systemOrange, symbol: "pause.fill")
            button.toolTip = "Paused — \(Fmt.clock(r.elapsed))"
        case .finishing(let p):
            button.image = Self.pill(text: p > 0 ? "Saving \(Int(p * 100))%" : "Saving…", color: .systemGray, symbol: nil)
            button.toolTip = "Saving your recording…"
        }
        button.setAccessibilityValue(r.state.label)
    }

    /// Draws "● 12:34" in white on a coloured capsule.
    static func pill(text: String, color: NSColor, symbol: String?) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let iconSide: CGFloat = symbol == nil ? 0 : 11
        let gap: CGFloat = symbol == nil ? 0 : 5
        let height: CGFloat = 18
        let width = ceil(textSize.width + iconSide + gap + 16)
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
            var x: CGFloat = 8
            if let symbol, let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .bold).applying(.init(paletteColors: [.white]))) {
                glyph.draw(in: NSRect(x: x, y: (height - iconSide) / 2, width: iconSide, height: iconSide))
                x += iconSide + gap
            }
            (text as NSString).draw(at: NSPoint(x: x, y: (height - textSize.height) / 2), withAttributes: attrs)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = text
        return image
    }
}
