import AppKit
import SwiftUI
import Carbon.HIToolbox
import UserNotifications

/// One binary, two personalities: `ClassRecorder --cli …` is the command-line/MCP tool,
/// anything else starts the app.
@main
enum Entry {
    static func main() {
        if CommandLine.arguments.contains("--cli") { CLI.start() }
        ClassRecorderApp.main()
    }
}

struct ClassRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Settings {
            SettingsView()
                .environment(AppModel.shared)
                .frame(width: 560, height: 620)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                // No keyboardShortcut here: ⌥⇧⌘R / ⌥⇧⌘P are global hot keys, and binding them
                // twice would toggle twice on one key press.
                Button("Start / Stop Recording   ⌥⇧⌘R") { AppModel.shared.recorder.toggle() }
                Button("Pause / Resume   ⌥⇧⌘P") { AppModel.shared.recorder.togglePause() }
            }
            CommandGroup(after: .windowArrangement) {
                Button("ClassRecorder Window") { AppModel.shared.showMain(.record) }
                    .keyboardShortcut("0", modifiers: .command)
                Button("Recordings") { AppModel.shared.showMain(.library) }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// SwiftUI wraps the delegate, so `NSApp.delegate as? AppDelegate` fails; use this instead.
    private(set) static weak var shared: AppDelegate?
    private(set) var statusController: StatusItemController?
    private var mainWindow: NSWindow?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        if LaunchArgs.isRunningUnitTests { return }
        let app = AppModel.shared
        app.settings.applyDockIcon()
        app.openMainWindow = { [weak self] section in self?.showMainWindow(section) }
        statusController = StatusItemController(app: app)
        installRecorderHooks(app)
        HotKeys.shared.register(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(cmdKey | optionKey | shiftKey)) {
            AppModel.shared.recorder.toggle()
        }
        HotKeys.shared.register(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | optionKey | shiftKey)) {
            AppModel.shared.recorder.togglePause()
        }
        UNUserNotificationCenter.current().delegate = self
        app.bootstrap()
        AutomationServer.shared.start(app: app)

        if let out = LaunchArgs.current.selfTestOutput {
            Task { await SelfTest(app: app, output: out, statusController: statusController).run() }
            return
        }
        // Launched by an automation command (CLI / MCP / URL)? Stay in the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard !AutomationServer.shared.handledURL else { return }
            self?.showMainWindow(nil)
            if !app.settings.hasCompletedOnboarding { app.showingPermissionsSheet = true }
        }
        if let seconds = LaunchArgs.current.autoRecordSeconds, seconds > 0 {
            // Used by the crash-recovery test: record, and get killed from outside.
            var o = app.settings.options
            o.countdownSeconds = 0
            app.recorder.start(with: o)
        }
    }

    private func installRecorderHooks(_ app: AppModel) {
        app.recorder.countdownTick = { n in CountdownOverlay.shared.update(n) }
        app.recorder.willBegin = { [weak self] options in
            if app.settings.showFloatingControls { FloatingControls.shared.show(app: app) }
            self?.statusController?.closePopover()
            if app.settings.hideWindowWhileRecording && options.mode.capturesScreen {
                self?.mainWindow?.orderOut(nil)
            }
        }
        app.recorder.didEnd = {
            FloatingControls.shared.hide()
            CountdownOverlay.shared.hide()
        }
    }

    func showMainWindow(_ section: AppSection?) {
        if mainWindow == nil {
            let host = NSHostingController(rootView: MainView().environment(AppModel.shared))
            let window = NSWindow(contentViewController: host)
            window.title = "ClassRecorder"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.setContentSize(NSSize(width: 980, height: 680))
            window.minSize = NSSize(width: 820, height: 560)
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("ClassRecorderMain")
            if !window.setFrameUsingName("ClassRecorderMain") { window.center() }
            mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    var mainWindowForTesting: NSWindow? { mainWindow }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { AutomationServer.shared.handle(url, app: AppModel.shared) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow(nil)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quitting mid-class must never lose the recording: stop and save first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let recorder = AppModel.shared.recorder
        guard recorder.state != .idle, !terminating else { return .terminateNow }
        terminating = true
        Task { @MainActor in
            if recorder.state.isFinishing {
                while recorder.state != .idle { try? await Task.sleep(nanoseconds: 100_000_000) }
            } else if recorder.isRecording {
                await recorder.stopRecording()
            } else {
                recorder.cancelStart()
                while recorder.state != .idle { try? await Task.sleep(nanoseconds: 100_000_000) }
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // Clicking "Recording saved" opens it in the library.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let path = response.notification.request.content.userInfo["path"] as? String
        Task { @MainActor in
            if let path { AppModel.shared.selectedRecording = URL(fileURLWithPath: path) }
            AppModel.shared.showMain(.library)
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

/// System-wide shortcuts via Carbon (no Accessibility permission needed).
final class HotKeys {
    static let shared = HotKeys()
    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef] = []
    private var nextID: UInt32 = 1
    private var installed = false

    func register(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        installIfNeeded()
        let id = nextID
        nextID += 1
        handlers[id] = handler
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x434C5352), id: id) // 'CLSR'
        if RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr, let ref {
            refs.append(ref)
        }
    }

    private func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            DispatchQueue.main.async { HotKeys.shared.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
