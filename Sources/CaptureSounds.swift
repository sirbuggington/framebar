import AVFoundation
import Foundation

enum CaptureSoundEffect: Hashable, CaseIterable {
    case screenshot
    case copy
    case barOpen
    case barClose
    case recordingStart
    case recordingStop
}

enum CaptureShutterStyle: String, CaseIterable, Hashable {
    case rangefinder
    case crisp
    case dslr

    var title: String {
        switch self {
        case .rangefinder: return "Rangefinder click"
        case .crisp: return "Camera shutter"
        case .dslr: return "Nikon DSLR"
        }
    }

    var audioData: Data {
        switch self {
        case .rangefinder: return CaptureSoundAssets.rangefinder
        case .crisp: return CaptureSoundAssets.shutterClick
        case .dslr: return CaptureSoundAssets.dslr
        }
    }
}

@MainActor
final class CaptureSounds: NSObject, AVAudioPlayerDelegate {
    static let shared = CaptureSounds()
    static let enabledKey = "playCaptureSounds"
    static let shutterKey = "shutterSound"
    static let screenshotVolumeKey = "captureScreenshotVolume"
    static let recordingVolumeKey = "captureRecordingVolume"
    static let defaultScreenshotVolume = 0.80
    static let defaultRecordingVolume = 0.65

    private let defaults: UserDefaults
    private let playback: ((Data, Float) -> Bool)?
    private var activePlayers: [AVAudioPlayer] = []
    private weak var shutterPlayer: AVAudioPlayer?
    private var prewarmedPlayers: [CaptureSoundEffect: AVAudioPlayer] = [:]
    private var completions: [ObjectIdentifier: () -> Void] = [:]
    private let maxConcurrentPlayers = 6

    init(defaults: UserDefaults = .standard, playback: ((Data, Float) -> Bool)? = nil) {
        self.defaults = defaults
        self.playback = playback
        super.init()
    }

    var isEnabled: Bool {
        guard defaults.object(forKey: Self.enabledKey) != nil else { return true }
        return defaults.bool(forKey: Self.enabledKey)
    }

    var shutterStyle: CaptureShutterStyle {
        defaults.string(forKey: Self.shutterKey).flatMap(CaptureShutterStyle.init(rawValue:)) ?? .rangefinder
    }

    var screenshotVolume: Double {
        storedVolume(forKey: Self.screenshotVolumeKey, fallback: Self.defaultScreenshotVolume)
    }

    var recordingVolume: Double {
        storedVolume(forKey: Self.recordingVolumeKey, fallback: Self.defaultRecordingVolume)
    }

    func volume(for effect: CaptureSoundEffect) -> Double {
        switch effect {
        case .screenshot: return screenshotVolume
        case .copy: return 0.70
        case .barOpen, .barClose: return 0.72
        case .recordingStart, .recordingStop: return recordingVolume
        }
    }

    /// Matches the audition page's perceptual loudness curve so the chosen volume
    /// plays back identically in Framebar.
    func playbackGain(for effect: CaptureSoundEffect) -> Float {
        Self.gain(forVolume: volume(for: effect))
    }

    static func gain(forVolume sliderValue: Double) -> Float {
        let clamped = min(1.0, max(0.0, sliderValue.isFinite ? sliderValue : defaultRecordingVolume))
        return Float(pow(clamped, 1.85))
    }

    /// Touches the embedded lossless audio data off the main thread at launch so the
    /// first capture plays with zero cold-start decode delay.
    func warmUp() {
        let style = shutterStyle
        Task.detached(priority: .utility) { [weak self] in
            _ = style.audioData
            _ = CaptureSoundAssets.copy
            let openData = CaptureSoundAssets.barOpen
            let closeData = CaptureSoundAssets.barClose
            _ = CaptureSoundAssets.recordingStart
            _ = CaptureSoundAssets.recordingStop
            await MainActor.run { [weak self] in
                guard let self, self.playback == nil else { return }
                for (effect, data) in [(CaptureSoundEffect.barOpen, openData), (.barClose, closeData)] {
                    if self.prewarmedPlayers[effect] == nil, let player = try? AVAudioPlayer(data: data) {
                        player.prepareToPlay()
                        self.prewarmedPlayers[effect] = player
                    }
                }
            }
        }
    }

    @discardableResult
    func play(_ effect: CaptureSoundEffect, ignoringPreference: Bool = false) -> Bool {
        guard ignoringPreference || isEnabled else { return false }
        let data = audioData(for: effect)
        guard !data.isEmpty else { return false }
        let gain = playbackGain(for: effect)
        if let playback { return playback(data, gain) }
        if effect == .barOpen { prewarmedPlayers[.barClose]?.stop() }
        else if effect == .barClose { prewarmedPlayers[.barOpen]?.stop() }
        if let player = prewarmedPlayers[effect] {
            player.stop()
            player.currentTime = 0
            player.volume = gain
            if player.play() { return true }
        }
        let player = startPlayer(data, volume: gain)
        if effect == .screenshot { shutterPlayer = player }
        return player != nil
    }

    func confirmAutomaticCopy() {
        guard isEnabled else { return }
        guard let shutterPlayer, shutterPlayer.isPlaying else {
            play(.copy)
            return
        }
        // Only the confirmation waits for the shutter. The image is already available to paste.
        let remaining = max(0, shutterPlayer.duration - shutterPlayer.currentTime)
        Task {
            try await Task.sleep(for: .seconds(remaining))
            play(.copy)
        }
    }

    /// Plays an effect and waits until CoreAudio finishes draining it (including Bluetooth
    /// output buffers) so starting an audio-capturing stream afterwards cannot cut it off.
    func playAndWait(_ effect: CaptureSoundEffect, ignoringPreference: Bool = false) async {
        guard ignoringPreference || isEnabled else { return }
        let data = audioData(for: effect)
        guard !data.isEmpty else { return }
        let gain = playbackGain(for: effect)
        if let playback {
            _ = playback(data, gain)
            return
        }
        guard !Task.isCancelled, let player = startPlayer(data, volume: gain) else { return }
        let id = ObjectIdentifier(player)
        let deadline = max(0.25, player.duration + 0.65)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var resumed = false
                var timeout: Task<Void, Never>?
                let finish = { [weak self] in
                    guard !resumed else { return }
                    resumed = true
                    timeout?.cancel()
                    self?.completions.removeValue(forKey: id)
                    continuation.resume()
                }
                if Task.isCancelled || !player.isPlaying {
                    player.stop()
                    self.activePlayers.removeAll { $0 === player }
                    finish()
                    return
                }
                self.completions[id] = finish
                timeout = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(deadline)) } catch { return }
                    finish()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self, weak player] in
                guard let self else { return }
                player?.stop()
                if let player { self.activePlayers.removeAll { $0 === player } }
                self.completions.removeValue(forKey: id)?()
            }
        }
    }

    func audioData(for effect: CaptureSoundEffect, shutterOverride: CaptureShutterStyle? = nil) -> Data {
        switch effect {
        case .screenshot:
            return (shutterOverride ?? shutterStyle).audioData
        case .copy:
            return CaptureSoundAssets.copy
        case .barOpen:
            return CaptureSoundAssets.barOpen
        case .barClose:
            return CaptureSoundAssets.barClose
        case .recordingStart:
            return CaptureSoundAssets.recordingStart
        case .recordingStop:
            return CaptureSoundAssets.recordingStop
        }
    }

    static func shouldPlayRecordingStop(wasRecording: Bool, active: Bool, discarding: Bool, quitting: Bool) -> Bool {
        !quitting && !discarding && !active && wasRecording
    }

    private func storedVolume(forKey key: String, fallback: Double) -> Double {
        guard defaults.object(forKey: key) != nil else { return fallback }
        let stored = defaults.double(forKey: key)
        guard stored.isFinite else { return fallback }
        return min(1.0, max(0.05, stored))
    }

    private func startPlayer(_ data: Data, volume: Float) -> AVAudioPlayer? {
        activePlayers.removeAll { !$0.isPlaying }
        while activePlayers.count >= maxConcurrentPlayers {
            let oldest = activePlayers.removeFirst()
            let oldestID = ObjectIdentifier(oldest)
            oldest.stop()
            completions.removeValue(forKey: oldestID)?()
        }
        guard let player = try? AVAudioPlayer(data: data) else { return nil }
        player.delegate = self
        player.volume = volume
        player.prepareToPlay()
        guard player.play() else { return nil }
        activePlayers.append(player)
        return player
    }

    private func finishPlayer(_ player: AVAudioPlayer) {
        let id = ObjectIdentifier(player)
        activePlayers.removeAll { $0 === player }
        completions.removeValue(forKey: id)?()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self, weak player] in
            guard let self, let player else { return }
            self.finishPlayer(player)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self, weak player] in
            guard let self, let player else { return }
            self.finishPlayer(player)
        }
    }
}
