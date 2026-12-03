import AVFoundation

/// Maps real frame, byte or AVFoundation export measurements into a portion
/// of the save. A nil fraction identifies work with no available measurement.
struct MovieProgress: Sendable {
    typealias Update = @MainActor @Sendable (String, Double?) -> Void
    let title: String
    private let range: ClosedRange<Double>
    private let update: Update

    static let silent = MovieProgress { _, _ in }

    init(_ title: String = "Saving recording", range: ClosedRange<Double> = 0...1,
         update: @escaping Update) {
        self.title = title
        self.range = range
        self.update = update
    }

    private func scale(_ fraction: Double) -> Double {
        range.lowerBound + (range.upperBound - range.lowerBound) * min(1, max(0, fraction))
    }

    func part(_ bounds: ClosedRange<Double>, _ title: String) -> MovieProgress {
        MovieProgress(title, range: scale(bounds.lowerBound)...scale(bounds.upperBound), update: update)
    }

    @MainActor func report(_ fraction: Double) {
        guard fraction.isFinite else { return }
        update(title, scale(fraction))
    }

    @MainActor func waiting(_ stage: String) { update(stage, nil) }

    /// Cross to the UI only when a whole percentage point of work advances.
    func advanced(from previous: Int, to completed: Int, total: Int) async {
        guard total > 0 else { return }
        let fraction = Double(completed) / Double(total)
        if Int(fraction * 100) > Int(Double(previous) / Double(total) * 100) {
            await report(fraction)
        }
    }

    @MainActor func export(_ session: AVAssetExportSession, to destination: URL) async throws {
        try Task.checkCancellation()
        waiting(title)
        let updates = Task {
            for await state in session.states(updateInterval: 0.2) {
                guard !Task.isCancelled else { return }
                if case let .exporting(value) = state { report(value.fractionCompleted) }
            }
        }
        defer { updates.cancel() }
        try await session.export(to: destination, as: .mp4)
        report(1)
    }
}

/// Retries and asynchronous encoders can repeat a measurement. The display
/// reaches 100 only when the library has published the finished file.
struct MovieProgressDisplay {
    private(set) var percent = 0

    mutating func measured(_ fraction: Double?) -> Int? {
        guard let fraction, fraction.isFinite else { return nil }
        percent = max(percent, min(99, Int((min(1, max(0, fraction)) * 100).rounded(.down))))
        return percent
    }
}
