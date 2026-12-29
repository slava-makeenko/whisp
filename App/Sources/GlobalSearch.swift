import SwiftData
import SwiftUI
import WhispCore

/// A search result on its way to the section that shows it.
struct SearchRequest: Equatable {
    let hit: SearchHit
    let query: String
    let id = UUID()   // opening the same result twice goes there twice
}

/// The ⌘K panel: one search over dictations, files and meetings.
struct GlobalSearch: View {
    @Environment(AppRuntime.self) private var runtime
    @Environment(\.modelContext) private var modelContext
    @State private var query = ""
    @State private var hits: [SearchHit] = []
    /// What `hits` were found for; behind `query` while typing.
    @State private var searched = ""
    @State private var selected: String?
    @State private var archive: ArchiveSearch?
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.2).ignoresSafeArea()
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                field
                Rectangle().fill(Theme.hairline).frame(height: 1)
                results
            }
            .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairlineStrong))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
            .frame(maxWidth: 640)
            .padding(.horizontal, 24).padding(.vertical, 56)
        }
        .task {
            // Right after the panel appears the window may still refuse to move the keyboard focus to it.
            for _ in 0..<10 {
                if !focused { focused = true }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        .task(id: query) { await search() }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
            TextField("Search dictations, files and meetings", text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { if let hit = hits.first(where: { $0.id == selected }) { open(hit) } }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) { close(); return .handled }
            Button("Close", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly).buttonStyle(.whisp(.quiet)).help("Close")
        }
        .font(.title3).foregroundStyle(Theme.primaryText)
        .padding(.leading, 18).padding(.trailing, 12).padding(.vertical, 12)
    }

    @ViewBuilder private var results: some View {
        if hits.isEmpty {
            Text(searched.isEmpty ? "Type at least two letters." : "No search results")
                .font(.callout).foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity).padding(.vertical, 28)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(SearchHit.Source.allCases, id: \.self) { source in
                            let found = hits.filter { $0.source == source }
                            if !found.isEmpty {
                                Text(LocalizedStringKey(source.section.title))
                                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.secondaryText)
                                    .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 2)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(found) { hit in
                                    Button { open(hit) } label: { SearchHitRow(hit: hit, query: searched) }
                                        .buttonStyle(.hover(10))
                                        .background(Theme.accent.opacity(hit.id == selected ? 0.15 : 0),
                                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .accessibilityAddTraits(hit.id == selected ? .isSelected : [])
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 10)
                }
                .onChange(of: selected) { _, id in if let id { proxy.scrollTo(id) } }
            }
            .frame(maxHeight: 460)
            .fixedSize(horizontal: false, vertical: hits.count < 4)
        }
    }

    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2 else { hits = []; searched = ""; return }
        do {
            try await Task.sleep(for: .milliseconds(120))   // wait for a pause in typing
            if archive == nil {
                // A model actor made on the main thread would also work there.
                let container = modelContext.container
                archive = await Task.detached { ArchiveSearch(modelContainer: container) }.value
            }
            guard let found = try await archive?.hits(for: text) else { return }
            try Task.checkCancellation()
            hits = found
            searched = text
            selected = found.first?.id
        } catch is CancellationError {
        } catch {
            Log.general.error("search failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard let index = hits.firstIndex(where: { $0.id == selected }) else { return .ignored }
        selected = hits[min(max(0, index + step), hits.count - 1)].id
        return .handled
    }

    private func open(_ hit: SearchHit) {
        runtime.searchRequest = SearchRequest(hit: hit, query: searched)
        runtime.section = hit.source.section
        close()
    }

    private func close() { runtime.isSearching = false }
}

private struct SearchHitRow: View {
    let hit: SearchHit
    let query: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: hit.source.section.symbol).foregroundStyle(Theme.accent).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title.highlighting(query)).fontWeight(.semibold).lineLimit(1)
                    Spacer()
                    Text(hit.createdAt, format: .dateTime.day().month().year())
                        .monospacedDigit().foregroundStyle(Theme.secondaryText)
                }
                .font(.callout)
                Text(excerpt).lineLimit(2).multilineTextAlignment(.leading)
                if hit.more > 0 {
                    Text("\(hit.more) more here").font(.callout).foregroundStyle(Theme.secondaryText)
                }
            }
        }
        .foregroundStyle(Theme.primaryText)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        switch hit.source {
        case .dictation: HistoryAppNames.name(for: hit.appBundleID)
        case .meeting, .file: hit.title.isEmpty ? L10n.text("Meeting") : hit.title
        }
    }

    private var excerpt: AttributedString {
        var lead = AttributedString()
        if let start = hit.start {
            lead = AttributedString(MeetingPlayer.time(start) + "  ")
            lead.foregroundColor = Theme.accent
        }
        if let speaker = hit.speaker {
            var name = (SpeakerNames.display(speaker) + ": ").highlighting(query)
            name.inlinePresentationIntent = .stronglyEmphasized
            lead += name
        }
        return lead + hit.text.highlighting(query)
    }
}

extension SearchHit.Source {
    var section: RootView.Section {
        switch self {
        case .meeting:   .conference
        case .file:      .files
        case .dictation: .history
        }
    }
}

extension String {
    /// The text with every occurrence of the searched words marked.
    @MainActor func highlighting(_ query: String) -> AttributedString {
        var attributed = AttributedString(self)
        var from = startIndex
        while !query.isEmpty, from < endIndex, let match = TextSearch.range(of: query, in: self, from: from), !match.isEmpty {
            if let lower = AttributedString.Index(match.lowerBound, within: attributed),
               let upper = AttributedString.Index(match.upperBound, within: attributed) {
                attributed[lower..<upper].backgroundColor = Theme.peach
                attributed[lower..<upper].foregroundColor = Theme.peachInk   // the mark is light in dark mode too
            }
            from = match.upperBound
        }
        return attributed
    }
}

extension [String] {
    /// Whether any of the texts contains what was typed into a search field.
    func match(_ search: String) -> Bool { contains { TextSearch.range(of: search, in: $0) != nil } }
}

extension View {
    /// Keeps the selected row of a list in sight when something else than a click selects it.
    func scrolls(to id: UUID?) -> some View {
        ScrollViewReader { proxy in
            onChange(of: id, initial: true) { if let id { proxy.scrollTo(id) } }
        }
    }
}
