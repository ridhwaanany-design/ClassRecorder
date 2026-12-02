import AppKit
import ServiceManagement

@MainActor @Observable
final class SettingsStore {
    @ObservationIgnored private let defaults: UserDefaults

    var options: RecordingOptions { didSet { save(options, "recordingOptions") } }
    var recordingsFolder: URL { didSet { defaults.set(recordingsFolder.path, forKey: "recordingsFolder") } }
    var showFloatingControls: Bool { didSet { defaults.set(showFloatingControls, forKey: "showFloatingControls") } }
    var hideWindowWhileRecording: Bool { didSet { defaults.set(hideWindowWhileRecording, forKey: "hideWindowWhileRecording") } }
    var notifyWhenSaved: Bool { didSet { defaults.set(notifyWhenSaved, forKey: "notifyWhenSaved") } }
    var showDockIcon: Bool {
        didSet {
            defaults.set(showDockIcon, forKey: "showDockIcon")
            applyDockIcon()
        }
    }
    var autoTranscribe: Bool { didSet { defaults.set(autoTranscribe, forKey: "autoTranscribe") } }
    /// BCP-47 language for transcripts; empty means the Mac's language.
    var transcriptLanguage: String { didSet { defaults.set(transcriptLanguage, forKey: "transcriptLanguage") } }
    /// Also listen for this language inside lectures (e.g. "ar-SA" for Arabic quotations); empty = off.
    var transcriptSecondLanguage: String { didSet { defaults.set(transcriptSecondLanguage, forKey: "transcriptSecondLanguage") } }
    var autoNotes: Bool { didSet { defaults.set(autoNotes, forKey: "autoNotes") } }
    var recentTitles: [String] { didSet { defaults.set(recentTitles, forKey: "recentTitles") } }
    var hasCompletedOnboarding: Bool { didSet { defaults.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding") } }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("ClassRecorder: launch-at-login change failed: \(error)")
            }
        }
    }

    nonisolated static var defaultFolder: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("ClassRecorder", isDirectory: true)
    }

    init(defaults: UserDefaults = .standard, folderOverride: URL? = nil) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "recordingOptions"), let o = try? JSONDecoder().decode(RecordingOptions.self, from: data) {
            options = o
        } else {
            options = RecordingOptions()
        }
        if let folderOverride {
            recordingsFolder = folderOverride
        } else if let path = defaults.string(forKey: "recordingsFolder") {
            recordingsFolder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            recordingsFolder = Self.defaultFolder
        }
        showFloatingControls = defaults.object(forKey: "showFloatingControls") as? Bool ?? true
        hideWindowWhileRecording = defaults.object(forKey: "hideWindowWhileRecording") as? Bool ?? true
        notifyWhenSaved = defaults.object(forKey: "notifyWhenSaved") as? Bool ?? true
        showDockIcon = defaults.object(forKey: "showDockIcon") as? Bool ?? true
        autoTranscribe = defaults.object(forKey: "autoTranscribe") as? Bool ?? true
        transcriptLanguage = defaults.string(forKey: "transcriptLanguage") ?? ""
        transcriptSecondLanguage = defaults.string(forKey: "transcriptSecondLanguage") ?? ""
        autoNotes = defaults.object(forKey: "autoNotes") as? Bool ?? true
        recentTitles = defaults.stringArray(forKey: "recentTitles") ?? []
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        try? FileManager.default.createDirectory(at: recordingsFolder, withIntermediateDirectories: true)
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }

    func applyDockIcon() {
        NSApp?.setActivationPolicy(showDockIcon ? .regular : .accessory)
    }

    func rememberTitle(_ title: String) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        recentTitles = Array(([t] + recentTitles.filter { $0 != t }).prefix(8))
    }
}
