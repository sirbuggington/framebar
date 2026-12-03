import AppKit

struct RecordingClick: Codable {
    let time: Double
    let x: Double
    let y: Double
    var point: CGPoint { CGPoint(x: x, y: y) }
}

struct VideoCursorSidecar: Decodable {
    static let maximumBytes = 8_000_000
    let version: Int
    let clicks: [RecordingClick]

    static func read(_ movie: URL, duration: Double) -> [RecordingClick] {
        let url = movie.deletingPathExtension().appendingPathExtension("framecursor.json")
        guard let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              properties.isRegularFile == true, properties.isSymbolicLink != true,
              let size = properties.fileSize, size <= maximumBytes,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= maximumBytes,
              let sidecar = try? JSONDecoder().decode(Self.self, from: data), sidecar.version == 1 else { return [] }
        return gestures(in: sidecar.clicks, duration: duration)
    }

    private static func gestures(in clicks: [RecordingClick], duration: Double) -> [RecordingClick] {
        let sorted = clicks.filter { (0...duration).contains($0.time) && (0...1).contains($0.x) && (0...1).contains($0.y) }
            .sorted { $0.time < $1.time }
        // A double-click belongs to one gesture and should not shake the camera.
        var retained: [RecordingClick] = []
        for click in sorted {
            if let previous = retained.last, click.time - previous.time < 0.25,
               hypot(click.x - previous.x, click.y - previous.y) <= 0.003 { continue }
            retained.append(click)
        }
        return retained
    }

    static func write(_ clicks: [RecordingClick], nextTo movie: URL, byteLimit: Int = maximumBytes) throws {
        let gestures = Self.gestures(in: clicks, duration: .greatestFiniteMagnitude)
        guard !gestures.isEmpty else { return }
        let file = movie.deletingPathExtension().appendingPathExtension("framecursor.json")
        let limit = min(byteLimit, maximumBytes)
        let encoder = JSONEncoder()
        let last = gestures.count - 1
        var step = 1
        while true {
            // Only encode a bounded file. For very long recordings, try every other
            // gesture, then every fourth, always including the first and last.
            var data = Data(#"{"version":1,"clicks":["#.utf8)
            var index = 0
            while true {
                let click = try encoder.encode(gestures[index])
                let separatorBytes = index == 0 ? 0 : 1
                guard data.count + separatorBytes + click.count + 2 <= limit else { break }
                if index > 0 { data.append(contentsOf: ",".utf8) }
                data.append(click)
                if index == last {
                    data.append(contentsOf: "]}".utf8)
                    try data.write(to: file, options: .atomic)
                    return
                }
                index = min(index + step, last)
            }
            guard step < last else { throw RecordingFailure("The saved clicks could not fit in the click file.") }
            step = min(step * 2, last)
        }
    }
}

/// Exists only during a user-started recording with click styling or Smart Zoom enabled.
/// Events outside the selected picture are discarded at the point of collection.
@MainActor
final class RecordingClicks {
    enum Subject {
        case rect(CGRect)
        case window(CGWindowID, CGSize)
    }
    private let subject: Subject
    private let start: TimeInterval
    private var stopMonitoring: (() -> Void)?
    private var receivedMouseDown = false
    private(set) var clicks: [RecordingClick] = []

    convenience init(subject: Subject, start: TimeInterval) {
        self.init(subject: subject, start: start) { receive in
            // Framebar's own windows are excluded from every recording.
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            guard let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: receive) else { return nil }
            return { NSEvent.removeMonitor(monitor) }
        }
    }

    init(subject: Subject, start: TimeInterval,
         observeMouseDowns: (@escaping (NSEvent) -> Void) -> (() -> Void)?) {
        self.subject = subject
        self.start = start
        stopMonitoring = observeMouseDowns { [weak self] event in
            guard let self, self.stopMonitoring != nil else { return }
            if LocalDiagnostics.shared.enabled { self.receivedMouseDown = true }
            guard let mouse = event.cgEvent else { return }
            self.append(mouse, timestamp: event.timestamp)
        }
        LocalDiagnostics.shared.record(stopMonitoring == nil ? .clickMonitorUnavailable : .clickMonitorReady)
    }

    func stop() {
        guard let stopMonitoring else { return }
        self.stopMonitoring = nil
        stopMonitoring()
        if clicks.isEmpty {
            LocalDiagnostics.shared.record(receivedMouseDown ? .clickMonitorFilteredAll : .clickMonitorNoEvents)
        } else {
            LocalDiagnostics.shared.record(.clickMonitorAccepted)
        }
    }

    func write(nextTo url: URL) throws {
        try VideoCursorSidecar.write(clicks, nextTo: url)
    }

    private func append(_ mouse: CGEvent, timestamp: TimeInterval) {
        let elapsed = timestamp - start
        guard elapsed >= 0 else { return }
        let point = mouse.location
        let rect: CGRect
        let canvas: CGSize
        switch subject {
        case let .rect(fixed):
            rect = fixed
            canvas = fixed.size
        case let .window(id, size):
            let recipient = mouse.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
            guard let match = Self.windowFrame(for: id, recipient: recipient, at: point, windows: {
                let options: CGWindowListOption = recipient == 0 ? [.optionOnScreenOnly, .excludeDesktopElements] : .optionIncludingWindow
                return CGWindowListCopyWindowInfo(options, recipient == 0 ? kCGNullWindowID : id) as? [[String: Any]]
            }) else {
                return
            }
            rect = match
            canvas = size
        }
        guard rect.contains(point), rect.width > 0, rect.height > 0, canvas.width > 0, canvas.height > 0 else { return }
        let scale = min(canvas.width / rect.width, canvas.height / rect.height)
        let x = ((point.x - rect.minX) * scale + (canvas.width - rect.width * scale) / 2) / canvas.width
        let y = ((point.y - rect.minY) * scale + (canvas.height - rect.height * scale) / 2) / canvas.height
        clicks.append(RecordingClick(time: elapsed, x: x, y: y))
    }

    static func windowFrame(for id: CGWindowID, recipient: Int64, at point: CGPoint,
                            windows: () -> [[String: Any]]?) -> CGRect? {
        // A click-through overlay can be physically in front of the window that received the event.
        guard recipient == 0 || recipient == Int64(id), let rows = windows() else { return nil }
        for row in rows {
            let windowID = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            if recipient != 0 && windowID != id { continue }
            guard (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point) else { continue }
            // Older or synthesized events may omit the recipient. Require the selected
            // window to be frontmost at this point when all we have is a window list.
            return windowID == id ? frame : nil
        }
        return nil
    }
}
