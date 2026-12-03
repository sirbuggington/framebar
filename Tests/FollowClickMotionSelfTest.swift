import AVFoundation

@MainActor enum FollowClickMotionSelfTest {
    static func run(in folder: URL) async throws {
        let url = folder.appendingPathComponent("Long click recording.mp4")
        try await VideoEditorSelfTest.writeBands(to: url, frameCount: 24, frameStep: CMTime(value: 40, timescale: 1))
        var clicks: [RecordingClick] = [
            .init(time: 1, x: 0.45, y: 0.5), .init(time: 1.05, x: 0.451, y: 0.5),
            .init(time: 1.5, x: 0.5, y: 0.53),
            .init(time: 4, x: 0.5, y: 0.5), .init(time: 5.64, x: 0.5, y: 0.5),
            .init(time: 9, x: 0.5, y: 0.5), .init(time: 10.66, x: 0.5, y: 0.5)
        ]
        for index in 0..<440 {
            let x = index.isMultiple(of: 2) ? 0.12 : 0.88
            clicks.append(.init(time: 12 + Double(index) * 2, x: x, y: 0.5))
        }
        for index in 0..<20 {
            let time = 900 + Double(index) * 2
            clicks.append(.init(time: time, x: 0.05, y: 0.1))
            clicks.append(.init(time: time + 0.14, x: 0.95, y: 0.9))
        }
        clicks.append(.init(time: 940.0, x: 0.08, y: 0.5))
        clicks.append(.init(time: 940.2, x: 0.12, y: 0.5))
        clicks.append(.init(time: 940.4, x: 0.96, y: 0.5))
        try VideoCursorSidecar.write(clicks, nextTo: url)
        let source = try await VideoEditorSource.load(url)
        guard source.clicks.count == clicks.count - 1 else { throw RecordingFailure("A distinct click was lost or a double-click was retained.") }
        var edit = VideoEditSettings()
        edit.focusMode = .smart
        let start = ProcessInfo.processInfo.systemUptime
        var path = try await source.composition(for: edit)
        print(String(format: "Follow clicks prepared %d saved clicks in %.0f ms", source.clicks.count, (ProcessInfo.processInfo.systemUptime - start) * 1000))
        guard path.instructions.count > 1,
              path.instructions.first?.timeRange.start == .zero,
              path.instructions.last?.timeRange.end == source.duration,
              zip(path.instructions, path.instructions.dropFirst()).allSatisfy({ $0.timeRange.end == $1.timeRange.start }) else {
            throw RecordingFailure("The long zoom path has a gap or one unbounded instruction.")
        }
        func position(_ seconds: Double) throws -> (zoom: Double, x: Double, y: Double) {
            let time = CMTime(seconds: seconds, preferredTimescale: 60000)
            guard let instruction = path.instructions.first(where: { $0.timeRange.containsTime(time) }) as? AVVideoCompositionInstruction,
                  let layer = instruction.layerInstructions.first else { throw RecordingFailure("No native zoom instruction.") }
            var a = CGAffineTransform.identity, b = a, range = CMTimeRange.invalid
            guard layer.getTransformRamp(for: time, start: &a, end: &b, timeRange: &range) else { throw RecordingFailure("No native zoom ramp.") }
            let t = range.duration.seconds > 0 ? (seconds - range.start.seconds) / range.duration.seconds : 0
            let z = a.a + (b.a - a.a) * t
            let x = (0.5 - (a.tx + (b.tx - a.tx) * t) / source.displaySize.width) / z
            let y = (0.5 - (a.ty + (b.ty - a.ty) * t) / source.displaySize.height) / z
            return (z, x, y)
        }
        let hold = try position(1)
        for t in [1.1, 1.3, 1.5] {
            let p = try position(t)
            guard abs(p.x - hold.x) < 0.001, abs(p.y - hold.y) < 0.001 else { throw RecordingFailure("Nearby controls shifted the frame.") }
        }
        let shortPause = try position(4.82), longerPause = try position(9.83)
        guard abs(shortPause.zoom - longerPause.zoom) < 0.03, longerPause.zoom > 1.6 else {
            throw RecordingFailure("An extra 20 ms of idle time caused an abrupt zoom reset.")
        }
        for click in clicks where click.time >= 900 {
            let p = try position(click.time)
            guard abs(click.x - p.x) * p.zoom <= 0.5, abs(click.y - p.y) * p.zoom <= 0.5 else {
                throw RecordingFailure("The zoom cropped a quick, distant click.")
            }
        }
        guard try abs(position(940).zoom - position(940.4).zoom) < 0.001 else {
            throw RecordingFailure("A continuous burst of clicks caused a sudden zoom.")
        }
        // Exercise the custom renderer far beyond the first group of instructions.
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        edit.motionBlur = 1
        generator.videoComposition = try await source.composition(for: edit)
        for (second, channel) in [(884, 0), (886, 2), (892, 1)] {
            let image = try await generator.image(at: CMTime(value: Int64(second), timescale: 1)).image
            let center = try VideoEditorSelfTest.pixel(image, x: 0.5, y: 0.5)
            guard center[channel] > 150 else { throw RecordingFailure("Long custom zoom missed its target or failed to return to full frame.") }
        }

        // A shadow without blur still uses the custom renderer. A high-resolution time
        // just inside one chunk may round to its exclusive end when looking up its ramp.
        edit.motionBlur = 0
        edit.shadow = 1
        edit.padding = 0.1
        let shaded = try await source.composition(for: edit)
        for case let chunk as VideoEffectsInstruction in shaded.instructions.dropLast() {
            var a = CGAffineTransform.identity, b = a, range = CMTimeRange.invalid
            guard chunk.layer.getTransformRamp(for: chunk.timeRange.end, start: &a, end: &b, timeRange: &range),
                  a != .identity else { throw RecordingFailure("A rounded frame at a zoom boundary lost its transform.") }
        }

        let opposite = [
            RecordingClick(time: 100, x: 0.03, y: 0.03), RecordingClick(time: 101.46, x: 0.97, y: 0.97),
            RecordingClick(time: 130, x: 0.05, y: 0.5), RecordingClick(time: 140, x: 0.95, y: 0.5),
            RecordingClick(time: 142.8, x: 0.05, y: 0.5)
        ]
        try VideoCursorSidecar.write(opposite, nextTo: url)
        let edgeSource = try await VideoEditorSource.load(url)
        edit = VideoEditSettings()
        edit.zoom = 3
        edit.focusMode = .smart
        path = try await edgeSource.composition(for: edit)
        for target in opposite.suffix(2) {
            for step in 0...30 {
                let p = try position(target.time - 0.38 + Double(step) * 0.38 / 30)
                guard abs(target.x - p.x) * p.zoom <= 0.5001 else {
                    throw RecordingFailure("Zooming back in crossed the old target before reaching the new one.")
                }
            }
        }
    }
}
