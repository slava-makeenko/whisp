import SwiftUI
import AppKit
import Combine
import Observation
import WhispCore

/// A click-through pill on every Space, with separate non-activating panels for meeting buttons.
@MainActor
final class NotchRecorderController {
    private var panel: NSPanel?
    private var pillHost: NotchHostingView<NotchPillView>?
    private var buttonPanels: [NotchMeetingControl: NSPanel] = [:]
    private var buttonFrames: [NotchMeetingControl: CGRect] = [:]
    private var meetingRecording = false
    private let panelW: CGFloat = 340
    private let panelH: CGFloat = 130   // pill + a caption of a few lines; clicks pass through

    func attach(dictation: DictationController, conference: ConferenceController, files: FileQueueModel) {
        guard panel == nil else { return }
        let panel = NotchPanel(
            contentRect: NSRect(x: 0, y: 0, width: panelW, height: panelH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        // Keep the notch visible over fullscreen apps and Stage Manager.
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let host = NotchHostingView(rootView: NotchPillView(
            dictation: dictation, conference: conference, files: files,
            meetingRecording: conference.isRecording,
            updateButtonFrames: { [weak self] frames in
                self?.buttonFrames = frames
                self?.positionButtonPanels()
            }))
        host.sizingOptions = []
        host.setFrameSize(NSSize(width: panelW, height: panelH))
        panel.contentView = host
        self.panel = panel
        pillHost = host

        position(panel)
        panel.orderFrontRegardless()
        DispatchQueue.main.async { self.position(panel) }

        // Reuse the previous mute-panel configuration for both controls. The main pill never
        // receives clicks; each button panel covers only its 28 pt circle plus a 2 pt hit margin.
        for control in NotchMeetingControl.allCases {
            let buttonPanel = NotchPanel(
                contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            buttonPanel.isFloatingPanel = true
            buttonPanel.level = .screenSaver
            buttonPanel.backgroundColor = .clear
            buttonPanel.isOpaque = false
            buttonPanel.hasShadow = false
            buttonPanel.ignoresMouseEvents = false
            buttonPanel.becomesKeyOnlyIfNeeded = true
            buttonPanel.hidesOnDeactivate = false
            buttonPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let buttonHost = NotchHostingView(rootView: NotchMeetingButton(
                conference: conference, control: control, muted: conference.micMuted))
            buttonHost.sizingOptions = []
            buttonHost.setFrameSize(NSSize(width: 32, height: 32))
            buttonPanel.contentView = buttonHost
            buttonPanels[control] = buttonPanel
        }
        observeConferenceState(conference)

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel else { return }
                self.position(panel)
            }
        }
    }

    private func position(_ panel: NSPanel) {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
        guard let screen else { return }
        let menuBar = max(screen.safeAreaInsets.top, NSStatusBar.system.thickness)
        panel.setFrameOrigin(NSPoint(x: screen.frame.midX - panelW / 2,
                                     y: screen.frame.maxY - menuBar - panelH))
        positionButtonPanels()
    }

    /// Re-arm Observation as in the previous mute panel; visibility does not depend on a timer
    /// or on dictation's state. Update the detached hosts explicitly for recording/mute changes.
    private func observeConferenceState(_ conference: ConferenceController) {
        withObservationTracking {
            _ = conference.isRecording
            _ = conference.micMuted
        } onChange: { [weak self, weak conference] in
            Task { @MainActor in
                guard let self, let conference else { return }
                self.observeConferenceState(conference)
            }
        }
        meetingRecording = conference.isRecording
        pillHost?.rootView.meetingRecording = meetingRecording
        if !meetingRecording { buttonFrames = [:] }
        for buttonPanel in buttonPanels.values {
            if let host = buttonPanel.contentView as? NotchHostingView<NotchMeetingButton> {
                host.rootView.muted = conference.micMuted
            }
        }
        positionButtonPanels()
    }

    private func positionButtonPanels() {
        guard let panel else { return }
        for (control, buttonPanel) in buttonPanels {
            guard meetingRecording, let frame = buttonFrames[control], !frame.isEmpty else {
                buttonPanel.orderOut(nil)
                continue
            }
            // SwiftUI reports top-left coordinates; AppKit screen coordinates start at bottom-left.
            buttonPanel.setFrame(NSRect(x: panel.frame.minX + frame.minX,
                                        y: panel.frame.maxY - frame.maxY,
                                        width: frame.width, height: frame.height), display: true)
            if !buttonPanel.isVisible { buttonPanel.orderFrontRegardless() }
        }
    }
}

@MainActor
private final class NotchPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class NotchHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private enum NotchMeetingControl: Hashable, CaseIterable { case mute, stop }

private struct NotchButtonFrames: PreferenceKey {
    static var defaultValue: [NotchMeetingControl: CGRect] { [:] }
    static func reduce(value: inout [NotchMeetingControl: CGRect], nextValue: () -> [NotchMeetingControl: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Detached hosting views poll for levels, elapsed time and insertion feedback. Meeting controls
/// live in separate panels; their visibility is driven by Observation in the controller.
@MainActor
struct NotchPillView: View {
    let dictation: DictationController
    let conference: ConferenceController
    let files: FileQueueModel
    var meetingRecording: Bool
    fileprivate let updateButtonFrames: ([NotchMeetingControl: CGRect]) -> Void

    private enum Mode: Hashable { case idle, dictation, meeting, working, inserted }

    @AppStorage(ThemePalette.storageKey) private var themePalette = ThemePalette.default.rawValue   // re-render on palette change
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glassNamespace
    @State private var mode: Mode = .idle
    @State private var level: Float = 0
    @State private var elapsed = "0:00"
    @State private var meetingElapsed = "0:00"
    @State private var liveText = ""
    @State private var working = ""
    @State private var lastState = DictationController.State.idle
    private let feedback = Feedback.shared
    @State private var now = Date()
    @State private var lastInsertionCount = 0
    @State private var insertedUntil: Date?
    private let ticker = Timer.publish(every: 0.04, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 4) {
            GlassEffectContainer {
                pillContent
                    .frame(width: pillWidth, height: pillHeight)
                    .glassEffect(.regular, in: Capsule())
                    .glassEffectID("notch-pill", in: glassNamespace)
                    .glassEffectTransition(reduceMotion || meetingRecording ? .identity : .matchedGeometry)
                    .background(.black, in: Capsule())
            }
            // Button windows use layout bounds, so keep meeting layout changes instantaneous.
            .animation(reduceMotion || meetingRecording ? nil : .spring(duration: 0.35), value: mode)

            if let message = feedback.announcement {
                Label(message.text, systemImage: message.kind == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.white, message.kind == .success ? Theme.accent : .yellow)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(maxWidth: 330)
                    .transition(.opacity)
            } else if mode == .dictation, !liveText.isEmpty {
                Text(verbatim: liveText)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(maxWidth: 320)
                    .background(.black, in: Capsule())
                    .transition(.opacity)
            }
        }
        .foregroundStyle(.white)
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(name: "notchPanel")
        .onPreferenceChange(NotchButtonFrames.self) { updateButtonFrames($0) }
        .onAppear { lastInsertionCount = dictation.successfulInsertionCount }
        .onReceive(ticker) { tick($0) }
    }

    @ViewBuilder private var pillContent: some View {
        if meetingRecording {
            HStack(spacing: 12) {
                if mode != .meeting && mode != .idle {
                    dictationContent.frame(width: 140)
                }
                meetingContent
                    .frame(width: 176, alignment: .trailing)
            }
            .padding(.horizontal, 10)
        } else {
            dictationContent
        }
    }

    private var dictationContent: some View {
        stateContent
            .id(mode)
            .transition(.opacity)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : nil, value: mode)
    }

    @ViewBuilder private var stateContent: some View {
        switch mode {
        case .idle:
            Circle().fill(Theme.accent).frame(width: 5, height: 5)
                .accessibilityLabel("Ready when you are")
        case .dictation:
            HStack(spacing: 10) {
                if reduceMotion {
                    Image(systemName: "mic.fill").font(.callout)
                } else {
                    EqualizerBars(time: now.timeIntervalSinceReferenceDate, level: level)
                        .frame(width: 56, height: 18)
                        .accessibilityHidden(true)
                }
                timer(elapsed)
            }
        case .meeting:
            EmptyView()   // rendered independently of dictation in meetingContent
        case .working:
            HStack(spacing: 8) {
                spinner
                Text(verbatim: working).font(.callout.monospacedDigit()).lineLimit(1)
            }
        case .inserted:
            Image(systemName: "checkmark")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .accessibilityLabel("Inserted")
        }
    }

    private var meetingContent: some View {
        HStack(spacing: 10) {
            if conference.problem == nil {
                Circle().fill(Theme.danger).frame(width: 6, height: 6)
                    .accessibilityLabel("Recording…")
            } else {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.yellow)
                    .accessibilityLabel("Something is wrong with the recording")
            }
            timer(meetingElapsed)
                .frame(minWidth: 44)
            // Reserve space only. The corresponding panels draw and handle the buttons.
            ForEach(NotchMeetingControl.allCases, id: \.self) { control in
                Color.clear.frame(width: 32, height: 32)
                    .background(buttonBounds(control))
                    .accessibilityHidden(true)
            }
        }
        .font(.callout.weight(.semibold))
    }

    private var spinner: some View {
        ProgressView().controlSize(.small).tint(.white)
    }

    private func timer(_ time: String) -> some View {
        Text(verbatim: time)
            .font(.custom(GeistFont.monoName(.medium), size: 13, relativeTo: .callout))
            .monospacedDigit()
    }

    private func buttonBounds(_ control: NotchMeetingControl) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(key: NotchButtonFrames.self,
                                   value: [control: geometry.frame(in: .named("notchPanel"))])
        }
    }

    /// What whisp is busy with: the dictation in progress first, then meetings, then files.
    private func workText(_ state: DictationController.State) -> String? {
        switch state {
        case .preparing:
            return dictation.engineStatus == .loading ? L10n.text("Loading model…") : L10n.text("Preparing…")
        case .transcribing: return L10n.text("Transcribing")
        case .formatting:   return L10n.text("Formatting")
        case .injecting:    return L10n.text("Inserting…")
        case .idle, .recording, .error: break
        }
        switch conference.currentActivity {
        case .transcribing(let progress): return L10n.text("Meeting · \(Int(progress * 100))%")
        case .preparing, .waiting:        return L10n.text("Meeting · loading…")
        case nil: break
        }
        guard let job = files.running, case .running(let progress) = job.state else { return nil }
        return switch job.stage {
        case .transcribing: L10n.text("File · \(Int(progress * 100))%")
        case .formatting:   L10n.text("File · formatting…")
        default:            L10n.text("File · loading…")
        }
    }

    private var pillWidth: CGFloat {
        if meetingRecording {
            return mode == .meeting || mode == .idle ? 196 : 340
        }
        switch mode {
        case .idle: return 46
        case .working: return 196
        case .dictation: return 154
        case .meeting: return 196
        case .inserted: return 46
        }
    }

    private var pillHeight: CGFloat { mode == .idle && !meetingRecording ? 14 : 36 }

    private func tick(_ t: Date) {
        let state = dictation.state
        if state == .idle, dictation.successfulInsertionCount > lastInsertionCount {
            insertedUntil = t.addingTimeInterval(0.8)
            lastInsertionCount = dictation.successfulInsertionCount
        }
        if state == .preparing || state == .recording {
            insertedUntil = nil
            lastInsertionCount = dictation.successfulInsertionCount
        }

        if state != lastState {
            lastState = state
            if case .error(let reason) = state { feedback.announce(L10n.key(reason)) }
        }

        let next: Mode
        let work = workText(state)
        if state == .recording { next = .dictation }
        else if state != .idle, let work { next = .working; working = work }
        else if let until = insertedUntil, t < until { next = .inserted }
        else if meetingRecording { next = .meeting }
        else if let work { next = .working; if working != work { working = work } }
        else { next = .idle }
        if next != mode { mode = next }
        if meetingRecording {
            let seconds = max(0, Int(t.timeIntervalSince(conference.recordingStartedAt ?? t)))
            let time = String(format: "%d:%02d", seconds / 60, seconds % 60)
            if meetingElapsed != time { meetingElapsed = time }
        }
        guard next == .dictation else {
            if !liveText.isEmpty { liveText = "" }
            return
        }
        let started = dictation.recordingStartedAt
        let seconds = max(0, Int(t.timeIntervalSince(started ?? t)))
        let time = String(format: "%d:%02d", seconds / 60, seconds % 60)
        if elapsed != time { elapsed = time }
        if liveText != dictation.liveText { liveText = dictation.liveText }
        if !reduceMotion {
            level = dictation.level
            now = t
        }
    }
}

/// Standard buttons fire on mouse-up inside their hit area, without activating or keying whisp.
@MainActor
private struct NotchMeetingButton: View {
    let conference: ConferenceController
    let control: NotchMeetingControl
    var muted: Bool
    @State private var hovering = false

    private var label: Text {
        control == .stop ? Text("Stop recording")
            : (muted ? Text("Unmute microphone") : Text("Mute microphone"))
    }

    var body: some View {
        Button {
            guard conference.isRecording else { return }
            if control == .mute { conference.toggleMute() }
            else { conference.toggle() }
        } label: {
            Image(systemName: control == .stop ? "stop.fill" : (muted ? "mic.slash.fill" : "mic.fill"))
                .foregroundStyle(control == .stop || muted ? Theme.danger : .white)
                .frame(width: 28, height: 28)
                .background(control == .stop || muted ? Theme.danger.opacity(hovering ? 0.4 : 0.2) : .white.opacity(hovering ? 0.25 : 0.1), in: Circle())
                .padding(2)
                .contentShape(Rectangle())
        }
        .font(.callout.weight(.semibold))
        .buttonStyle(NotchPressStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct NotchPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.9 : 1)
    }
}

/// Centered white spectrum bars that grow up and down from the mid-line. A gentle baseline wave
/// keeps the pill alive even in silence; the live microphone RMS `level` drives the bars toward
/// the full pill height while speaking.
struct EqualizerBars: View {
    var time: TimeInterval
    var level: Float = 1
    var barCount: Int = 12

    var body: some View {
        // RMS is small — amplify and clamp so normal speech reaches the top of the range.
        let speech = min(CGFloat(level) * 10, 1)
        GeometryReader { geo in
            let h = geo.size.height
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<barCount, id: \.self) { index in
                    let base = sin(time * 7 + Double(index) * 0.8)
                    let detail = sin(time * 15 + Double(index) * 1.7) * 0.4
                    let phase = max(0, min(1, ((base + detail) / 1.4 + 1) / 2))   // 0...1
                    let idle = 0.16 + 0.20 * phase            // livelier baseline wave in silence
                    let live = 0.30 + 0.70 * phase            // full-height bounce while speaking
                    let frac = idle + (live - idle) * speech  // blend by the live mic level
                    Capsule()
                        .fill(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: max(3, h * frac))
                }
            }
            .frame(maxHeight: .infinity)
        }
    }
}
