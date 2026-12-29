import SwiftUI
import WhispLLM
import WhispPlatform

enum SummarizerError: Error { case noKey, emptyTranscript }

/// Generates an AI summary of a transcript using the configured cloud provider (e.g. Groq). Requires
/// an API key (same key as text enhancement).
///
/// Long transcripts are summarized map-reduce: split into chunks, summarize each, then merge the
/// partial notes — so an hour-long meeting doesn't overflow the model's context.
enum TranscriptSummarizer {
    /// Rough per-request character budget (provider-agnostic; ~2–3k tokens of input + prompt).
    private static let chunkBudget = 9000

    private static let finalPrompt = """
    You are a meeting assistant. Summarize the meeting content below. Reply in its own language. Use \
    this structure, omitting any section that has nothing:

    **TL;DR** — 1–2 sentences.
    **Key points** — short bullets.
    **Decisions** — what was decided.
    **Action items** — "- [owner] task" bullets.

    Be concise and factual; do not invent details.
    """

    private static let chunkPrompt = """
    This is ONE segment of a longer meeting transcript. Extract its key points, decisions, and action \
    items as concise bullets. No preamble. Reply in the transcript's language.
    """

    static func summarize(_ transcript: String,
                          progress: (@MainActor @Sendable (String) -> Void)? = nil) async throws -> String {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SummarizerError.emptyTranscript }

        guard let key = apiKey else { throw SummarizerError.noKey }
        let enhancer = URLSessionLLMEnhancer(apiKey: key)
        let llmProvider = provider.llmProvider(model: UserDefaults.standard.string(forKey: "enhancementModel") ?? "")

        func call(_ input: String, _ system: String, label: String) async throws -> String {
            await progress?(label)
            return try await enhancer.enhanceWithRetry(input, prompt: system, provider: llmProvider) { delay in
                await progress?(L10n.text("\(label) The provider is busy, retrying in \(delay) s"))
            }
        }

        // Short transcript → one shot.
        if text.count <= chunkBudget { return try await call(text, finalPrompt, label: L10n.text("Summarizing…")) }

        // Map: summarize each chunk into partial notes.
        let parts = TextChunker.chunks(of: text, limit: chunkBudget)
        var notes: [String] = []
        for (index, chunk) in parts.enumerated() {
            notes.append(try await call(chunk, chunkPrompt, label: L10n.text("Part \(index + 1) of \(parts.count)…")))
        }

        // Reduce: collapse the notes until they fit into one request.
        var merged = notes.joined(separator: "\n\n")
        while merged.count > chunkBudget {
            var shorter: [String] = []
            for chunk in TextChunker.chunks(of: merged, limit: chunkBudget) {
                shorter.append(try await call(chunk, chunkPrompt, label: L10n.text("Merging notes…")))
            }
            let next = shorter.joined(separator: "\n\n")
            guard next.count < merged.count else { break }
            merged = next
        }
        return try await call(merged, finalPrompt, label: L10n.text("Finalizing…"))
    }

    static var provider: EnhancementProvider {
        EnhancementProvider(rawValue: UserDefaults.standard.string(forKey: "enhancementProvider") ?? "") ?? .openAI
    }

    /// Local is chosen in Settings, yet the text would leave the Mac: the user has to agree first.
    static var needsConsent: Bool {
        UserDefaults.standard.bool(forKey: "forceLocalEnhancement") && apiKey != nil
    }

    private static var apiKey: String? {
        guard let key = (try? KeychainSecretStore().get(provider.secretKey)) ?? nil, !key.isEmpty else { return nil }
        return key
    }
}

/// Reusable summary block for a transcript detail (conferences + files): a Summarize button, progress,
/// the rendered summary, and regenerate/error states.
struct TranscriptSummaryView: View {
    let id: UUID
    let transcript: String
    let summary: String
    let save: @MainActor (String) throws -> Void
    @Environment(SummaryStore.self) private var store
    @Environment(AppRuntime.self) private var runtime
    @State private var askingToSend = false

    var body: some View {
        let work = store[id]
        let provider = TranscriptSummarizer.provider.displayName
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").font(.body).foregroundStyle(Theme.accent)
                Text("Summary").font(.title3.weight(.semibold)).foregroundStyle(Theme.primaryText)
                Spacer()
                if work.task != nil {
                    Text(work.progress).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.secondaryText)
                    ProgressView().controlSize(.small)
                    Button("Cancel") { store.remove(id) }.buttonStyle(.whisp(.link))
                } else {
                    if !summary.isEmpty {
                        Button("Copy summary", systemImage: "doc.on.doc") {
                            Feedback.shared.copy(summary, confirmation: L10n.text("Summary copied"))
                        }
                        .labelStyle(.iconOnly).buttonStyle(.whisp(.quiet)).help("Copy summary")
                    }
                    Button(LocalizedStringKey(summary.isEmpty ? "Summarize" : "Regenerate")) {
                        if TranscriptSummarizer.needsConsent { askingToSend = true } else { generate() }
                    }
                    .buttonStyle(.whisp())
                    .confirmationDialog("Send the transcript to \(provider)?", isPresented: $askingToSend) {
                        Button("Send and summarize") { generate() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("You chose Local in Settings → AI, but summaries can only be made in the cloud for now. The text will be sent to \(provider); the recording stays on this Mac.")
                    }
                }
            }
            .font(.callout)

            if let error = work.error {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    if work.needsKey {
                        Button("Add a key") { runtime.showSettings(.ai) }.buttonStyle(.whisp())
                    }
                }
            }
            if !summary.isEmpty {
                // Inline-only markdown keeps the model's line breaks and bullets.
                Text((try? AttributedString(markdown: summary, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                     ?? AttributedString(summary))
                    .font(.body).foregroundStyle(Theme.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if work.task == nil, work.error == nil {
                Text("Generate a TL;DR, key points, decisions and action items. The text is sent to \(provider); the recording stays on this Mac.")
                    .font(.callout).foregroundStyle(Theme.mutedText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private func generate() {
        store.generate(for: id, transcript: transcript, save: save)
    }
}
