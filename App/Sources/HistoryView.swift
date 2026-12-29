import SwiftUI
import SwiftData
import AppKit
import UniformTypeIdentifiers
import WhispCore

struct HistoryView: View {
    /// Human-readable engine name for a stored `TranscriptionBackendID` raw value.
    static func engineName(_ raw: String) -> String {
        switch raw {
        case "nativeSpeech":       "Apple Speech"
        case "fluidAudioParakeet": "Parakeet v3"
        case "whisper":            "WhisperKit"
        case "whisperCpp":         "whisper.cpp"
        default:                   raw
        }
    }

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Transcription.createdAt, order: .reverse) private var items: [Transcription]
    // SceneStorage so a palette change (which re-creates the root via .id) keeps this state.
    @SceneStorage("history.search") private var searchText = ""
    @SceneStorage("history.selection") private var selectionRaw = ""
    @SceneStorage("history.inspector") private var inspectorPresented = false
    private var selection: UUID? {
        get { UUID(uuidString: selectionRaw) }
        nonmutating set { selectionRaw = newValue?.uuidString ?? "" }
    }
    private var selectionBinding: Binding<UUID?> {
        Binding(get: { selection }, set: { selection = $0 })
    }

    var body: some View {
        let filtered = searchText.isEmpty ? items : items.filter {
            [$0.text, sourceAppName(for: $0)].match(searchText)
        }
        let sections = Dictionary(grouping: filtered) { Calendar.current.startOfDay(for: $0.createdAt) }
            .map { (day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
        let selected = filtered.first { $0.id == selection }

        List(selection: selectionBinding) {
            ForEach(sections, id: \.day) { section in
                Section {
                    ForEach(section.items) { item in
                        HistoryEntryRow(item: item, sourceApp: sourceAppName(for: item), query: searchText) { delete(item) }
                            .tag(item.id)
                            .selectableRow(selected: selection == item.id)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 6) {
                        dayTitle(section.day)
                            .font(.callout.weight(.semibold)).foregroundStyle(Theme.secondaryText)
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                    }
                }
            }
        }
        .onDeleteCommand { if let selected { delete(selected) } }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .background(Theme.windowBG)
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("No dictations yet", systemImage: "waveform",
                                       description: Text("Use Dictate or your shortcut to start talking."))
            } else if filtered.isEmpty {
                ContentUnavailableView("No search results", systemImage: "magnifyingglass",
                                       description: Text("Try another search."))
            }
        }
        .searchable(text: $searchText, prompt: "Search")
        .inspector(isPresented: $inspectorPresented) {
            if let item = selected {
                inspector(for: item)
                    .inspectorColumnWidth(min: 280, ideal: 340, max: 500)
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Button("Export CSV", systemImage: "square.and.arrow.up") { exportCSV(filtered) }
                    .disabled(filtered.isEmpty)
                Button("Toggle inspector", systemImage: "sidebar.right") { inspectorPresented.toggle() }
                    .disabled(selected == nil)
            }
        }
        .onChange(of: selection) { _, id in inspectorPresented = id != nil }
        .onChange(of: filtered.map(\.id)) { _, ids in
            if let selection, ids.contains(selection) { return }
            selection = ids.first
        }
        .onAppear {
            if selected == nil, let first = filtered.first {
                selection = first.id
                inspectorPresented = true
            }
        }
    }

    @ViewBuilder private func dayTitle(_ day: Date) -> some View {
        if Calendar.current.isDateInToday(day) { Text("Today") }
        else if Calendar.current.isDateInYesterday(day) { Text("Yesterday") }
        else { Text(day, format: .dateTime.day().month(.wide).year()) }
    }

    private func inspector(for item: Transcription) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center) {
                HStack(spacing: 0) {
                    dayTitle(Calendar.current.startOfDay(for: item.createdAt))
                    Text(", ") + Text(item.createdAt, format: .dateTime.hour().minute())
                    Text(" · \(sourceAppName(for: item))").lineLimit(1)
                }
                .font(.callout).foregroundStyle(Theme.secondaryText)
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") { copy(item) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.whisp(.icon))
                    .help("Copy")
            }
            ScrollView {
                Text(item.text).font(.title3).foregroundStyle(Theme.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                GridRow {
                    if item.durationMs > 0 {
                        metadata("Duration") {
                            Text(Duration.milliseconds(item.durationMs), format: .time(pattern: .minuteSecond))
                                .monospacedDigit()
                        }
                    }
                    if item.wordCount > 0 {
                        metadata("Words") { Text(item.wordCount, format: .number) }
                    }
                }
                if !item.backend.isEmpty {
                    GridRow { metadata("Engine") { Text(Self.engineName(item.backend)) } }
                }
            }
            HStack {
                Button("Copy", systemImage: "doc.on.doc") { copy(item) }
                    .buttonStyle(.whisp(.prominent))
                Button("Delete", systemImage: "trash", role: .destructive) { delete(item) }
                    .buttonStyle(.whisp())
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.cardBG)
    }

    private func metadata<V: View>(_ title: LocalizedStringKey, @ViewBuilder value: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(Theme.secondaryText)
            value().font(.callout).foregroundStyle(Theme.primaryText)
        }
    }

    private func sourceAppName(for item: Transcription) -> String {
        guard let bundleID = item.appBundleID else { return L10n.text("Unknown app") }
        return HistoryAppNames.name(for: bundleID)
    }

    private func copy(_ item: Transcription) {
        Feedback.shared.copy(item.text)
    }

    private func delete(_ item: Transcription) {
        if selection == item.id { selection = nil; inspectorPresented = false }
        let copy = Transcription(text: item.text, createdAt: item.createdAt, durationMs: item.durationMs,
                                 backend: item.backend, appBundleID: item.appBundleID)
        copy.id = item.id
        modelContext.delete(item)
        modelContext.saveOrWarn()
        Feedback.shared.toast(L10n.text("Dictation deleted"), undo: {
            modelContext.insert(copy)
            modelContext.saveOrWarn()
            selection = copy.id
        })
    }

    private func exportCSV(_ filtered: [Transcription]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "whisp-history.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Feedback.shared.perform(success: L10n.text("History exported"), failure: L10n.text("Couldn't export the history.")) {
            try csv(for: filtered).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func csv(for filtered: [Transcription]) -> String {
        let formatter = ISO8601DateFormatter()
        var rows = ["date,backend,app,words,text"]
        for item in filtered {
            let escaped = "\"" + item.text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            rows.append("\(formatter.string(from: item.createdAt)),\(item.backend),\(item.appBundleID ?? ""),\(item.wordCount),\(escaped)")
        }
        return rows.joined(separator: "\n")
    }
}

/// Shared by search, rows and inspector; missing apps are cached as bundle IDs too.
@MainActor
private enum HistoryAppNames {
    private static var cache: [String: String] = [:]

    static func name(for bundleID: String) -> String {
        if let cached = cache[bundleID] { return cached }
        let name: String
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        } else {
            name = bundleID
        }
        cache[bundleID] = name
        return name
    }
}

private struct HistoryEntryRow: View {
    let item: Transcription
    let sourceApp: String
    let query: String
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(sourceApp).font(.callout.weight(.semibold)).foregroundStyle(Theme.primaryText)
                Spacer()
                Text(item.createdAt, format: .dateTime.hour().minute())
                    .font(.callout.monospacedDigit()).foregroundStyle(Theme.secondaryText)
            }
            Text(highlighted).font(.body).foregroundStyle(Theme.primaryText).lineLimit(2)
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: copy)
            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    private var highlighted: AttributedString {
        var attributed = AttributedString(item.text)
        guard !query.isEmpty else { return attributed }
        let text = item.text
        var from = text.startIndex
        while from < text.endIndex,
              let r = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex, locale: .current),
              !r.isEmpty {
            if let lo = AttributedString.Index(r.lowerBound, within: attributed),
               let hi = AttributedString.Index(r.upperBound, within: attributed) {
                attributed[lo..<hi].backgroundColor = Theme.peach
            }
            from = r.upperBound
        }
        return attributed
    }

    private func copy() {
        Feedback.shared.copy(item.text)
    }
}
