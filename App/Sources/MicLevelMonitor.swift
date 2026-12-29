import AVFoundation
import CoreAudio
import Observation
import WhispAudio

/// Live input-level meter for the Audio settings section. Runs its own `AVAudioEngine` (independent
/// of the dictation / conference capturers), pins the user-selected input device, and publishes a
/// smoothed 0…1 level. Capture starts only on request and stops after ten seconds.
@Observable @MainActor
final class MicLevelMonitor {
    private(set) var level: Float = 0   // 0…1, amplified + smoothed

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private(set) var errorMessage: String?
    private(set) var running = false
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var continuation: AsyncStream<Float>.Continuation?

    func start() {
        guard !running else { return }
        errorMessage = nil
        guard ![.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .audio)) else {
            errorMessage = "Microphone access is off in System Settings → Privacy & Security."
            return
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode

        // Pin the user-selected input device (same selection the capturers use).
        if let device = AudioInputSelection.selectedDeviceID() {
            guard let au = input.audioUnit else {
                errorMessage = "Microphone is unavailable."
                return
            }
            var id = device
            let status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice,
                                 kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else {
                errorMessage = "Could not select the microphone."
                return
            }
        }

        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            errorMessage = "Microphone is unavailable."
            return
        }

        let (stream, cont) = AsyncStream.makeStream(of: Float.self)
        continuation = cont
        // Install the tap from a nonisolated context: the block runs on the realtime audio thread, so
        // it must NOT inherit this type's @MainActor isolation (that traps the Swift 6 executor check).
        Self.installMeterTap(on: input, format: format, continuation: cont)

        do {
            try engine.start()
            self.engine = engine
            running = true
            timeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                self?.stop()
            }
            consumer = Task { @MainActor [weak self] in
                for await rms in stream {
                    guard let self else { continue }
                    // Amplify (speech RMS is small) and smooth so the meter doesn't jitter.
                    let target = min(rms * 12, 1)
                    self.level = self.level * 0.6 + target * 0.4
                }
            }
        } catch {
            input.removeTap(onBus: 0)
            cont.finish()
            continuation = nil
            errorMessage = "Microphone is unavailable."
        }
    }

    func stop() {
        guard running else { return }
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        timeout?.cancel(); timeout = nil
        consumer?.cancel(); consumer = nil
        continuation?.finish(); continuation = nil
        running = false
        level = 0
    }

    /// Installs the metering tap. `nonisolated` so the realtime block carries no actor isolation —
    /// it only touches the captured `Sendable` continuation.
    nonisolated private static func installMeterTap(on input: AVAudioInputNode,
                                                    format: AVAudioFormat,
                                                    continuation cont: AsyncStream<Float>.Continuation) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channel = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let n = Int(buffer.frameLength)
            let samples = channel[0]
            var sum: Float = 0
            for i in 0..<n { sum += samples[i] * samples[i] }
            cont.yield((sum / Float(n)).squareRoot())
        }
    }
}
