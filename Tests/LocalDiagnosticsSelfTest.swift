import Foundation

enum LocalDiagnosticsSelfTest {
    static func run() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: scratch) }
        let off = LocalDiagnostics(directory: scratch, enabled: false)
        off.record(.appLaunched)
        off.flush()
        guard !fm.fileExists(atPath: scratch.path) else {
            throw RecordingFailure("A default install wrote diagnostic files.")
        }
        let log = LocalDiagnostics(directory: scratch, enabled: true, limit: 260)
        let marker = "sensitive-test-marker"
        let cause = NSError(domain: NSOSStatusErrorDomain, code: -50,
                            userInfo: [NSLocalizedDescriptionKey: marker])
        let issue = NSError(domain: marker, code: 4, userInfo: [NSUnderlyingErrorKey: cause,
                                                               NSFilePathErrorKey: marker])
        for _ in 0..<10 { log.record(.screenWriterStarted) }
        log.record(.cameraExportFailed, error: issue)
        log.flush()
        guard try scratch.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw RecordingFailure("Local diagnostics could be included in backups.")
        }
        let names = try fm.contentsOfDirectory(atPath: scratch.path)
        guard Set(names) == ["diagnostics.log", "diagnostics.previous.log"] else {
            throw RecordingFailure("Local diagnostics did not rotate into two files.")
        }
        for name in names {
            let file = scratch.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: file.path)
            let contents = try Data(contentsOf: file)
            guard attrs[.posixPermissions] as? Int == 0o600, contents.count <= 260,
                  !String(decoding: contents, as: UTF8.self).contains(marker) else {
                throw RecordingFailure("The diagnostic logs exceeded their privacy or size bounds.")
            }
        }
        let current = try String(contentsOf: scratch.appendingPathComponent("diagnostics.log"), encoding: .utf8)
        guard current.contains("cameraExportFailed error=other/4 cause=NSOSStatusErrorDomain/-50") else {
            throw RecordingFailure("A camera error lost its stage or safe system error code.")
        }
    }
}
