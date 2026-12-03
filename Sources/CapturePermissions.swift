import AppKit
import AVFoundation
import ScreenCaptureKit

enum CapturePermission: CaseIterable {
    case screen, microphone, camera

    static func blocked(by error: Error) -> Self? {
        if let recovery = error as? RecordingRecoveryError { return recovery.blockedPermission }
        if let capture = error as? CaptureFailure {
            switch capture {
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
    case unverified = "Not checked"
    case notRequested = "Not requested"
    case denied = "Denied"
    case restricted = "Restricted"
    case unknown = "Unavailable"
}

// ScreenCaptureKit owns the actual sources. Settings only needs the success or
// error of asking for this list; it never starts a stream or takes a screenshot.
protocol CaptureSources {
    var displays: [SCDisplay] { get }
    var windows: [SCWindow] { get }
    var applications: [SCRunningApplication] { get }
}

extension SCShareableContent: CaptureSources {}

@MainActor
final class CapturePermissions: ObservableObject {
    enum Action {
        case request, settings
    }

    struct System {
        var status: (CapturePermission) -> CapturePermissionStatus
        var screenContent: @MainActor () async throws -> any CaptureSources
        var requestInput: @MainActor (CapturePermission) async -> Bool
        var openSettings: (CapturePermission) -> Bool

        static let macOS = System(status: { permission in
            if permission == .screen { return CGPreflightScreenCaptureAccess() ? .allowed : .unverified }
            switch AVCaptureDevice.authorizationStatus(for: permission == .microphone ? .audio : .video) {
            case .authorized: return .allowed
            case .notDetermined: return .notRequested
            case .denied: return .denied
            case .restricted: return .restricted
            @unknown default: return .unknown
            }
        }, screenContent: {
            try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }, requestInput: { permission in
            await AVCaptureDevice.requestAccess(for: permission == .microphone ? .audio : .video)
        }, openSettings: { permission in
            guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + permission.settingsPane) else { return false }
            return NSWorkspace.shared.open(url)
        })
    }

    static let shared = CapturePermissions(system: .macOS)
    private let system: System
    private var hintAtLastScreenCheck: CapturePermissionStatus?
    private typealias ContentResult = Result<any CaptureSources, Error>
    // nil means no OS lookup is in flight. An empty dictionary keeps an
    // outstanding macOS permission prompt available to the next caller.
    private var contentWaiters: [UUID: CheckedContinuation<ContentResult, Never>]?
    @Published private(set) var statuses: [CapturePermission: CapturePermissionStatus] = [:]
    @Published private var screenCheckID: UUID?
    var checkingScreen: Bool { screenCheckID != nil }
    @Published private(set) var requestingInput: CapturePermission?
    private var inputRequest: Task<Bool, Never>?
    @Published private(set) var settingsError: String?

    init(system: System) {
        self.system = system
    }

    // Safe on tab entry and application activation. A negative preflight does
    // not disprove a successful ScreenCaptureKit request on the same Mac.
    func refresh() {
        let hint = system.status(.screen)
        if hint != hintAtLastScreenCheck {
            hintAtLastScreenCheck = nil
            statuses[.screen] = hint
        }
        statuses[.microphone] = system.status(.microphone)
        statuses[.camera] = system.status(.camera)
    }

    private func recordScreenStatus(_ status: CapturePermissionStatus) {
        hintAtLastScreenCheck = system.status(.screen)
        statuses[.screen] = status
        settingsError = nil
    }

    // A screenshot or stream may still be refused after listing its sources.
    func screenCaptureWasDenied() {
        recordScreenStatus(.denied)
    }

    // Settings and captures share an in-flight OS request, never a cached grant.
    func shareableContent() async throws -> any CaptureSources {
        try await shareableContent(for: UUID())
    }

    private func shareableContent(for id: UUID) async throws -> any CaptureSources {
        let result: ContentResult = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                guard !Task.isCancelled else {
                    reply.resume(returning: .failure(CancellationError()))
                    return
                }
                if contentWaiters == nil {
                    contentWaiters = [id: reply]
                    Task { await fetchScreenContent() }
                } else {
                    contentWaiters?[id] = reply
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.cancelContentWaiter(id)
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func fetchScreenContent() async {
        guard contentWaiters?.isEmpty == false else { contentWaiters = nil; return }
        let result: ContentResult
        do {
            result = .success(try await system.screenContent())
        } catch {
            result = .failure(error)
        }
        let waiters = contentWaiters ?? [:]
        contentWaiters = nil
        guard !waiters.isEmpty else { return }
        switch result {
        case .success: recordScreenStatus(.allowed)
        case .failure(let error): recordScreenStatus(CapturePermission.blocked(by: error) == .screen ? .denied : .unknown)
        }
        for reply in waiters.values { reply.resume(returning: result) }
    }

    func verifyScreenAccess() async {
        guard screenCheckID == nil, !Task.isCancelled else { return }
        let id = UUID()
        screenCheckID = id
        defer { screenCheckID = nil }
        settingsError = nil
        LocalDiagnostics.shared.record(.screenAccessCheckStarted)
        do {
            _ = try await shareableContent(for: id)
            LocalDiagnostics.shared.record(.screenAccessCheckAllowed)
        } catch {
            if CapturePermission.blocked(by: error) == .screen {
                LocalDiagnostics.shared.record(.screenAccessCheckDenied, error: error)
            } else {
                LocalDiagnostics.shared.record(.screenAccessCheckUnconfirmed, error: error)
                if !(error is CancellationError) {
                    settingsError = "macOS couldn’t check screen access. " + error.localizedDescription
                }
            }
        }
    }

    func cancelScreenCheck() {
        if let id = screenCheckID { cancelContentWaiter(id) }
    }

    private func cancelContentWaiter(_ id: UUID) {
        contentWaiters?.removeValue(forKey: id)?.resume(returning: .failure(CancellationError()))
    }

    func action(for permission: CapturePermission, status: CapturePermissionStatus) -> Action {
        permission != .screen && status == .notRequested ? .request : .settings
    }

    func perform(_ action: Action, for permission: CapturePermission) async {
        settingsError = nil
        switch action {
        case .request:
            _ = await requestIfNeeded(permission)
        case .settings:
            if !system.openSettings(permission) {
                settingsError = "Open System Settings → Privacy & Security → " + permission.title + " to change Framebar’s access."
            } else if permission == .screen && statuses[.screen] == .allowed {
                hintAtLastScreenCheck = nil
                refresh()
            }
        }
    }

    /// Only enabled recording inputs and their permission buttons request AV access.
    func requestIfNeeded(_ permission: CapturePermission) async -> Bool {
        guard permission != .screen else { return false }
        while !Task.isCancelled {
            if requestingInput == permission, let pending = inputRequest {
                return await pending.value
            }
            let current = system.status(permission)
            statuses[permission] = current
            if current == .allowed { return true }
            guard action(for: permission, status: current) == .request else { return false }
            if let pending = inputRequest {
                // Another device is prompting. Recheck this device and the
                // caller's cancellation before asking about it.
                _ = await pending.value
                continue
            }
            let request = Task {
                defer { inputRequest = nil; requestingInput = nil }
                let granted = await system.requestInput(permission)
                statuses[permission] = system.status(permission)
                return granted
            }
            requestingInput = permission
            inputRequest = request
            return await request.value
        }
        return false
    }
}
