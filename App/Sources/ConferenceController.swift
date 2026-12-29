import Foundation
import AppKit
import SwiftData
import Observation
import WhispASR
import WhispAudio
import WhispCore

/// Drives Conference Mode: records the mic + system audio and, on stop, saves a `Conference` and
/// queues it for transcription. The two are independent — a new meeting can be recorded while earlier
/// ones are still being transcribed. Separate from `DictationController`: long-form, dual-source, no
/// live injection and **no media ducking/VAD** (the meeting must keep playing for the tap to capture it).
@MainActor
@Observable
final class ConferenceController {
    /// Where a saved meeting is in the transcription queue.
    enum Activity: Equatable { case waiting, preparing, transcribing(Double) }

    private(set) var isRecording = false
    private(set) var recordingStartedAt: Date?
    /// Live "mute me" during a recording — your voice is dropped, the other side keeps recording.
    private(set) var micMuted = false
    private(set) var levels = ConferenceLevels(mic: 0, system: 0)
    /// What is wrong with the recording right now, while it can still be fixed.
    private(set) var problem: MeetingMonitor.Problem?
    private(set) var activities: [UUID: Activity] = [:]
    /// The meeting being worked on, for the notch.
    var currentActivity: Activity? { activities.values.first { $0 != .waiting } }

    @ObservationIgnored private let container: ModelContainer
    @ObservationIgnored private let capturer: any ConferenceCapturing
    @ObservationIgnored private let microphoneAllowed: @MainActor () async -> Bool
    @ObservationIgnored private let correct: @Sendable (String) async -> String

    @ObservationIgnored private var starting = false
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var recordingID = UUID()
    @ObservationIgnored private var sourceApp: NSRunningApplication?
    @ObservationIgnored private var monitor = MeetingMonitor(startedAt: .now)
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var lastRestart = Date.distantPast
    @ObservationIgnored private var missedOtherSide = false
    @ObservationIgnored private var peak = ConferenceLevels(mic: 0, system: 0)
    @ObservationIgnored private var lastLevelUpdate = Date.distantPast

    @ObservationIgnored private var queue: [UUID] = []
    @ObservationIgnored private var resumed = Set<UUID>()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var job: Task<ConferenceTranscriber.Result, Error>?

    init(container: ModelContainer, capturer: any ConferenceCapturing = ConferenceCapturer(),
         microphoneAllowed: @escaping @MainActor () async -> Bool = { await AVAudioEngineCapturer.microphoneAllowed() },
         correct: @escaping @Sendable (String) async -> String) {
        self.container = container
        self.capturer = capturer
        self.microphoneAllowed = microphoneAllowed
        self.correct = correct
        // One reader for the capturer's whole life: cancelling it would end the stream for good.
        let stream = capturer.levels
        Task { [weak self] in for await value in stream { self?.received(value) } }
    }

    // MARK: - Recording

    func toggle() {
        if isRecording { stop() } else { Task { await start() } }
    }

    /// Mute/unmute your own microphone mid-recording. No-op unless a recording is in progress.
    func toggleMute() {
        guard isRecording else { return }
        micMuted.toggle()
        capturer.setMuted(micMuted)
    }

    private func start() async {
        guard !isRecording, !starting else { return }
        starting = true
        defer { starting = false }
        sourceApp = NSWorkspace.shared.frontmostApplication
        guard await microphoneAllowed() else {
            Feedback.shared.announce(L10n.key(DictationController.friendlyError(CaptureError.permissionDenied)))
            return
        }
        let id = UUID()
        do {
            let directory = try AppConstants.conferenceRecordingsDirectory()
            try capturer.start(writingTo: directory.appendingPathComponent("\(id.uuidString).\(LiveRecording.fileExtension)"))
        } catch {
            Log.asr.error("meeting recording failed to start: \(String(describing: error), privacy: .public)")
            let reason: String = if case ConferenceCaptureError.tapCreationFailed = error {
                L10n.text("Couldn't record the Mac's sound. Allow whisp in System Settings → Privacy & Security → Screen & System Audio Recording.")
            } else {
                L10n.text("Couldn't start recording the meeting. Check the microphone in Settings → Audio and try again.")
            }
            Feedback.shared.announce(reason)
            return
        }
        recordingID = id
        recordingStartedAt = .now
        micMuted = false
        problem = nil
        missedOtherSide = false
        monitor = MeetingMonitor(startedAt: .now)
        isRecording = true
        // Keep capture alive while another app is focused (App Nap would throttle the IO proc).
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "whisp conference recording")
        watch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.checkRecording()
            }
        }
    }

    /// Levels arrive about a hundred times a second; views get the peak ten times a second.
    private func received(_ value: ConferenceLevels) {
        guard isRecording else { return }
        let now = Date.now
        monitor.received(value, at: now)
        peak = ConferenceLevels(mic: max(peak.mic, value.mic), system: max(peak.system, value.system))
        guard now.timeIntervalSince(lastLevelUpdate) >= 0.1 else { return }
        lastLevelUpdate = now
        levels = peak
        peak = ConferenceLevels(mic: 0, system: 0)
    }

    private func checkRecording() {
        guard isRecording else { return }
        if capturer.writeFailed {   // nothing more reaches the disk: keep what there is and say so
            stop()
            Feedback.shared.announce(L10n.text("Recording stopped: the file can't be written. Check free disk space."))
            return
        }
        let found = monitor.check(at: .now, muted: micMuted, otherAppsPlaying: SystemAudioActivity.otherAppsArePlaying())
        if found == .stalled, Date.now.timeIntervalSince(lastRestart) > 8 {   // give a reopened device time to start
            lastRestart = .now
            do { try capturer.restart() }
            catch { Log.asr.error("meeting recording failed to restart: \(String(describing: error), privacy: .public)") }
        }
        if found == .otherSideSilent { missedOtherSide = true }
        guard found != problem else { return }
        problem = found
        if let found { Feedback.shared.announce(L10n.key(found.message)) }
    }

    private func stop() {
        guard isRecording, let started = recordingStartedAt else { return }
        watch?.cancel(); watch = nil
        capturer.stop()
        isRecording = false
        levels = ConferenceLevels(mic: 0, system: 0)
        micMuted = false
        problem = nil
        recordingStartedAt = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }

        let appName = (sourceApp?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : sourceApp?.localizedName)
            ?? L10n.text("Meeting")
        let date = started.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale))
        let meeting = Conference(title: "\(appName) · \(date)", audioFileName: "\(recordingID.uuidString).\(LiveRecording.fileExtension)",
                                 createdAt: started, durationMs: Int(Date.now.timeIntervalSince(started) * 1000),
                                 sourceAppBundleID: sourceApp?.bundleIdentifier)
        let nothingCaptured = capturer.maxMicLevel <= Self.silenceThreshold && capturer.maxSystemLevel <= Self.silenceThreshold
        meeting.status = nothingCaptured ? .noAudio : .pending
        var notes: [String] = []
        if missedOtherSide, capturer.maxSystemLevel <= Self.silenceThreshold { notes.append(Self.onlyMicrophoneNote) }
        if capturer.writeFailed { notes.append(Self.cutShortNote) }
        meeting.statusDetail = notes.joined(separator: "\n")
        container.mainContext.insert(meeting)
        save()
        let id = meeting.id
        if nothingCaptured {
            Feedback.shared.announce(L10n.text("The meeting was recorded without any sound."))
            Task { await package(id) }
        } else {
            activities[id] = .waiting
            Task { await package(id); enqueue(id) }
        }
    }

    /// Turns the crash-proof stream into a regular `.m4a`. Whatever goes wrong, the meeting keeps
    /// pointing at a file that exists: the stream goes away only after the new name is saved.
    private func package(_ id: UUID) async {
        guard let live = meeting(id)?.audioURL, live.pathExtension == LiveRecording.fileExtension else { return }
        do {
            let packaged = try await LiveRecording.package(live)
            guard let meeting = meeting(id) else {   // deleted meanwhile
                try? FileManager.default.removeItem(at: packaged)
                return
            }
            meeting.audioFileName = packaged.lastPathComponent
            try container.mainContext.save()
            try? FileManager.default.removeItem(at: live)
        } catch {
            Log.asr.error("packaging a recording failed, keeping the stream: \(String(describing: error), privacy: .public)")
        }
    }

    /// Below this peak RMS a source is treated as silent (no audio captured).
    private static let silenceThreshold: Float = 0.0008
    // Stored in `statusDetail`, one per line, and translated when shown.
    static let onlyMicrophoneNote = "The other side wasn't recorded, only your microphone. Allow whisp in System Settings → Privacy & Security → Screen & System Audio Recording."
    static let recoveredNote = "whisp closed unexpectedly during this meeting. Everything recorded up to that moment was recovered."
    static let cutShortNote = "The end of the recording is missing: the file couldn't be written."
    static let skippedNote = "Some fragments couldn't be recognized and are missing from the text."
    static let speakersNote = "Participants couldn't be told apart, so the other side is shown as one speaker."

    // MARK: - Transcription

    /// Also the "Transcribe again" command: an existing transcript stays until the new one is ready.
    func transcribe(_ meeting: Conference) {
        guard activities[meeting.id] == nil else { return }
        if meeting.transcript.isEmpty { meeting.status = .pending }
        meeting.statusDetail = meeting.statusDetail.split(separator: "\n").map(String.init)
            .filter { [Self.onlyMicrophoneNote, Self.cutShortNote, Self.recoveredNote].contains($0) }.joined(separator: "\n")
        save()
        enqueue(meeting.id)
    }

    /// Call before deleting a meeting.
    func cancelTranscription(of id: UUID) {
        queue.removeAll { $0 == id }
        if activities[id] != nil, activities[id] != .waiting { job?.cancel() }
        activities[id] = nil
    }

    /// Recordings a crash or a power cut left without a meeting.
    private func recoverAbandoned() {
        // Another copy of whisp may be recording into the same folder right now.
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count <= 1,
              let directory = try? AppConstants.conferenceRecordingsDirectory(),
              let meetings = try? container.mainContext.fetch(FetchDescriptor<Conference>()) else { return }
        let found = LiveRecording.abandoned(in: directory, known: Set(meetings.map(\.audioFileName)))
        guard !found.isEmpty else { return }
        for recording in found {
            let date = recording.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale))
            let meeting = Conference(title: "\(L10n.text("Meeting")) · \(date)", audioFileName: recording.url.lastPathComponent,
                                     createdAt: recording.startedAt, durationMs: Int(recording.duration * 1000))
            meeting.status = .pending
            meeting.statusDetail = Self.recoveredNote
            container.mainContext.insert(meeting)
        }
        save()
        Feedback.shared.announce(L10n.text("Recovered a meeting that was interrupted by a crash."), .success)
    }

    /// Meetings whose recording or transcription a quit or a crash interrupted.
    func resumeUnfinished() {
        recoverAbandoned()
        MeetingNotes.shared.addMissing(in: container.mainContext)
        let pending = Conference.Status.pending.rawValue, resumedRaw = Conference.Status.resumed.rawValue
        let unfinished = (try? container.mainContext.fetch(FetchDescriptor<Conference>(
            predicate: #Predicate { $0.statusRaw == pending || $0.statusRaw == resumedRaw },
            sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        for meeting in unfinished {
            // The previous attempt didn't survive: don't let one recording crash every launch.
            if meeting.status == .resumed { meeting.status = .interrupted; continue }
            resumed.insert(meeting.id)
            enqueue(meeting.id)
        }
        save()
    }

    func prepareForTermination() {
        stop()
        for id in activities.keys {
            if let meeting = meeting(id), meeting.status == .resumed { meeting.status = .pending }   // a clean quit isn't a crash
        }
        save()
    }

    private func enqueue(_ id: UUID) {
        queue.append(id)
        activities[id] = .waiting
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !self.queue.isEmpty { await self.process(self.queue.removeFirst()) }
            self?.worker = nil
        }
    }

    /// The model object can be deleted while transcription runs, so it is looked up again every time.
    private func meeting(_ id: UUID) -> Conference? {
        try? container.mainContext.fetch(FetchDescriptor<Conference>(predicate: #Predicate { $0.id == id })).first
    }

    private func process(_ id: UUID) async {
        defer { activities[id] = nil }
        await package(id)   // left over when the app quit right after the recording
        guard let meeting = meeting(id), let url = meeting.audioURL else { return }
        activities[id] = .preparing
        let replacing = !meeting.transcript.isEmpty && meeting.status == .finished
        if resumed.remove(id) != nil { meeting.status = .resumed; save() }

        let mode = ConferenceMode(rawValue: UserDefaults.standard.string(forKey: "conferenceMode") ?? "") ?? .duo
        let transcriber = ConferenceTranscriber(router: TranscriptionBackends.makeRouter(),
                                                options: RuntimeSettings.stored.transcriptionOptions, correct: correct)
        let task = Task.detached(priority: .userInitiated) {
            try await transcriber.transcribe(url, mode: mode) { [weak self] update in
                await self?.show(update, for: id, partialText: !replacing)
            }
        }
        job = task
        let outcome = await task.result
        job = nil

        guard let meeting = self.meeting(id), activities[id] != nil else { return }   // deleted meanwhile
        switch outcome {
        case .success(let result):
            if result.text.isEmpty, replacing {
                Feedback.shared.toast(L10n.text("No speech was found. The previous transcript is kept."), .warning)
                return
            }
            setTranscript(result.text, of: meeting)
            meeting.status = result.text.isEmpty ? .noSpeech : .finished
            if result.skippedFragments > 0 { addNote(Self.skippedNote, to: meeting) }
            if result.speakersNotSeparated { addNote(Self.speakersNote, to: meeting) }
        case .failure(let error):
            Log.asr.error("meeting transcription failed: \(String(describing: error), privacy: .public)")
            let reason = Self.reason(error)
            if replacing {
                Feedback.shared.toast("\(L10n.key(reason)) \(L10n.text("The previous transcript is kept."))", .warning)
                return
            }
            meeting.status = .failed
            addNote(reason, to: meeting)
        }
        save()
        MeetingNotes.shared.update(meeting)
    }

    private func show(_ update: ConferenceTranscriber.Update, for id: UUID, partialText: Bool) {
        guard activities[id] != nil, let meeting = meeting(id) else { return }
        activities[id] = .transcribing(update.progress)
        if partialText { setTranscript(update.text, of: meeting) }
    }

    private func setTranscript(_ text: String, of meeting: Conference) {
        guard meeting.transcript != text else { return }
        meeting.transcript = text
        meeting.wordCount = text.split(whereSeparator: \.isWhitespace).count
    }

    private func addNote(_ note: String, to meeting: Conference) {
        meeting.statusDetail += (meeting.statusDetail.isEmpty ? "" : "\n") + note
    }

    private static func reason(_ error: Error) -> String {
        switch error {
        case ConferenceTranscriptionError.unreadableRecording:
            "The recording can't be opened. The file is missing or damaged."
        case ConferenceTranscriptionError.recognitionFailed:
            "Speech recognition failed. Please try again."
        default:
            DictationController.friendlyError(error)
        }
    }

    private func save() {
        do { try container.mainContext.save() }
        catch {
            Log.asr.error("saving a meeting failed: \(String(describing: error), privacy: .public)")
            Feedback.shared.announce(L10n.text("Couldn't save the meeting. Check free disk space."))
        }
    }
}

extension MeetingMonitor.Problem {
    /// English key for the UI to translate.
    var message: String {
        switch self {
        case .stalled:         "No sound is coming in. Reconnecting to the microphone…"
        case .otherSideSilent: "The other side isn't being recorded. Allow whisp in System Settings → Privacy & Security → Screen & System Audio Recording."
        case .micSilent:       "Your microphone is silent. Check the input device in Settings → Audio."
        }
    }
}

extension ConferenceMode {
    var title: String {
        switch self {
        case .mono:     "Mono"
        case .duo:      "Duo (Me / Participant)"
        case .speakers: "Speakers (multiple participants)"
        }
    }
    /// Shown under each option — what it does + the meeting length it's suited to.
    var hint: String {
        switch self {
        case .mono:     "One combined transcript, no speaker split. Works for meetings of any length."
        case .duo:      "Splits you vs the remote side by audio channel. Best for 1-on-1, up to ~1 hour."
        case .speakers: "Detects individual participants (Participant 1, 2…) on the remote side. Best for meetings up to ~20–30 min — diarization needs time and memory."
        }
    }
}
