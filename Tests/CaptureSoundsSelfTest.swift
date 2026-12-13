import AVFoundation
import Foundation

@MainActor
enum CaptureSoundsSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static func run() async throws {
        try checkEmbeddedAudioAssets()
        try await checkVolumeAndPreferences()
        try checkRecordingTransitions()
    }

    private static func checkEmbeddedAudioAssets() throws {
        let clips: [(String, Data, ClosedRange<Double>)] = [
            ("rangefinder shutter", CaptureSoundAssets.rangefinder, 0.12...0.22),
            ("crisp shutter", CaptureSoundAssets.shutterClick, 0.14...0.24),
            ("dslr shutter", CaptureSoundAssets.dslr, 0.25...0.38),
            ("recording start", CaptureSoundAssets.recordingStart, 0.70...0.90),
            ("recording stop", CaptureSoundAssets.recordingStop, 0.22...0.36)
        ]

        guard Set(clips.map(\.1)).count == clips.count else {
            throw Failure("Embedded capture sound assets were duplicated or empty.")
        }

        for (label, data, expectedDuration) in clips {
            guard !data.isEmpty else {
                throw Failure("Embedded audio data for \(label) was empty.")
            }
            let player = try AVAudioPlayer(data: data)
            guard expectedDuration.contains(player.duration), player.numberOfChannels == 2 else {
                throw Failure("Unexpected decoded audio for \(label): duration=\(player.duration)s channels=\(player.numberOfChannels).")
            }
        }

        let copy = try AVAudioPlayer(data: CaptureSoundAssets.copy)
        guard (0.12...0.16).contains(copy.duration), copy.numberOfChannels == 1 else {
            throw Failure("The copy confirmation did not decode as the expected Heavy Switch Key clip.")
        }

        let barOpen = try AVAudioPlayer(data: CaptureSoundAssets.barOpen)
        let barClose = try AVAudioPlayer(data: CaptureSoundAssets.barClose)
        guard CaptureSoundAssets.barOpen != CaptureSoundAssets.barClose,
              (0.20...0.25).contains(barOpen.duration), barOpen.numberOfChannels == 1,
              (0.16...0.21).contains(barClose.duration), barClose.numberOfChannels == 1 else {
            throw Failure("The capture bar open/close whoosh assets did not decode with expected durations.")
        }
    }

    private static func checkVolumeAndPreferences() async throws {
        let suite = "Framebar-CaptureSounds-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure("Could not create isolated defaults suite.")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        var played: [(Data, Float)] = []
        let sounds = CaptureSounds(defaults: defaults, playback: { data, volume in
            played.append((data, volume))
            return true
        })

        let expectedShotGain = Float(pow(0.80, 1.85))
        let expectedRecGain = Float(pow(0.65, 1.85))
        guard sounds.isEnabled, sounds.shutterStyle == .rangefinder,
              abs(sounds.screenshotVolume - 0.80) < 0.001,
              abs(sounds.recordingVolume - 0.65) < 0.001,
              abs(sounds.playbackGain(for: .screenshot) - expectedShotGain) < 0.001,
              abs(sounds.playbackGain(for: .recordingStart) - expectedRecGain) < 0.001,
              abs(sounds.playbackGain(for: .recordingStop) - expectedRecGain) < 0.001 else {
            throw Failure("Capture sounds did not default to Rangefinder click at 80% screenshot / 65% recording volume.")
        }

        guard sounds.play(.screenshot) else { throw Failure("Screenshot sound failed to play.") }
        await sounds.playAndWait(.recordingStart)
        guard sounds.play(.recordingStop),
              played.count == 3,
              played[0].0 == CaptureSoundAssets.rangefinder,
              abs(played[0].1 - expectedShotGain) < 0.001,
              played[1].0 == CaptureSoundAssets.recordingStart,
              abs(played[1].1 - expectedRecGain) < 0.001,
              played[2].0 == CaptureSoundAssets.recordingStop,
              abs(played[2].1 - expectedRecGain) < 0.001 else {
            throw Failure("Enabled capture sounds did not play all three chosen studio clips at their configured gains.")
        }

        defaults.set(false, forKey: CaptureSounds.enabledKey)
        await sounds.playAndWait(.recordingStart)
        guard !sounds.isEnabled, !sounds.play(.screenshot), !sounds.play(.copy),
              !sounds.play(.barOpen), !sounds.play(.barClose), played.count == 3 else {
            throw Failure("Disabled capture sounds still triggered playback.")
        }
        guard sounds.play(.screenshot, ignoringPreference: true), played.count == 4 else {
            throw Failure("Explicit sound preview did not bypass the preference when requested.")
        }

        defaults.set(true, forKey: CaptureSounds.enabledKey)
        guard sounds.play(.copy), played.last?.0 == CaptureSoundAssets.copy,
              let copyGain = played.last?.1, (0.4...0.6).contains(copyGain) else {
            throw Failure("The copy confirmation did not use the expected clip and gain.")
        }
        guard sounds.play(.barOpen), played.last?.0 == CaptureSoundAssets.barOpen,
              sounds.play(.barClose), played.last?.0 == CaptureSoundAssets.barClose,
              let barGain = played.last?.1, (0.45...0.65).contains(barGain) else {
            throw Failure("The capture bar open/close sounds did not use the expected clips and gain.")
        }
        defaults.set(CaptureShutterStyle.dslr.rawValue, forKey: CaptureSounds.shutterKey)
        defaults.set(0.25, forKey: CaptureSounds.screenshotVolumeKey)
        defaults.set(0.90, forKey: CaptureSounds.recordingVolumeKey)
        guard sounds.shutterStyle == .dslr, sounds.play(.screenshot),
              played.last?.0 == CaptureSoundAssets.dslr,
              let quietGain = played.last?.1, quietGain < 0.10,
              sounds.play(.recordingStop),
              let loudRecGain = played.last?.1, loudRecGain > 0.75 else {
            throw Failure("Independent screenshot and recording volumes did not take effect.")
        }

        for legacy in ["classic", "studio", "soft", "nonexistent"] {
            defaults.set(legacy, forKey: CaptureSounds.shutterKey)
            guard sounds.shutterStyle == .rangefinder else {
                throw Failure("Legacy shutter value \(legacy) did not migrate to Rangefinder click.")
            }
        }
        defaults.set(9.0, forKey: CaptureSounds.screenshotVolumeKey)
        defaults.set(-2.0, forKey: CaptureSounds.recordingVolumeKey)
        guard sounds.screenshotVolume == 1.0, sounds.recordingVolume == 0.05 else {
            throw Failure("Out-of-range volume preferences were not clamped safely.")
        }
    }

    private static func checkRecordingTransitions() throws {
        guard CaptureSounds.shouldPlayRecordingStop(wasRecording: true, active: false, discarding: false, quitting: false),
              !CaptureSounds.shouldPlayRecordingStop(wasRecording: false, active: false, discarding: false, quitting: false),
              !CaptureSounds.shouldPlayRecordingStop(wasRecording: true, active: true, discarding: false, quitting: false),
              !CaptureSounds.shouldPlayRecordingStop(wasRecording: true, active: false, discarding: true, quitting: false),
              !CaptureSounds.shouldPlayRecordingStop(wasRecording: true, active: false, discarding: false, quitting: true) else {
            throw Failure("Recording stop sound transition rules failed an edge case.")
        }

        let activities = CaptureActivities()
        var stopCount = 0
        func transition(active: Bool, discarding: Bool = false, quitting: Bool = false) {
            let wasRecording = activities.recording == .recording
            if active { activities.recordingStarted() } else { activities.recordingStopped() }
            if CaptureSounds.shouldPlayRecordingStop(wasRecording: wasRecording, active: active,
                                                     discarding: discarding, quitting: quitting) {
                stopCount += 1
            }
        }

        guard activities.begin("record") else { throw Failure("Could not begin first recording.") }
        transition(active: true)
        transition(active: false)
        transition(active: false)
        activities.endRecording(saved: true)

        guard activities.begin("record") else { throw Failure("Could not begin second recording.") }
        transition(active: false)
        activities.endRecording(saved: false)

        guard activities.begin("record") else { throw Failure("Could not begin third recording.") }
        transition(active: true)
        transition(active: false, discarding: true)
        activities.endRecording(saved: false)

        guard stopCount == 1 else {
            throw Failure("Expected exactly 1 recording stop chime, measured \(stopCount).")
        }
    }
}
