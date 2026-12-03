import Foundation
import ScreenCaptureKit

@MainActor
enum PermissionsSelfTest {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func run() async throws {
        guard CapturePermission.blocked(by: NSError(domain: SCStreamErrorDomain, code: -3801)) == .screen,
              CapturePermission.blocked(by: CaptureFailure.microphonePermission) == .microphone,
              CapturePermission.blocked(by: CameraFailure.permission) == .camera,
              CapturePermission.blocked(by: NSError(domain: SCStreamErrorDomain, code: -3811)) == nil,
              CapturePermission.blocked(by: CameraFailure.noDevice) == nil else {
            throw Failure("Permission setup did not distinguish an actual denial from a capture or hardware error.")
        }
        let suite = "FramebarPermissionsTest-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("Could not create isolated settings.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        var actual: [CapturePermission: CapturePermissionStatus] = [.screen: .notGranted, .microphone: .notRequested, .camera: .restricted]
        var checks: [CapturePermission] = []
        var requests: [CapturePermission] = []
        var opened: [CapturePermission] = []
        var duringRequest: (() async -> Void)?
        let system = CapturePermissions.System(status: {
            checks.append($0)
            return actual[$0] ?? .unknown
        }, request: { permission in
            requests.append(permission)
            await duringRequest?()
            if permission == .microphone { actual[permission] = .allowed; return true }
            return false
        }, openSettings: { permission in
            opened.append(permission)
            return permission != .camera
        })
        let permissions = CapturePermissions(system: system, defaults: defaults)
        guard checks.isEmpty, requests.isEmpty else { throw Failure("Creating Settings requested or checked permission.") }
        permissions.refresh()
        guard permissions.statuses == actual, requests.isEmpty, opened.isEmpty else {
            throw Failure("Reading permission status triggered a request or changed a result.")
        }
        checks.removeAll()
        do {
            try CaptureEngine.requireScreenAccess(using: permissions)
            throw Failure("A blocked screen capture continued.")
        } catch CaptureFailure.permission {}
        guard checks == [.screen], requests.isEmpty, permissions.action(for: .screen, status: .notGranted) == .request else {
            throw Failure("A blocked capture prompted or checked an optional input.")
        }
        await permissions.perform(.request, for: .screen)
        let reopened = CapturePermissions(system: system, defaults: defaults)
        reopened.refresh()
        guard reopened.statuses[.screen] == .notGranted, reopened.action(for: .screen, status: .notGranted) == .settings else {
            throw Failure("An earlier setup attempt was treated as permission or prompted again after relaunch.")
        }
        await reopened.perform(.request, for: .screen)
        await reopened.perform(.settings, for: .screen)
        guard requests == [.screen], opened == [.screen] else { throw Failure("The screen settings action repeated the system prompt.") }
        actual[.screen] = .allowed
        reopened.refresh()
        try CaptureEngine.requireScreenAccess(using: reopened)
        guard reopened.statuses[.screen] == .allowed else { throw Failure("External screen approval did not refresh.") }

        duringRequest = {
            await reopened.perform(.request, for: .microphone)
            await reopened.perform(.settings, for: .camera)
        }
        await reopened.perform(.request, for: .microphone)
        duringRequest = nil
        guard reopened.statuses[.microphone] == .allowed, await reopened.requestIfNeeded(.microphone),
              requests == [.screen, .microphone], opened == [.screen] else {
            throw Failure("A pending or approved microphone request opened another prompt.")
        }
        for blocked in [CapturePermissionStatus.restricted, .denied, .unknown] {
            actual[.camera] = blocked
            reopened.refresh()
            guard reopened.action(for: .camera, status: blocked) == .settings,
                  !(await reopened.requestIfNeeded(.camera)) else { throw Failure("An unavailable camera prompted or allowed recording.") }
        }
        await reopened.perform(.settings, for: .camera)
        guard requests == [.screen, .microphone], opened == [.screen, .camera],
              reopened.settingsError?.contains("Privacy & Security → Camera") == true else {
            throw Failure("Camera setup did not give the manual path after System Settings failed to open.")
        }
        actual[.screen] = .notGranted
        do {
            try CaptureEngine.requireScreenAccess(using: reopened)
            throw Failure("Cached screen permission survived system revocation.")
        } catch CaptureFailure.permission {}
    }
}
