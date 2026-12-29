import AVFoundation
import Observation

/// Plays a meeting recording and knows which transcript line is being heard.
@MainActor
@Observable
final class MeetingPlayer {
    private(set) var isPlaying = false
    private(set) var failed = false
    private(set) var duration = 0.1
    private(set) var position = 0.0
    /// Kept apart from `position`, which changes several times a second: the transcript is redrawn only
    /// when playback reaches the next line.
    private(set) var line: Int?
    /// When each transcript line begins; empty when that isn't known.
    @ObservationIgnored var starts: [Double] = [] { didSet { move(to: position) } }
    @ObservationIgnored private var player: AVAudioPlayer?
    /// Asked for before the recording was loaded: a search result opens the page and the moment at once.
    @ObservationIgnored private var requested: Double?

    func load(_ url: URL) {
        stop()
        player = try? AVAudioPlayer(contentsOf: url)
        failed = player == nil
        player?.prepareToPlay()
        duration = max(player?.duration ?? 0, 0.1)
        if let requested { seek(to: requested) } else { move(to: 0) }
        requested = nil
    }

    func stop() {
        player?.stop()
        isPlaying = false
    }

    func toggle() {
        guard let player else { return }
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
        move(to: player.currentTime)
    }

    func seek(to seconds: Double) {
        guard let player else { requested = seconds; return }
        player.currentTime = min(seconds, duration)
        move(to: seconds)
    }

    func play(from seconds: Double) {
        guard let player else { return }
        seek(to: seconds)
        player.play()
        isPlaying = true
    }

    /// Shows a position without going there yet, while the slider is dragged.
    func move(to seconds: Double) {
        position = min(max(0, seconds), duration)
        let current = position > 0 || isPlaying ? starts.lastIndex { $0 <= position + 0.02 } : nil
        if line != current { line = current }
    }

    func tick() {
        guard isPlaying, let player else { return }
        if player.isPlaying { move(to: player.currentTime) } else { isPlaying = false; move(to: 0) }   // reached the end
    }

    static func time(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}
