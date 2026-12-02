import SwiftUI

struct MainView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(selection: $app.section) {
                Label("Record", systemImage: "record.circle").tag(AppSection.record)
                Label("Recordings", systemImage: "film.stack")
                    .badge(app.library.recordings.count)
                    .tag(AppSection.library)
                Label("Settings", systemImage: "gearshape").tag(AppSection.settings)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
            .safeAreaInset(edge: .bottom) {
                if app.recorder.state != .idle {
                    SidebarRecordingBadge()
                        .padding(10)
                }
            }
        } detail: {
            Group {
                switch app.section {
                case .record: RecordView()
                case .library: LibraryView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(isPresented: $app.showingPermissionsSheet) {
            PermissionsSheet()
                .environment(app)
        }
        .alert("Recovered recording", isPresented: Binding(get: { app.recoveredMessage != nil }, set: { if !$0 { app.recoveredMessage = nil } })) {
            Button("Show Recordings") { app.section = .library; app.recoveredMessage = nil }
            Button("OK", role: .cancel) { app.recoveredMessage = nil }
        } message: {
            Text(app.recoveredMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            app.permissions.refresh()
            app.devices.refreshDevices()
        }
    }
}

private struct SidebarRecordingBadge: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let r = app.recorder
        Button {
            app.section = .record
        } label: {
            HStack(spacing: 8) {
                RecordingDot(paused: r.state == .paused, size: 9)
                Text(r.state.isCapturing ? Fmt.clock(r.elapsed) : r.state.label)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}
