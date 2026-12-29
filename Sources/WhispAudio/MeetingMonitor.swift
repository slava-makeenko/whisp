import CoreAudio
import Foundation

/// Watches a running meeting recording and says what is wrong with it while it can still be fixed.
/// Pure logic: feed it levels as they arrive and a clock tick about once a second.
public struct MeetingMonitor: Sendable {
    public enum Problem: Sendable, Equatable {
        /// Buffers stopped arriving: the input device vanished or the Mac slept.
        case stalled
        /// Another app is playing sound, yet the system channel stays at digital silence.
        case otherSideSilent
        /// The microphone delivers digital silence although it isn't muted.
        case micSilent
    }

    /// Longer than a Bluetooth headset needs to switch to its microphone.
    static let stallAfter: TimeInterval = 5
    static let silentAfter: TimeInterval = 15
    /// A live source always has some noise; a blocked one delivers exact zeros.
    static let silence: Float = 1e-6

    private var lastBuffer: Date
    private var systemSilentSince: Date?
    private var micSilentSince: Date?
    private var systemHeard = false
    private var micHeard = false

    public init(startedAt: Date) { lastBuffer = startedAt }

    public mutating func received(_ levels: ConferenceLevels, at now: Date) {
        lastBuffer = now
        if levels.system > Self.silence { systemHeard = true; systemSilentSince = nil }
        if levels.mic > Self.silence { micHeard = true; micSilentSince = nil }
    }

    public mutating func check(at now: Date, muted: Bool, otherAppsPlaying: Bool) -> Problem? {
        if now.timeIntervalSince(lastBuffer) >= Self.stallAfter { return .stalled }
        // Once a source was heard, later silence is just a pause in the conversation.
        if systemHeard || !otherAppsPlaying { systemSilentSince = nil }
        else if systemSilentSince == nil { systemSilentSince = now }
        if micHeard || muted { micSilentSince = nil }
        else if micSilentSince == nil { micSilentSince = now }

        if let since = systemSilentSince, now.timeIntervalSince(since) >= Self.silentAfter { return .otherSideSilent }
        if let since = micSilentSince, now.timeIntervalSince(since) >= Self.silentAfter { return .micSilent }
        return nil
    }
}

public enum SystemAudioActivity {
    /// Whether any app other than this one is sending audio to an output right now.
    public static func otherAppsArePlaying() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        let own = ProcessInfo.processInfo.processIdentifier
        return processes.contains { process in
            value(of: process, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) != 0
                && value(of: process, kAudioProcessPropertyPID, default: pid_t(0)) != own
        }
    }

    private static func value<T: BitwiseCopyable>(of object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                                  default fallback: T) -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var result = fallback
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr ? result : fallback
    }
}
