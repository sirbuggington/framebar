import AppKit
import AVFoundation
import VideoToolbox

enum RecordingQuality: Int, CaseIterable, Codable {
    case automatic, balanced, compact, compatible

    var title: String {
        switch self {
        case .automatic: return "Automatic · high quality"
        case .balanced: return "Balanced · smaller file"
        case .compact: return "Compact · smallest file"
        case .compatible: return "Compatible · H.264"
        }
    }

    @MainActor
    static func configure(_ popup: NSPopUpButton) {
        popup.addItems(withTitles: allCases.map(\.title))
        popup.setAccessibilityLabel("MP4 quality")
        popup.toolTip = "Automatic keeps fine detail. Balanced and Compact use less space. Choose Compatible for older players. All keep the selected resolution."
    }

    func codec(for size: CGSize) -> AVVideoCodecType {
        guard self != .compatible else { return .h264 }
        // Check the actual dimensions. A Mac can encode HEVC at one size but
        // require slow software encoding or lack support at another.
        let requirement = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var properties: CFDictionary?
        let status = VTCopySupportedPropertyDictionaryForEncoder(width: Int32(size.width), height: Int32(size.height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: requirement, encoderIDOut: nil,
            supportedPropertiesOut: &properties)
        return status == noErr ? .hevc : .h264
    }

    func captureCodec(for size: CGSize, available: [AVVideoCodecType]) -> AVVideoCodecType {
        available.contains(.hevc) ? codec(for: size) : .h264
    }

    func bitrate(for size: CGSize, fps: Double, codec: AVVideoCodecType) -> Int {
        let bitsPerPixel: Double
        let limits: ClosedRange<Double>
        switch self {
        case .automatic, .compatible:
            bitsPerPixel = 0.165
            limits = 240_000...76_000_000
        case .balanced:
            bitsPerPixel = 0.10
            limits = 128_000...48_000_000
        case .compact:
            bitsPerPixel = 0.055
            limits = 64_000...28_000_000
        }
        let rate = max(limits.lowerBound, min(limits.upperBound, size.width * size.height * fps * bitsPerPixel))
        return Int(rate * (codec == .hevc ? 0.72 : 1))
    }

    private func exportCodecs(for size: CGSize) -> [AVVideoCodecType] {
        codec(for: size) == .hevc ? [.hevc, .h264] : [.h264]
    }

    func writerSettings(for writer: AVAssetWriter, size: CGSize, fps: Int) throws -> [String: Any] {
        for codec in exportCodecs(for: size) {
            let settings: [String: Any] = [
                AVVideoCodecKey: codec, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
                AVVideoColorPropertiesKey: RecordingSDR.properties,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate(for: size, fps: Double(fps), codec: codec),
                                                   AVVideoExpectedSourceFrameRateKey: fps]
            ]
            if writer.canApply(outputSettings: settings, forMediaType: .video) { return settings }
        }
        throw RecordingFailure("This Mac could not create the requested MP4 encoding.")
    }

    func shouldCompress(_ video: AVAssetTrack, duration: Double, fps: Int) async -> Bool {
        guard duration.isFinite, duration > 0,
              let (size, bytes) = try? await video.load(.naturalSize, .totalSampleDataLength), bytes > 0 else { return false }
        let target = bitrate(for: size, fps: Double(fps), codec: codec(for: size))
        // Average across the whole recording, including quiet periods with no
        // new screen samples. A second generation must promise meaningful savings.
        return Double(bytes) * 8 / duration > Double(target) * 1.25
    }

    static func smallerFile(original: URL, encoded: URL) throws -> URL {
        let originalSize = try original.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let encodedSize = try encoded.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let originalSize, let encodedSize, encodedSize > 0, encodedSize < originalSize else { return original }
        return encoded
    }

    func exportSession(asset: AVAsset, size: CGSize, fps: Double, duration: Double, audioTracks: Int) -> AVAssetExportSession? {
        for codec in exportCodecs(for: size) {
            let preset = codec == .hevc ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            guard let session = AVAssetExportSession(asset: asset, presetName: preset),
                  session.supportedFileTypes.contains(.mp4) else { continue }
            // AVAssetExportSession accepts a total-file budget. Reserve room for
            // audio, interleaving and the MP4 header in addition to the video.
            let rate = bitrate(for: size, fps: fps, codec: codec) + audioTracks * 192_000
            let bytes = ceil(duration * Double(rate) / 8 * 1.04) + 16_384
            if bytes.isFinite, bytes > 0, bytes < Double(Int64.max) {
                session.fileLengthLimit = Int64(bytes)
            }
            session.shouldOptimizeForNetworkUse = true
            return session
        }
        return nil
    }
}
