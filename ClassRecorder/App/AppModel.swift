import SwiftUI
import UserNotifications

enum AppSection: String, Hashable, CaseIterable {
    case record, library, settings
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    let settings: SettingsStore
    let permissions = Permissions()
    let devices = DeviceCatalog()
    let library: RecordingLibrary
    let recorder = RecorderController()
    let transcripts = TranscriptionCenter()
    let notes = NotesCenter()
    let sharing = ShareCenter()
    /// Recordings whose notes were asked for before they had a transcript.
    var pendingNotes: Set<URL> = []

    var section: AppSection = .record
    var selectedRecording: URL?
    var showingPermissionsSheet = false
    /// The recording open in the editor sheet, if any.
    var editing: Recording?
    var recoveredMessage: String?

    /// Installed by AppDelegate.
    @ObservationIgnored var openMainWindow: ((AppSection?) -> Void)?

    private init() {
        let args = LaunchArgs.current
        let defaults = args.defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        settings = SettingsStore(defaults: defaults, folderOverride: args.recordingsFolder)
        library = RecordingLibrary(folder: settings.recordingsFolder, cacheDirectory: args.cacheDirectory)
        recorder.app = self
        let settings = settings
        transcripts.language = { settings.transcriptLanguage }
        transcripts.secondLanguage = { settings.transcriptSecondLanguage }
        transcripts.onTranscribed = { [weak self] url in
            guard let self else { return }
            let wanted = self.pendingNotes.remove(url) != nil || self.settings.autoNotes
            if wanted, self.notes.unavailableReason == nil { self.notes.make(url) }
            self.library.refresh()
        }
    }

    func showMain(_ section: AppSection? = nil) {
        if let section { self.section = section }
        openMainWindow?(section)
    }

    func showPermissions() {
        showingPermissionsSheet = true
        openMainWindow?(nil)
    }

    func bootstrap() {
        library.refresh()
        ShareCenter.cleanCache()
        Task {
            let found = await RecordingRecovery.recoverOrphans(in: settings.recordingsFolder, excluding: nil)
            if !found.isEmpty {
                recoveredMessage = found.count == 1
                    ? "Recovered an unfinished recording (\(Fmt.duration(found[0].duration))) from a previous session."
                    : "Recovered \(found.count) unfinished recordings from a previous session."
                await library.refreshNow()
            }
            await permissions.probeScreenAccess()
            if permissions.screen == .granted { await devices.refreshScreens() }
        }
    }
}

/// Debug/testing launch arguments, e.g. `-recordingsFolder /tmp/x -defaultsSuite test`.
struct LaunchArgs {
    var recordingsFolder: URL?
    var defaultsSuite: String?
    var cacheDirectory: URL?
    var selfTestOutput: URL?
    var selfTestScenarios: [String] = []
    var autoRecordSeconds: Double?

    static let current: LaunchArgs = {
        var a = LaunchArgs()
        let d = UserDefaults.standard
        if let p = d.string(forKey: "recordingsFolder"), CommandLine.arguments.contains("-recordingsFolder") {
            a.recordingsFolder = URL(fileURLWithPath: p, isDirectory: true)
        }
        if CommandLine.arguments.contains("-defaultsSuite") { a.defaultsSuite = d.string(forKey: "defaultsSuite") }
        if let p = d.string(forKey: "cacheDirectory"), CommandLine.arguments.contains("-cacheDirectory") {
            a.cacheDirectory = URL(fileURLWithPath: p, isDirectory: true)
        }
        if let p = d.string(forKey: "selftest"), CommandLine.arguments.contains("-selftest") {
            a.selfTestOutput = URL(fileURLWithPath: p, isDirectory: true)
        }
        if let s = d.string(forKey: "scenarios"), CommandLine.arguments.contains("-scenarios") {
            a.selfTestScenarios = s.split(separator: ",").map(String.init)
        }
        if CommandLine.arguments.contains("-autoRecord") { a.autoRecordSeconds = d.double(forKey: "autoRecord") }
        return a
    }()

    static var isRunningUnitTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }
}

enum Notifier {
    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func recordingSaved(url: URL, duration: Double, size: Int64) {
        let content = UNMutableNotificationContent()
        content.title = "Recording saved"
        content.body = "\(url.deletingPathExtension().lastPathComponent) · \(Fmt.duration(duration)) · \(Fmt.bytes(size))"
        content.userInfo = ["path": url.path]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
