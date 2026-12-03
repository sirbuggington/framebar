import AppKit

protocol SavedScreenSettings: Codable {
    static var defaultsKey: String { get }
}

extension SavedScreenSettings {
    static func load(from defaults: UserDefaults) -> Self? {
        guard let data = defaults.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(to defaults: UserDefaults) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: Self.defaultsKey)
        return true
    }
}

/// Timing belongs to each movie. Only reusable appearance, audio and output choices go here.
struct SavedVideoSettings: SavedScreenSettings {
    static let defaultsKey = "savedVideoEditorSettings.v1"
    let aspect: VideoCanvasAspect
    let background: VideoCanvasColor
    let color: EditorInk
    let padding: CGFloat
    let shadow: CGFloat
    let motionBlur: Double
    let focusMode: VideoFocusMode
    let zoom: CGFloat
    let focus: CGPoint
    let muted: Bool
    let gif: Bool
    let quality: RecordingQuality
}

@MainActor
final class SaveSettingsButton: NSButton {
    private var feedback: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        title = "Save these settings"
        bezelStyle = .rounded
    }
    required init?(coder: NSCoder) { nil }

    func showResult(_ saved: Bool) {
        feedback?.cancel()
        title = saved ? "Settings saved" : "Couldn’t save"
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: title, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        feedback = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.title = "Save these settings"
        }
    }
}
