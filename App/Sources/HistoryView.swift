import SwiftUI
import SwiftData
import AppKit
import UniformTypeIdentifiers
import WhispCore

struct HistoryView: View {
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
            $0.text.range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
                || sourceAppName(for: $0).range(of: searchText, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != nil
        }
        let sections = Dictionary(grouping: filtered) { Calendar.current.startOfDay(for: $0.createdAt) }
            .map { (day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
        let selected = filtered.first { $0.id == selection }

        List(selection: selectionBinding) {
            ForEach(sections, id: \.day) { section in
                Section {
                    ForEach(section.items) { item in
                        HistoryEntryRow(item: item, sourceApp: sourceAppName(for: item)) { delete(item) }
                            .tag(item.id)
                    }
                } header: {
                    if Calendar.current.isDateInToday(section.day) { Text("Today") }
                    else if Calendar.current.isDateInYesterday(section.day) { Text("Yesterday") }
                    else { Text(section.day, format: .dateTime.day().month(.wide).year()) }
                }
            }
        }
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
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
    }

    private func inspector(for item: Transcription) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Dictation").font(.headline)
                Text(item.text).font(.body).textSelection(.enabled)
                Divider()
                LabeledContent("Date") {
                    Text(item.createdAt, format: .dateTime.day().month().year().hour().minute())
                }
                LabeledContent("App", value: sourceAppName(for: item))
                if item.durationMs > 0 {
                    LabeledContent("Duration") {
                        Text(Duration.milliseconds(item.durationMs), format: .time(pattern: .minuteSecond))
                            .monospacedDigit()
                    }
                }
                if item.wordCount > 0 {
                    LabeledContent("Words") { Text(item.wordCount, format: .number) }
                }
                HStack {
                    Button("Copy", systemImage: "doc.on.doc") { copy(item) }
                    Button("Delete", systemImage: "trash", role: .destructive) { delete(item) }
                }
                .buttonStyle(.bordered)
            }
            .foregroundStyle(Theme.primaryText)
            .padding()
        }
        .background(Theme.windowBG)
    }

    private func sourceAppName(for item: Transcription) -> String {
        guard let bundleID = item.appBundleID else { return String(localized: "Unknown app") }
        return HistoryAppNames.name(for: bundleID)
    }

    private func copy(_ item: Transcription) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text, forType: .string)
    }

    private func delete(_ item: Transcription) {
        if selection == item.id { selection = nil; inspectorPresented = false }
        modelContext.delete(item)
        try? modelContext.save()
    }

    private func exportCSV(_ filtered: [Transcription]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "whisp-history.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? csv(for: filtered).write(to: url, atomically: true, encoding: .utf8)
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
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(item.createdAt, format: .dateTime.hour().minute())
                .font(.callout.monospacedDigit()).foregroundStyle(Theme.mutedText)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.text).lineLimit(2).foregroundStyle(Theme.primaryText)
                Text(sourceApp).font(.callout).foregroundStyle(Theme.secondaryText)
            }
            Spacer()
            Button("Copy", systemImage: "doc.on.doc", action: copy)
                .labelStyle(.iconOnly)
            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 6)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: copy)
            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text, forType: .string)
    }
}
