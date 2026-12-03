import AppKit
import AVFoundation
import CoreText

@MainActor
enum RecordingQualitySelfTest {
    static func run(folder: URL, still: URL) async throws {
        let size = CGSize(width: 640, height: 360)
        let stillSource = try await VideoEditorSource.load(still)
        defer { withExtendedLifetime(stillSource) {} }
        guard !(await RecordingQuality.automatic.shouldCompress(stillSource.track, duration: 3, fps: 12)),
              RecordingQuality.automatic.captureCodec(for: size, available: [.h264]) == .h264,
              RecordingQuality.compatible.captureCodec(for: size, available: [.hevc, .h264]) == .h264 else {
            throw RecordingFailure("A compact screen clip or the H.264 fallback was not preserved.")
        }
        let input = folder.appendingPathComponent("Scrolling text.mp4")
        let lines = (0..<32).map { row in
            CTLineCreateWithAttributedString(NSAttributedString(string: "\(row + 1)     The quick brown fox jumps over the lazy dog. 0123456789",
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .medium),
                             .foregroundColor: NSColor(calibratedWhite: row.isMultiple(of: 3) ? 0.13 : 0.32, alpha: 1)]))
        }
        try await VideoEditorSelfTest.writeBands(to: input, width: 640, height: 360, frameCount: 48) { pixel, frame in
            CVPixelBufferLockBaseAddress(pixel, [])
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            guard let canvas = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: 640, height: 360,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) else {
                throw RecordingFailure("The scrolling fixture could not draw a frame.")
            }
            canvas.setFillColor(gray: 0.96, alpha: 1)
            canvas.fill(CGRect(origin: .zero, size: size))
            for row in 0..<21 {
                canvas.textPosition = CGPoint(x: 16, y: row * 18 - frame * 5 % 18)
                CTLineDraw(lines[(row + frame * 5 / 18) % lines.count], canvas)
            }
            canvas.setFillColor(red: 0.16, green: 0.28, blue: 0.49, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 325, width: 640, height: 35))
        }
        let source = try await VideoEditorSource.load(input)
        let originalBytes = try Data(contentsOf: input)
        guard await RecordingQuality.automatic.shouldCompress(source.track, duration: 4, fps: 12) else {
            throw RecordingFailure("The high-bitrate screen fixture was skipped by automatic compression.")
        }
        let reference = try await grayscaleFrame(url: input)
        var lengths: [Int] = []
        for choice in [RecordingQuality.automatic, .balanced, .compact] {
            let output = folder.appendingPathComponent("Quality-\(choice.rawValue).mp4")
            try await RecordingExport.rendered(screen: input, camera: nil, screenStart: 0,
                options: .init(fps: 12, quality: choice), destination: output)
            let result = try await VideoEditorSource.load(output)
            let gray = try await grayscaleFrame(url: output)
            guard result.displaySize == size, abs(result.duration.seconds - 4) < 0.02,
                  abs(1 / result.frameDuration.seconds - 12) < 0.2, gray.count == reference.count else {
                throw RecordingFailure("Compression changed the recording dimensions, timing or frame rate.")
            }
            if choice == .automatic {
                let total = zip(gray, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
                guard Double(total) / Double(gray.count) < 10 else {
                    throw RecordingFailure("High-quality compression lost detail in the scrolling text.")
                }
            }
            guard try RecordingQuality.smallerFile(original: input, encoded: output) == output else {
                throw RecordingFailure("The compressed scrolling screen did not save space.")
            }
            lengths.append(try Data(contentsOf: output).count)
        }
        guard lengths[2] < lengths[1], lengths[1] < lengths[0], try Data(contentsOf: input) == originalBytes,
              try RecordingQuality.smallerFile(original: still, encoded: input) == still else {
            throw RecordingFailure("Compression did not preserve the smaller original or produce distinct sizes: \(lengths).")
        }
        let range = CMTimeRange(start: .zero, duration: source.duration)
        var editedBytes: [Int] = []
        for choice in [RecordingQuality.automatic, .balanced, .compact] {
            let output = folder.appendingPathComponent("Edited-\(choice.rawValue).mp4")
            let session = try await source.exportSession(edit: .init(), range: range, quality: choice)
            try await session.export(to: output, as: .mp4)
            let edited = try await VideoEditorSource.load(output)
            guard edited.displaySize == size, abs(edited.duration.seconds - 4) < 0.02 else {
                throw RecordingFailure("The editor's file-size budget changed the dimensions or shortened the video.")
            }
            editedBytes.append(try Data(contentsOf: output).count)
        }
        guard editedBytes[2] < editedBytes[1], editedBytes[1] < editedBytes[0] else {
            throw RecordingFailure("The editor quality choices did not reduce the scrolling clip's file size: \(editedBytes).")
        }
        let compatibility = try await source.exportSession(edit: .init(), range: range, quality: .compatible)
        guard compatibility.presetName == AVAssetExportPresetHighestQuality else {
            throw RecordingFailure("The editor did not select an H.264 MP4 for older players.")
        }
        print("Scrolling screen MP4 sizes in bytes · source \(originalBytes.count), automatic \(lengths[0]), balanced \(lengths[1]), compact \(lengths[2])")
        print("Edited MP4 sizes in bytes · automatic \(editedBytes[0]), balanced \(editedBytes[1]), compact \(editedBytes[2])")
    }

    private static func grayscaleFrame(url: URL) async throws -> [UInt8] {
        let generator = AVAssetImageGenerator(asset: try LocalMovieAsset.open(url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(value: 24, timescale: 12)).image
        guard let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = canvas.data else { throw RecordingFailure("The decoded quality sample could not be inspected.") }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: image.width * image.height))
    }
}
