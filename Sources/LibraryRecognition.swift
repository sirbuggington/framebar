import AppKit
import Vision

public enum TextRecognition {
    public static func recognize(_ image: NSImage) async throws -> String {
        let source = await MainActor.run {
            image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        guard let source else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let job = Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                let text = VNRecognizeTextRequest()
                text.recognitionLevel = .accurate
                text.usesLanguageCorrection = true
                text.automaticallyDetectsLanguage = true
                let codes = VNDetectBarcodesRequest()
                codes.symbologies = [.qr]
                let handler = VNImageRequestHandler(cgImage: source)
                try handler.perform([text, codes])
                try Task.checkCancellation()
                var lines = (text.results ?? []).compactMap { result in
                    result.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                for code in codes.results ?? [] {
                    if let value = code.payloadStringValue, !value.isEmpty, !lines.contains(value) {
                        lines.append(value)
                    }
                }
                return lines.joined(separator: "\n")
            }
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }
}
