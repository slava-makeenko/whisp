import SwiftUI
import WhispCore

struct RootView: View {
    enum Section: String, CaseIterable, Identifiable {
        case dashboard  = "Home"
        case history    = "History"
        case files      = "Files"
        case conference = "Meetings"
        case powerMode  = "Power Mode"

        var id: String { rawValue }
        var title: String { rawValue }
        var symbol: String {
            switch self {
            case .dashboard:  "house"
            case .history:    "clock"
            case .files:      "doc.text"
            case .conference: "person.2.wave.2"
            case .powerMode:  "bolt"
            }
        }
    }

    @State private var selection: Section? = .dashboard
    @Environment(DictationController.self) private var controller
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject private var updater: UpdaterController
    @AppStorage(ThemePalette.storageKey) private var themePalette = ThemePalette.default.rawValue
    @AppStorage("colorScheme") private var colorSchemeRaw = "system"

    private var selectedSection: Section { selection ?? .dashboard }

    private var preferredScheme: ColorScheme? {
        switch colorSchemeRaw {
        case "light": return .light
        case "dark":  return .dark
        default:      return nil
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 210, ideal: 224, max: 280)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.windowBG)
                .navigationTitle(LocalizedStringKey(selectedSection.title))
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: controller.toggle) {
                    Label(LocalizedStringKey(controller.state == .recording ? "Stop" : "Dictate"),
                          systemImage: controller.state == .recording ? "stop.fill" : "mic.fill")
                }
                .buttonStyle(.glassProminent)
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(preferredScheme)
        .id(themePalette)
        .onReceive(NotificationCenter.default.publisher(for: .whispOpenSettings)) { _ in
            openSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .whispOpenHistory)) { _ in
            selection = .history
        }
        .onReceive(NotificationCenter.default.publisher(for: .whispOpenPowerMode)) { _ in
            selection = .powerMode
        }
        .onReceive(NotificationCenter.default.publisher(for: .whispOpenFiles)) { _ in
            selection = .files
        }
        .onReceive(NotificationCenter.default.publisher(for: .whispOpenConference)) { _ in
            selection = .conference
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            SwiftUI.Section("Library") {
                ForEach([Section.dashboard, .history, .files, .conference]) { section in
                    Label(LocalizedStringKey(section.title), systemImage: section.symbol)
                        .tag(section)
                }
            }
            SwiftUI.Section("Setup") {
                Label(LocalizedStringKey(Section.powerMode.title), systemImage: Section.powerMode.symbol)
                    .tag(Section.powerMode)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            UpdateSidebarCard(status: updater.status) {
                updater.installUpdate()
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    // MARK: - Detail

    @ViewBuilder private var detail: some View {
        switch selectedSection {
        case .dashboard:  DashboardView()
        case .history:    HistoryView()
        case .files:      FileTranscriptionsView()
        case .conference: ConferencesView()
        case .powerMode:  PowerModeView()
        }
    }
}

// MARK: - Sidebar update status

private struct UpdateSidebarCard: View {
    let status: UpdateStatus
    let install: () -> Void

    var body: some View {
        if status.isSidebarVisible, let message = status.sidebarMessage {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: icon)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 18)
                    Text(message)
                        .font(.callout.weight(.medium).monospacedDigit())
                        .foregroundStyle(Theme.primaryText)
                        .lineLimit(2)
                }

                if case .downloading(let progress) = status {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                } else if case .extracting(let progress) = status {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(Theme.accent)
                } else if case .installing = status {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                }

                if let actionTitle = status.actionTitle {
                    Button(actionTitle, action: install)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .buttonStyle(.plain)
                        .pointingCursor()
                }
            }
            .padding(10)
            .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.hairline))
        }
    }

    private var icon: String {
        switch status {
        case .downloading: "arrow.down.circle.fill"
        case .extracting: "archivebox.fill"
        case .readyToInstall: "arrow.triangle.2.circlepath.circle.fill"
        case .installing: "gearshape.2.fill"
        default: "sparkles"
        }
    }
}
