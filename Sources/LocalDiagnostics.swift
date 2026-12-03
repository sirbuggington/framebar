import Foundation
import Darwin

/// This host-specific preference is set once by the local install. Ordinary builds start with diagnostics off.
final class LocalDiagnostics: @unchecked Sendable {
    enum Event: String {
        case appLaunched, appError, movieImportFailed, movieImported
        case screenAccessCheckStarted, screenAccessCheckAllowed, screenAccessCheckDenied, screenAccessCheckUnconfirmed
        case cameraStarting, cameraStarted, cameraFinishing, cameraFinished, cameraCaptureFailed
        case cameraExporting, cameraExported, cameraExportRetry, cameraExportFailed, cameraSourcesRetained
        case screenWriterStarted, screenWriterFailed, screenWriterFinished
        case clickMonitorReady, clickMonitorUnavailable, clicksSaved, clicksEmpty, clicksSaveFailed
        case clickMonitorNoEvents, clickMonitorFilteredAll, clickMonitorAccepted
        case editorHasClicks, editorNoClicks
    }

    static let shared: LocalDiagnostics = {
        let key = "FramebarLocalDiagnostics" as CFString
        let app = kCFPreferencesCurrentApplication
        let user = kCFPreferencesCurrentUser
        let host = kCFPreferencesCurrentHost
        if CommandLine.arguments.contains("--enable-local-diagnostics") {
            CFPreferencesSetValue(key, kCFBooleanTrue, app, user, host)
            CFPreferencesSynchronize(app, user, host)
        }
        let enabled = CFPreferencesCopyValue(key, app, user, host) as? Bool == true
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return LocalDiagnostics(directory: library.appendingPathComponent("Logs/Framebar", isDirectory: true), enabled: enabled)
    }()

    let enabled: Bool
    let directory: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "local.framebar.diagnostics")
    private let current = "diagnostics.log"
    private let previous = "diagnostics.previous.log"

    init(directory: URL, enabled: Bool, limit: Int = 256 * 1024) {
        self.directory = directory
        self.enabled = enabled
        self.limit = limit
    }

    func record(_ event: Event, error: Error? = nil) {
        guard enabled else { return }
        var fields = event.rawValue
        if event == .appLaunched, let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           let build = Int(version) { fields += " build=\(build)" }
        if let error {
            let issue = error as NSError
            fields += " error=" + Self.errorCode(issue)
            if let cause = issue.userInfo[NSUnderlyingErrorKey] as? NSError {
                fields += " cause=" + Self.errorCode(cause)
            }
        }
        enqueue(fields)
    }

    func record(options: RecordingChoices) {
        guard enabled else { return }
        let fields = ["recordingRequested", "target=\(options.target)", "format=\(options.gif ? "gif" : "mp4")",
                      "fps=\(options.fps)", "edge=\(options.longestEdge)", "quality=\(options.quality)",
                      "camera=\(options.camera)", "position=\(options.cameraPosition)", "shape=\(options.cameraShape)",
                      "cameraSize=\(options.cameraSize)", "clickStyle=\(options.clickStyle)",
                      "mic=\(options.microphone)", "systemAudio=\(options.systemAudio)", "followClicks=\(options.smartZoom)"]
        enqueue(fields.joined(separator: " "))
    }

    // Never serialize an error description, arbitrary domain, userInfo, path or capture contents.
    private static func errorCode(_ error: NSError) -> String {
        let domains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, "AVFoundationErrorDomain", "FramebarCamera",
                       "com.apple.ScreenCaptureKit.SCStreamErrorDomain", "NSURLErrorDomain", "NSMachErrorDomain"]
        let domain = domains.contains(error.domain) ? error.domain : "other"
        return "\(domain)/\(error.code)"
    }

    private func enqueue(_ fields: String) {
        let date = Date()
        queue.async {
            let line = date.formatted(.iso8601) + " " + fields + "\n"
            self.append(Data(line.utf8))
        }
    }

    func flush() { queue.sync {} }

    private func append(_ data: Data) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch { return }
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return }
        defer { close(dir) }
        guard flock(dir, LOCK_EX) == 0 else { return }
        defer { flock(dir, LOCK_UN) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = directory
        do { try url.setResourceValues(values) } catch { return }

        func openLog() -> Int32 {
            openat(dir, current, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        }
        func privateFile(_ fd: Int32, _ info: inout stat) -> Bool {
            fd >= 0 && fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG &&
                info.st_uid == geteuid() && info.st_nlink == 1 && fchmod(fd, 0o600) == 0
        }
        var fd = openLog()
        defer { if fd >= 0 { close(fd) } }
        var info = stat()
        guard privateFile(fd, &info), data.count <= limit else { return }
        if info.st_size + Int64(data.count) > limit {
            guard renameat(dir, current, dir, previous) == 0 else { return }
            close(fd)
            fd = openLog()
            guard privateFile(fd, &info) else { return }
        }
        data.withUnsafeBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let count = Darwin.write(fd, address.advanced(by: written), data.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                written += count
            }
        }
    }
}
