import SwiftUI
import WhispCore

struct RootView: View {
    enum Section: String, CaseIterable, Identifiable {
        case dashboard  = "Home"
        case history    = "History"
        case files      = "Files"
        case conference = "Meetings"
        case powerMode  = "Power Mode"
        case settings   = "Settings"

        var id: String { rawValue }
        var title: String { rawValue }
        var symbol: String {
            switch self {
            case .dashboard:  "house"
            case .history:    "clock"
            case .files:      "doc.text"
            case .conference: "person.2.wave.2"
            case .powerMode:  "bolt"
            case .settings:   "gearshape"
            }
        }
    }

    @Binding var selection: Section?
    @Environment(DictationController.self) private var controller
    @Environment(AppRuntime.self) private var runtime
    @Environment(ConferenceController.self) private var conference
    @Environment(\.openWindow) private var openWindow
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
                .navigationTitle(L10n.key(selectedSection.title))
                .toastOverlay()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: controller.toggle) {
                    Label(LocalizedStringKey(dictateTitle), systemImage: controller.state.isCapturing ? "stop.fill" : "mic.fill")
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.whisp(.prominent))
                .disabled(controller.state.isProcessing)
            }
            .sharedBackgroundVisibility(.hidden)   // the button draws its own capsule
        }
        .overlay { if runtime.isSearching { GlobalSearch() } }
        .tint(Theme.accent)
        .preferredColorScheme(preferredScheme)
        .id(themePalette)
        .onAppear { runtime.openMainWindow = { openWindow(id: "main") } }
    }

    private var dictateTitle: String {
        switch controller.state {
        case .preparing:                             "Preparing…"
        case .recording:                             "Stop"
        case .transcribing, .formatting, .injecting: "Transcribing…"
        case .idle, .error:                          "Dictate"
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List {
            searchRow
            SwiftUI.Section("Library") {
                ForEach([Section.dashboard, .history, .files, .conference]) { section in
                    sidebarRow(section)
                }
            }
            SwiftUI.Section("Setup") {
                sidebarRow(.powerMode)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Theme.cardBG)
        .onMoveCommand { direction in
            guard let index = Section.allCases.firstIndex(of: selectedSection) else { return }
            switch direction {
            case .up: selection = Section.allCases[max(0, index - 1)]
            case .down: selection = Section.allCases[min(Section.allCases.count - 1, index + 1)]
            default: break
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                UpdateSidebarCard(status: updater.status) {
                    updater.installUpdate()
                }
                .padding(.horizontal, 10)
                settingsRow
            }
            .padding(.bottom, 10)
        }
    }

    /// Pinned under the list, so it repeats the list row's look.
    private var settingsRow: some View {
        let selected = selectedSection == .settings
        return Button { selection = .settings } label: {
            Label {
                Text(LocalizedStringKey(Section.settings.title))
                    .foregroundStyle(Theme.primaryText)
            } icon: {
                Image(systemName: Section.settings.symbol)
                    .foregroundStyle(Theme.accent)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .background(Theme.accent.opacity(selected ? 0.22 : 0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover())
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .padding(.horizontal, 8)
    }

    private var searchRow: some View {
        Button { runtime.search() } label: {
            HStack {
                Label {
                    Text("Search everywhere").foregroundStyle(Theme.primaryText)
                } icon: {
                    Image(systemName: "magnifyingglass")
                }
                Spacer()
                Text(verbatim: "⌘K").font(.callout).foregroundStyle(Theme.secondaryText).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(outset: 5))
        .listItemTint(Theme.accent)
    }

    private func sidebarRow(_ section: Section) -> some View {
        Button {
            selection = section
        } label: {
            Label {
                Text(LocalizedStringKey(section.title))
                    .foregroundStyle(Theme.primaryText)
            } icon: {
                Image(systemName: section.symbol)
                    .symbolRenderingMode(.monochrome)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .trailing) {
                if section == .conference, conference.isRecording {
                    Circle().fill(Theme.danger).frame(width: 7, height: 7).accessibilityLabel("Recording…")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(outset: 5))
        .listItemTint(Theme.accent)
        .accessibilityAddTraits(selectedSection == section ? [.isSelected] : [])
        .listRowBackground(
            ZStack {
                Color.clear
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.accent.opacity(selectedSection == section ? 0.22 : 0))
                    .padding(.horizontal, 8)
            }
        )
    }

    // MARK: - Detail

    @ViewBuilder private var detail: some View {
        switch selectedSection {
        case .dashboard:  DashboardView()
        case .history:    HistoryView()
        case .files:      FileTranscriptionsView()
        case .conference: ConferencesView()
        case .powerMode:  PowerModeView()
        case .settings:   SettingsView()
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
                Text(message)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.primaryText)
                    .lineLimit(2)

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
                        .font(.callout)
                        .buttonStyle(.whisp(.prominent))
                }
            }
            .padding(10)
            .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.hairline))
        }
    }
}
