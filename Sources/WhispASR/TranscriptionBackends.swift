import Foundation

/// Assembles every compiled-in backend into a best-available router (decision D2).
/// The native backend is compiled in only under `ENABLE_NATIVE_SPEECH_ANALYZER` and is
/// added on macOS 26; the others are always present.
public enum TranscriptionBackends {
    public static func makeRouter(policy: SelectionPolicy = .init()) -> TranscriptionRouter {
        var backends: [any TranscriptionService] = []
        #if ENABLE_NATIVE_SPEECH_ANALYZER
        backends.append(NativeSpeechBackend())
        #endif
        let parakeet = FluidAudioBackend()
        backends.append(TinyASRBackend(backup: parakeet, backupIsDownloaded: { FluidAudioBackend.isDownloaded }))
        backends.append(parakeet)
        backends.append(WhisperKitBackend())
        backends.append(WhisperCppBackend())
        return TranscriptionRouter(backends: backends, policy: policy)
    }
}
