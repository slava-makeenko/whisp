import SwiftUI
import WhispCore

/// Files being transcribed, with what is happening to each. Shown on Home and in Files.
struct FileJobsList: View {
    @Environment(FileQueueModel.self) private var queue
    @Environment(AppRuntime.self) private var runtime

    var body: some View {
        VStack(spacing: 8) {
            ForEach(queue.jobs) { row($0) }
        }
    }

    private func row(_ job: TranscriptionJob) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if unsaved(job) { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger) } else { icon(job) }
            }
            .frame(width: 18, height: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(job.name)
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                Text(unsaved(job) ? L10n.text("Couldn't save the transcript. Free up disk space and try again.") : Self.status(job))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(isFailed(job) || unsaved(job) ? Theme.danger : Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if case .running(let progress) = job.state {
                    ProgressView(value: job.stage == .transcribing ? min(1, max(0, progress)) : nil)
                        .progressViewStyle(.linear).tint(Theme.accent)
                        .accessibilityLabel(Text(Self.status(job)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let id = queue.savedRecordIDs[job.id] {
                Button("Open") { queue.requestedRecordID = id; runtime.show(.files) }
                    .buttonStyle(.whisp(.link)).help("Open transcription")
            }
            if unsaved(job) {
                Button("Save again") { queue.saveAgain(job) }.buttonStyle(.whisp(.link))
                if case .done(let text) = job.state {
                    Button("Copy") { Feedback.shared.copy(text, confirmation: L10n.text("Transcript copied")) }.buttonStyle(.whisp(.link))
                }
            }
            if isFailed(job) { Button("Retry") { queue.retry(job.id) }.buttonStyle(.whisp(.link)) }
            Button(LocalizedStringKey(job.isFinished ? "Dismiss" : "Cancel"), systemImage: "xmark") { queue.remove(job.id) }
                .labelStyle(.iconOnly).buttonStyle(.whisp(.quiet))
                .help(Text(LocalizedStringKey(job.isFinished ? "Dismiss" : "Cancel")))
        }
        .font(.callout)
        .padding(12)
        .background(Theme.cardBG, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
    }

    private func unsaved(_ job: TranscriptionJob) -> Bool { queue.unsavedIDs.contains(job.id) }
    private func isFailed(_ job: TranscriptionJob) -> Bool { if case .failed = job.state { true } else { false } }

    @ViewBuilder private func icon(_ job: TranscriptionJob) -> some View {
        switch job.state {
        case .queued:  Image(systemName: "clock").foregroundStyle(Theme.mutedText)
        case .running: Image(systemName: "waveform").foregroundStyle(Theme.accent)
        case .done:    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent)
        case .failed:  Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }

    static func status(_ job: TranscriptionJob) -> String {
        switch job.state {
        case .queued: return L10n.text("Waiting for its turn")
        case .running(let progress):
            return switch job.stage {
            case .preparingModel:  L10n.text("Loading the speech model…")
            case .extractingAudio: L10n.text("Reading the audio…")
            case .findingSpeakers: L10n.text("Telling speakers apart…")
            case .transcribing:    L10n.text("Transcribing · \(Int(progress * 100))%")
            case .formatting:      L10n.text("Formatting the text…")
            }
        case .done(let text):
            if text.isEmpty { return L10n.text("No speech was found in this file") }
            return job.skippedFragments > 0
                ? L10n.text("Done. Fragments that couldn't be recognized: \(job.skippedFragments)") : L10n.text("Done")
        case .failed(let reason): return L10n.key(reason)
        }
    }
}
