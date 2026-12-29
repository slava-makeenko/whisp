import AVFoundation
import Foundation
import Testing
@testable import WhispAudio

@Suite struct MeetingRecordingTests {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func problem(_ monitor: inout MeetingMonitor, seconds: Int, levels: ConferenceLevels?,
                         muted: Bool = false, playing: Bool = false, from: Int = 1) -> MeetingMonitor.Problem? {
        var result: MeetingMonitor.Problem?
        for second in from..<(from + seconds) {
            let now = start.addingTimeInterval(Double(second))
            if let levels { monitor.received(levels, at: now) }
            result = monitor.check(at: now, muted: muted, otherAppsPlaying: playing)
        }
        return result
    }

    @Test func healthyRecordingHasNoProblem() {
        var monitor = MeetingMonitor(startedAt: start)
        #expect(problem(&monitor, seconds: 60, levels: .init(mic: 0.01, system: 0.02), playing: true) == nil)
    }

    /// An in-person meeting plays nothing through the Mac: a silent system side is normal there.
    @Test func silentSystemSideIsFineWhenNothingPlays() {
        var monitor = MeetingMonitor(startedAt: start)
        #expect(problem(&monitor, seconds: 120, levels: .init(mic: 0.01, system: 0), playing: false) == nil)
    }

    @Test func warnsWhenAppsPlayButNothingIsCaptured() {
        var monitor = MeetingMonitor(startedAt: start)
        #expect(problem(&monitor, seconds: 10, levels: .init(mic: 0.01, system: 0), playing: true) == nil)
        #expect(problem(&monitor, seconds: 10, levels: .init(mic: 0.01, system: 0), playing: true, from: 11) == .otherSideSilent)
        // The warning goes away as soon as the other side is heard, and pauses don't bring it back.
        #expect(problem(&monitor, seconds: 1, levels: .init(mic: 0.01, system: 0.1), playing: true, from: 21) == nil)
        #expect(problem(&monitor, seconds: 60, levels: .init(mic: 0.01, system: 0), playing: true, from: 22) == nil)
    }

    @Test func warnsAboutBlockedMicrophoneUnlessMuted() {
        var monitor = MeetingMonitor(startedAt: start)
        #expect(problem(&monitor, seconds: 30, levels: .init(mic: 0, system: 0.1), muted: true, playing: true) == nil)
        #expect(problem(&monitor, seconds: 20, levels: .init(mic: 0, system: 0.1), playing: true, from: 31) == .micSilent)
    }

    @Test func detectsStallAndRecovery() {
        var monitor = MeetingMonitor(startedAt: start)
        _ = problem(&monitor, seconds: 5, levels: .init(mic: 0.01, system: 0.01))
        #expect(problem(&monitor, seconds: 4, levels: nil, from: 6) == nil)
        #expect(problem(&monitor, seconds: 2, levels: nil, from: 10) == .stalled)
        #expect(problem(&monitor, seconds: 1, levels: .init(mic: 0.01, system: 0.01), from: 12) == nil)
    }

    private func temporaryFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("whisp-\(UUID().uuidString)-\(name)")
    }

    /// Swapping a 48 kHz mic for a 24 kHz headset mid-meeting must not change speed or pitch.
    @Test func recordingKeepsItsSpeedWhenTheSampleRateChanges() throws {
        let url = temporaryFile("rate.m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try ConferenceRecordingWriter(url: url, sampleRate: 48_000, channels: 2)
        for rate in [48_000.0, 24_000.0] {
            for block in 0..<100 {   // one second in 10 ms blocks
                let frames = Int(rate / 100)
                let tone = (0..<frames).map { Float(sin(2 * Double.pi * 500 * Double(block * frames + $0) / rate)) * 0.3 }
                writer.append([tone, tone], frames: frames, sampleRate: rate)
            }
        }
        writer.finish()
        let file = try AVAudioFile(forReading: url)
        #expect(abs(Double(file.length) / file.processingFormat.sampleRate - 2) < 0.05)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?[0])
        var crossings = 0
        for i in 60_000..<84_000 where (samples[i - 1] < 0) != (samples[i] < 0) { crossings += 1 }   // half a second
        #expect(abs(crossings - 500) < 12)   // 500 Hz → 1000 crossings a second
    }

    /// Windows join up without gaps or overlaps and break in the pauses, not inside the sound.
    @Test(arguments: [AudioWindowReader.Layout.mono, .stereo])
    func windowsCoverTheFileAndCutInPauses(layout: AudioWindowReader.Layout) throws {
        let url = temporaryFile("windows.wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let rate = 44_100.0, seconds = 47
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate) * AVAudioFrameCount(seconds)))
        buffer.frameLength = buffer.frameCapacity
        let data = try #require(buffer.floatChannelData)
        for i in 0..<Int(buffer.frameLength) {
            let t = Double(i) / rate
            let speaking = t.truncatingRemainder(dividingBy: 2) < 1.6      // 0.4 s pause every 2 s
            data[0][i] = speaking ? Float(sin(2 * Double.pi * 300 * t)) * 0.3 : 0
            data[1][i] = data[0][i] * 0.5
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        file.close()

        let reader = try AudioWindowReader(url: url, layout: layout, windowSeconds: 15)
        var expectedStart = 0.0, windows = 0, total = 0
        while let window = try reader.next() {
            #expect(abs(window.start - expectedStart) < 0.001)
            #expect(window.channels.count == (layout == .mono ? 1 : 2))
            let length = Double(window.channels[0].count) / AudioWindowReader.sampleRate
            #expect(length <= 15)
            total += window.channels[0].count
            expectedStart += length
            windows += 1
            if expectedStart < Double(seconds) - 0.5 {
                #expect(expectedStart.truncatingRemainder(dividingBy: 2) > 1.6)   // the cut is inside a pause
            }
        }
        #expect(windows == 4)
        #expect(abs(Double(total) / AudioWindowReader.sampleRate - Double(seconds)) < 0.02)
    }
}
