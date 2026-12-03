import Foundation
import ScreenCaptureKit

@MainActor
enum PermissionsSelfTest {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Sources: CaptureSources {
        let displays: [SCDisplay] = []
        let windows: [SCWindow] = []
        let applications: [SCRunningApplication] = []
    }

    static func run() async throws {
        let denial = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        let internalError = NSError(domain: SCStreamErrorDomain, code: -3811)
        guard CapturePermission.blocked(by: denial) == .screen,
              CapturePermission.blocked(by: CaptureFailure.microphonePermission) == .microphone,
              CapturePermission.blocked(by: CameraFailure.permission) == .camera,
              CapturePermission.blocked(by: internalError) == nil,
              CapturePermission.blocked(by: NSError(domain: NSPOSIXErrorDomain, code: denial.code)) == nil,
              CapturePermission.blocked(by: CameraFailure.noDevice) == nil else {
            throw Failure("Permission setup did not distinguish an actual denial from a capture or hardware error.")
        }
        var actual: [CapturePermission: CapturePermissionStatus] = [.screen: .unverified, .microphone: .notRequested, .camera: .restricted]
        var checks: [CapturePermission] = []
        var requests: [CapturePermission] = []
        var opened: [CapturePermission] = []
        var lookups = 0
        var lookupError: Error?
        var duringLookup: (() async -> Void)?
        let system = CapturePermissions.System(status: {
            checks.append($0)
            return actual[$0] ?? .unknown
        }, screenContent: {
            lookups += 1
            await duringLookup?()
            if let lookupError { throw lookupError }
            return Sources()
        }, requestInput: { permission in
            requests.append(permission)
            if permission == .microphone { actual[permission] = .allowed; return true }
            return false
        }, openSettings: { permission in
            opened.append(permission)
            return permission != .camera
        })
        let permissions = CapturePermissions(system: system)
        guard checks.isEmpty, lookups == 0, requests.isEmpty else { throw Failure("Initialization checked permission.") }
        permissions.refresh()
        permissions.refresh()
        guard permissions.statuses == actual, lookups == 0, requests.isEmpty, opened.isEmpty else {
            throw Failure("Opening or reactivating Settings triggered a request or reported a denial.")
        }

        // The system's source list is deliberately empty. Reaching display
        // selection proves the normal screenshot action passed a negative preflight.
        checks.removeAll()
        do {
            _ = try await CaptureEngine.capture(.screen, cursor: false, shadow: false, permissions: permissions)
            throw Failure("An empty display list produced a screenshot.")
        } catch CaptureFailure.missingDisplay {}
        guard lookups == 1, checks == [.screen], permissions.statuses[.screen] == .allowed, requests.isEmpty else {
            throw Failure("A negative preflight blocked an authorized screenshot or requested an optional device.")
        }
        permissions.refresh()
        guard permissions.statuses[.screen] == .allowed, lookups == 1 else {
            throw Failure("A passive refresh lost the successful ScreenCaptureKit result.")
        }

        actual[.screen] = .allowed
        permissions.refresh()
        lookupError = denial
        do {
            _ = try await CaptureEngine.capture(.screen, cursor: false, shadow: false, permissions: permissions)
            throw Failure("A fresh capture continued after macOS denied it.")
        } catch let error as NSError where error == denial {}
        permissions.refresh()
        guard permissions.statuses[.screen] == .denied, lookups == 2 else {
            throw Failure("A positive preflight or an earlier success masked a real denial.")
        }
        await permissions.perform(.settings, for: .screen)
        permissions.refresh()
        guard opened == [.screen], lookups == 2, permissions.statuses[.screen] == .denied else {
            throw Failure("Opening System Settings masked a real denial or started another request.")
        }
        actual[.screen] = .unverified
        lookupError = nil
        duringLookup = {
            permissions.refresh()
            await permissions.verifyScreenAccess()
            await permissions.perform(.settings, for: .screen)
        }
        await permissions.verifyScreenAccess()
        duringLookup = nil
        permissions.refresh()
        guard lookups == 3, requests.isEmpty, opened == [.screen, .screen], permissions.statuses[.screen] == .allowed else {
            throw Failure("Checking permission after approval failed or repeated the system request on activation.")
        }
        permissions.screenCaptureWasDenied()
        permissions.refresh()
        guard permissions.statuses[.screen] == .denied else { throw Failure("A denial after selecting a capture source was lost.") }
        actual[.screen] = .allowed
        permissions.refresh()
        guard permissions.statuses[.screen] == .allowed else { throw Failure("External screen approval did not refresh.") }
        actual[.screen] = .unverified
        permissions.refresh()
        guard permissions.statuses[.screen] == .unverified else { throw Failure("A changed preflight retained an earlier grant.") }

        lookupError = internalError
        await permissions.verifyScreenAccess()
        guard lookups == 4, permissions.statuses[.screen] == .unknown, permissions.settingsError != nil else {
            throw Failure("A screen service error was reported as permission denial or success.")
        }
        lookupError = denial
        await permissions.verifyScreenAccess()
        guard lookups == 5, permissions.statuses[.screen] == .denied, permissions.settingsError == nil else {
            throw Failure("An explicit check did not report macOS’s refusal.")
        }
        let reopened = CapturePermissions(system: system)
        reopened.refresh()
        guard reopened.statuses[.screen] == .unverified, lookups == 5 else {
            throw Failure("Restarting reused an earlier outcome or triggered another request.")
        }

        await reopened.perform(.request, for: .microphone)
        guard reopened.statuses[.microphone] == .allowed, await reopened.requestIfNeeded(.microphone),
              requests == [.microphone], opened == [.screen, .screen], lookups == 5 else {
            throw Failure("An approved microphone request opened another prompt.")
        }
        for blocked in [CapturePermissionStatus.restricted, .denied, .unknown] {
            actual[.camera] = blocked
            reopened.refresh()
            guard reopened.action(for: .camera, status: blocked) == .settings,
                  !(await reopened.requestIfNeeded(.camera)) else { throw Failure("An unavailable camera prompted or allowed recording.") }
        }
        await reopened.perform(.settings, for: .camera)
        guard requests == [.microphone], opened == [.screen, .screen, .camera], lookups == 5,
              reopened.settingsError?.contains("Privacy & Security → Camera") == true else {
            throw Failure("Camera setup did not give the manual path after System Settings failed to open.")
        }
        try await checkSharedLookupCancellation()
        try await checkPermissionControlsWhileWaiting()
    }

    private static func checkSharedLookupCancellation() async throws {
        var lookupCount = 0
        var holdReply = true
        var held: [CheckedContinuation<Void, Never>] = []
        let system = CapturePermissions.System(status: { _ in .unverified }, screenContent: {
            lookupCount += 1
            if holdReply { await withCheckedContinuation { held.append($0) } }
            return Sources()
        }, requestInput: { _ in false }, openSettings: { _ in false })
        let permissions = CapturePermissions(system: system)
        func releaseReplies() {
            holdReply = false
            let replies = held
            held.removeAll()
            for reply in replies { reply.resume() }
        }
        defer { releaseReplies() }

        var captureCanceled = false
        let capture = Task {
            do {
                _ = try await CaptureEngine.capture(.screen, cursor: false, shadow: false, permissions: permissions)
            } catch is CancellationError { captureCanceled = true }
        }
        defer { capture.cancel() }
        guard await waitFor({ !held.isEmpty }) else { throw Failure("The screenshot did not start a screen lookup.") }
        let check = Task { await permissions.verifyScreenAccess() }
        defer { check.cancel() }
        guard await waitFor({ permissions.checkingScreen }) else { throw Failure("The explicit screen check did not start.") }

        capture.cancel()
        guard await waitFor({ captureCanceled }), permissions.checkingScreen, lookupCount == 1 else {
            throw Failure("Canceling a screenshot waited for the OS, canceled the other caller, or opened a second prompt.")
        }
        releaseReplies()
        await check.value
        guard lookupCount == 1, !permissions.checkingScreen, permissions.statuses[.screen] == .allowed else {
            throw Failure("The surviving screen check failed to receive the original permission result.")
        }
    }

    private static func checkPermissionControlsWhileWaiting() async throws {
        var replies: [CheckedContinuation<Void, Never>] = []
        var microphoneReply: CheckedContinuation<Void, Never>?
        var requested: [CapturePermission] = []
        var opened: [CapturePermission] = []
        var held = true
        var lookups = 0
        let permissions = CapturePermissions(system: .init(status: { $0 == .screen ? .unverified : .notRequested },
            screenContent: {
                lookups += 1
                if held { await withCheckedContinuation { replies.append($0) } }
                return Sources()
            }, requestInput: { permission in
                requested.append(permission)
                if permission == .microphone && held {
                    await withCheckedContinuation { microphoneReply = $0 }
                }
                return true
            }, openSettings: { opened.append($0); return true }))
        func finishRequests() {
            held = false
            microphoneReply?.resume()
            microphoneReply = nil
            let pending = replies
            replies.removeAll()
            for reply in pending { reply.resume() }
        }
        defer { finishRequests() }

        let firstCheck = Task { await permissions.verifyScreenAccess() }
        guard await waitFor({ !replies.isEmpty }) else { throw Failure("The explicit check did not reach macOS.") }
        await permissions.verifyScreenAccess()
        await permissions.perform(.settings, for: .screen)
        guard opened == [.screen], lookups == 1 else { throw Failure("The stalled check blocked System Settings or repeated the prompt.") }

        let firstMic = Task { await permissions.requestIfNeeded(.microphone) }
        guard await waitFor({ microphoneReply != nil }) else { throw Failure("A screen check blocked microphone authorization.") }
        var joined = false
        var queued = false
        let sameMic = Task { joined = true; return await permissions.requestIfNeeded(.microphone) }
        let camera = Task { queued = true; return await permissions.requestIfNeeded(.camera) }
        guard await waitFor({ joined && queued }) else { throw Failure("Concurrent device requests did not enter.") }
        await permissions.perform(.settings, for: .camera)
        guard requested == [.microphone], opened == [.screen, .camera] else {
            throw Failure("Pending optional requests duplicated or overlapped prompts, or blocked privacy settings.")
        }
        microphoneReply?.resume()
        microphoneReply = nil
        guard await firstMic.value, await sameMic.value, await camera.value, requested == [.microphone, .camera] else {
            throw Failure("A caller received a false denial while its device or a different device was requesting access.")
        }
        permissions.cancelScreenCheck()
        guard await waitFor({ !permissions.checkingScreen }), lookups == 1, held else {
            throw Failure("Cancel Check could not release Settings while macOS was waiting.")
        }
        await firstCheck.value
        let retry = Task { await permissions.verifyScreenAccess() }
        guard await waitFor({ permissions.checkingScreen }) else { throw Failure("Could not retry the canceled check.") }
        finishRequests()
        await retry.value
        guard lookups == 1, permissions.statuses[.screen] == .allowed, !permissions.checkingScreen else {
            throw Failure("A retry lost the original result or opened another macOS prompt.")
        }
    }

    // Hold the OS reply explicitly. The deadline only prevents a broken
    // implementation from hanging the suite.
    private static func waitFor(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() && ContinuousClock.now < deadline { await Task.yield() }
        return condition()
    }
}
