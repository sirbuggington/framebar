import AppKit
import AVFoundation
import ScreenCaptureKit

enum CapturePermission: CaseIterable {
    case screen, microphone, camera

    static func blocked(by error: Error) -> Self? {
        if let capture = error as? CaptureFailure {
            switch capture {
            case .permission: return .screen
            case .microphonePermission: return .microphone
            default: return nil
            }
        }
        if let camera = error as? CameraFailure, camera == .permission { return .camera }
        let issue = error as NSError
        if issue.domain == SCStreamErrorDomain && issue.code == SCStreamError.Code.userDeclined.rawValue { return .screen }
        return nil
    }

    var title: String {
        switch self {
        case .screen: return "Screen & System Audio Recording"
        case .microphone: return "Microphone"
        case .camera: return "Camera"
        }
    }

    var scope: String {
        switch self {
        case .screen:
            return "Allows Framebar to read your displays for screenshots, onscreen text, and recordings. Computer sound is saved only when you select System audio."
        case .microphone:
            return "Optional. Adds sound from your microphone when you turn it on for a recording."
        case .camera:
            return "Optional. Uses your camera for an inset or a full-frame view when you turn it on for a recording."
        }
    }

    var settingsPane: String {
        switch self {
        case .screen: return "Privacy_ScreenCapture"
        case .microphone: return "Privacy_Microphone"
        case .camera: return "Privacy_Camera"
        }
    }
}

enum CapturePermissionStatus: String {
    case allowed = "Allowed"
    case notGranted = "Not granted"   // Core Graphics only reports whether screen access is available.
    case notRequested = "Not requested"
    case denied = "Denied"
    case restricted = "Restricted"
    case unknown = "Unavailable"
}

@MainActor
final class CapturePermissions: ObservableObject {
    enum Action {
        case request, settings
    }

    struct System {
        var status: (CapturePermission) -> CapturePermissionStatus
        var request: (CapturePermission) async -> Bool
        var openSettings: (CapturePermission) -> Bool

        static let macOS = System(status: { permission in
            if permission == .screen { return CGPreflightScreenCaptureAccess() ? .allowed : .notGranted }
            switch AVCaptureDevice.authorizationStatus(for: permission == .microphone ? .audio : .video) {
            case .authorized: return .allowed
            case .notDetermined: return .notRequested
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        }, request: { permission in
            if permission == .screen { return CGRequestScreenCaptureAccess() }
            return await AVCaptureDevice.requestAccess(for: permission == .microphone ? .audio : .video)
        }, openSettings: { permission in
            guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + permission.settingsPane) else { return false }
            return NSWorkspace.shared.open(url)
        })
    }

    static let shared = CapturePermissions(system: .macOS, defaults: .standard)
    private let system: System
    private let defaults: UserDefaults
    // This flag selects the next setup action. Only macOS can confirm access.
    private let screenRequestKey = "permissions.didRequestScreenAccess"
    @Published private(set) var statuses: [CapturePermission: CapturePermissionStatus] = [:]
    @Published private(set) var requesting: CapturePermission?
    @Published private(set) var settingsError: String?

    init(system: System, defaults: UserDefaults) {
        self.system = system
        self.defaults = defaults
    }

    func refresh() {
        statuses = Dictionary(uniqueKeysWithValues: CapturePermission.allCases.map { ($0, system.status($0)) })
    }

    func requireScreenAccess() throws {
        guard system.status(.screen) == .allowed else { throw CaptureFailure.permission }
    }

    func action(for permission: CapturePermission, status: CapturePermissionStatus) -> Action {
        if status == .notRequested { return .request }
        if permission == .screen && status == .notGranted && !defaults.bool(forKey: screenRequestKey) { return .request }
        return .settings
    }

    func perform(_ action: Action, for permission: CapturePermission) async {
        guard requesting == nil else { return }
        settingsError = nil
        switch action {
        case .request:
            _ = await requestIfNeeded(permission)
            refresh()
        case .settings:
            if !system.openSettings(permission) {
                settingsError = "Open System Settings → Privacy & Security → " + permission.title + " to change Framebar’s access."
            }
        }
    }

    /// Used only by an explicit permission button or an enabled recording input.
    /// No capture session or device is opened to obtain permission.
    func requestIfNeeded(_ permission: CapturePermission) async -> Bool {
        let current = system.status(permission)
        if current == .allowed { return true }
        guard requesting == nil, action(for: permission, status: current) == .request else { return false }
        requesting = permission
        if permission == .screen { defaults.set(true, forKey: screenRequestKey) }
        let granted = await system.request(permission)
        requesting = nil
        statuses[permission] = system.status(permission)
        return granted
    }
}
