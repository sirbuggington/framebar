import CryptoKit
import Darwin
import Foundation

enum LinkSharingError: LocalizedError {
    case capture, changed, destination, response, receipt, capacity, refused, busy, offline

    var errorDescription: String? {
        switch self {
        case .capture: return "Choose a saved, nonempty capture and try again."
        case .changed: return "The capture changed. Review the updated preview and choose Upload link again."
        case .destination: return "The Filebin address could not be verified."
        case .response: return "Filebin did not confirm the operation."
        case .receipt: return "The app could not read or save its Shared Links history."
        case .capacity: return "Filebin is full. Try again later."
        case .refused: return "Filebin declined this file."
        case .busy: return "Filebin is busy. Try again later."
        case .offline: return "The app could not reach Filebin."
        }
    }
}

struct FilebinReceipt: Identifiable, Codable, Equatable {
    enum State: String, Codable { case unconfirmed, shared }
    static let extensions = ["png", "jpg", "jpeg", "heic", "heif", "gif", "mp4", "m4v", "mov"]

    let id: String
    let localName: String
    let remoteName: String
    let createdAt: Date
    // Present on new links so repeated shares of the same local file can verify and reuse them.
    var sourceKey: String?
    var contentHash: String?
    var expiry: Date?
    var state: State = .unconfirmed

    init(localName: String, fileExtension: String) throws {
        guard Self.extensions.contains(fileExtension) else { throw LinkSharingError.capture }
        id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.localName = localName
        remoteName = "capture." + fileExtension
        createdAt = Date()
    }

    func isExpired(at date: Date) -> Bool {
        guard state == .shared, let expiry else { return false }
        return expiry <= date
    }

    func needsAbsenceRecheck(afterFailedUpload: Bool, at date: Date) -> Bool {
        state == .unconfirmed && (afterFailedUpload || date.timeIntervalSince(createdAt) < 120)
    }

    func endpoint(file: Bool = false) throws -> URL {
        let validID = id.utf8.count == 32 && id.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
        guard validID, Self.extensions.contains(where: { remoteName == "capture." + $0 }),
              let base = URL(string: "https://filebin.net/" + id) else {
            throw LinkSharingError.destination
        }
        return file ? base.appendingPathComponent(remoteName) : base
    }
}

struct FilebinHistory {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("links.json") }

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "ScreenshotApp")
            .appendingPathComponent("Shared Links", isDirectory: true)
    }

    func read() throws -> [FilebinReceipt] {
        do {
            let rows = try JSONDecoder().decode([FilebinReceipt].self, from: Data(contentsOf: file))
            guard Set(rows.map(\.id)).count == rows.count else { throw LinkSharingError.receipt }
            for row in rows {
                _ = try row.endpoint()
                guard row.state != .shared || row.expiry != nil else { throw LinkSharingError.receipt }
            }
            return rows
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return []
        } catch { throw LinkSharingError.receipt }
    }

    func forgetExpired(_ id: String, at date: Date = Date()) throws -> [FilebinReceipt] {
        // Check the latest on-disk receipt while holding the same lock as every writer.
        try update { rows in rows.removeAll { $0.id == id && $0.isExpired(at: date) } }
    }

    @discardableResult
    func update(_ change: (inout [FilebinReceipt]) throws -> Void) throws -> [FilebinReceipt] {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // The JSON file is atomically replaced. Lock a separate, stable inode for
            // the entire transaction so every writer starts from the previous commit.
            let lockFile = directory.appendingPathComponent("links.lock")
            let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LinkSharingError.receipt }
            defer { _ = Darwin.close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw LinkSharingError.receipt }
            var rows = try read()
            try change(&rows)
            try JSONEncoder().encode(rows).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return rows
        } catch { throw LinkSharingError.receipt }
    }
}

final class FilebinTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let maximumResponseBytes = 65_536
    typealias Reply = (Data, URLResponse)
    private struct Pending {
        let continuation: CheckedContinuation<Reply, Error>
        let progress: (@Sendable (Int) -> Void)?
        var lastPercent = -1
        var body = Data()
    }
    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]

    func run(_ task: URLSessionDataTask, progress: (@Sendable (Int) -> Void)? = nil) async throws -> Reply {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    guard !Task.isCancelled else {
                        task.cancel()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    pending[task.taskIdentifier] = Pending(continuation: continuation, progress: progress)
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
            self.finish(task, error: CancellationError())
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let percent = min(100, Int(Double(totalBytesSent) / Double(totalBytesExpectedToSend) * 100))
        let notify = lock.withLock { () -> (@Sendable (Int) -> Void)? in
            guard let previous = pending[task.taskIdentifier]?.lastPercent, percent > previous else { return nil }
            pending[task.taskIdentifier]?.lastPercent = percent
            return pending[task.taskIdentifier]?.progress
        }
        notify?(percent)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard response is HTTPURLResponse, let destination = dataTask.originalRequest?.url,
              destination.scheme == "https", destination.host == "filebin.net",
              response.url?.absoluteString == destination.absoluteString,
              response.expectedContentLength <= Int64(Self.maximumResponseBytes) else {
            finish(dataTask, error: LinkSharingError.response)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceedsLimit = lock.withLock {
            guard let count = pending[dataTask.taskIdentifier]?.body.count else { return false }
            guard data.count <= Self.maximumResponseBytes - count else { return true }
            pending[dataTask.taskIdentifier]?.body.append(data)
            return false
        }
        if exceedsLimit {
            finish(dataTask, error: LinkSharingError.response)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        guard let received = lock.withLock({ pending.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error { received.continuation.resume(throwing: error) }
        else if let response = task.response {
            received.continuation.resume(returning: (received.body, response))
        } else { received.continuation.resume(throwing: LinkSharingError.response) }
    }
}

final class FilebinService {
    private let session: URLSession
    private let transfers = FilebinTransferDelegate()

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        session = URLSession(configuration: configuration, delegate: transfers, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func stop() { session.invalidateAndCancel() }

    private func request(_ method: String, _ receipt: FilebinReceipt, file: Bool = false) throws -> URLRequest {
        var request = URLRequest(url: try receipt.endpoint(file: file))
        request.httpMethod = method
        return request
    }

    private func status(_ result: (Data, URLResponse), for request: URLRequest) throws -> Int {
        guard let response = result.1 as? HTTPURLResponse, let expected = request.url,
              expected.scheme == "https", expected.host == "filebin.net",
              response.url?.absoluteString == expected.absoluteString else { throw LinkSharingError.response }
        switch response.statusCode {
        case 507: throw LinkSharingError.capacity
        case 400, 403, 405, 413, 415: throw LinkSharingError.refused
        case 429, 503: throw LinkSharingError.busy
        default: return response.statusCode
        }
    }

    private struct RemoteFile: Decodable {
        let filename: String
        let bytes: Int64
        let sha256: String

        func matches(_ receipt: FilebinReceipt, bytes expectedBytes: Int64, sha256 expectedHash: String) -> Bool {
            filename == receipt.remoteName && bytes == expectedBytes && sha256.lowercased() == expectedHash
        }
    }

    private struct UploadResult: Decodable {
        struct Bin: Decodable { let id: String; let expired_at: String }
        let bin: Bin
        let file: RemoteFile
    }

    private struct Inventory: Decodable {
        struct Bin: Decodable { let id: String; let readonly: Bool; let bytes: Int64? }
        let bin: Bin
        let files: [RemoteFile]?
        private enum CodingKeys: String, CodingKey { case bin, files }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            bin = try fields.decode(Bin.self, forKey: .bin)
            files = try fields.decode([RemoteFile]?.self, forKey: .files)
        }
    }

    func publish(file: URL, bytes: Int64, sha256: String, receipt: FilebinReceipt,
                 progress: (@Sendable (Int) -> Void)? = nil) async throws -> Date {
        try Task.checkCancellation()
        var upload = try request("POST", receipt, file: true)
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.setValue("application/json", forHTTPHeaderField: "Accept")
        upload.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
        upload.setValue(sha256, forHTTPHeaderField: "Content-SHA256")
        let result = try await transfers.run(session.uploadTask(with: upload, fromFile: file), progress: progress)
        try Task.checkCancellation()
        guard try status(result, for: upload) == 201,
              result.1.mimeType?.lowercased() == "application/json",
              let record = try? JSONDecoder().decode(UploadResult.self, from: result.0),
              record.bin.id == receipt.id,
              record.file.matches(receipt, bytes: bytes, sha256: sha256) else { throw LinkSharingError.response }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiry = formatter.date(from: record.bin.expired_at) ?? ISO8601DateFormatter().date(from: record.bin.expired_at)
        guard let expiry, expiry > Date() else { throw LinkSharingError.response }

        // Filebin permits deletion after locking, while recipients cannot replace or add files.
        try Task.checkCancellation()
        let lock = try request("PUT", receipt)
        let locked = try await transfers.run(session.dataTask(with: lock))
        try Task.checkCancellation()
        guard try status(locked, for: lock) == 200, locked.1.mimeType?.lowercased() == "text/plain" else {
            throw LinkSharingError.response
        }
        // The POST response can report the pre-upload bin count. Verify the actual
        // contents after locking, before making this capability URL available.
        guard try await confirms(receipt, bytes: bytes, sha256: sha256), expiry > Date() else {
            throw LinkSharingError.response
        }
        return expiry
    }

    func confirms(_ receipt: FilebinReceipt, bytes: Int64, sha256: String) async throws -> Bool {
        var inventoryRequest = try request("GET", receipt)
        inventoryRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        let inventoryResult = try await transfers.run(session.dataTask(with: inventoryRequest))
        try Task.checkCancellation()
        let code = try status(inventoryResult, for: inventoryRequest)
        if code == 404 || code == 410 { return false }
        guard code == 200,
              inventoryResult.1.mimeType?.lowercased() == "application/json",
              let inventory = try? JSONDecoder().decode(Inventory.self, from: inventoryResult.0),
              inventory.bin.id == receipt.id else { throw LinkSharingError.response }
        // Filebin can return an empty, writable bin description for a missing bin.
        if !inventory.bin.readonly, inventory.bin.bytes == 0, inventory.files?.isEmpty != false { return false }
        guard inventory.bin.readonly, let files = inventory.files, files.count == 1,
              files[0].matches(receipt, bytes: bytes, sha256: sha256) else {
            throw LinkSharingError.response
        }
        return true
    }

    enum Removal { case deleted, absent }

    func remove(_ receipt: FilebinReceipt) async throws -> Removal {
        let delete = try request("DELETE", receipt)
        let result = try await transfers.run(session.dataTask(with: delete))
        let code = try status(result, for: delete)
        switch code {
        case 200 where result.1.mimeType?.lowercased() == "text/plain": return .deleted
        case 404: return .absent
        default: throw LinkSharingError.response
        }
    }
}

// Each instance has its own UUID. An exclusive kernel lock follows each snapshot from
// atomic creation until the owning task releases it, including while URLSession reads it.
final class FilebinStaging: @unchecked Sendable {
    static let shared = FilebinStaging(root: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "ScreenshotApp")
        .appendingPathComponent("Filebin Staging v1", isDirectory: true))

    let root: URL
    private let instance = UUID().uuidString
    private let lock = NSLock()
    private var stopping = false

    init(root: URL) { self.root = root }

    func create(fileExtension: String, cloning source: Int32? = nil) throws -> StagedCaptureFile {
        try lock.withLock {
            guard !stopping else { throw CancellationError() }
            guard FilebinReceipt.extensions.contains(fileExtension) else { throw LinkSharingError.capture }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            guard ownsDirectory else { throw LinkSharingError.capture }
            let name = [instance, UUID().uuidString, fileExtension].joined(separator: ".")
            let url = root.appendingPathComponent(name)
            // An APFS clone freezes these bytes immediately, without writing the recording again.
            if let source, fclonefileat(source, AT_FDCWD, url.path, UInt32(CLONE_NOOWNERCOPY)) == 0 {
                let fd = Darwin.open(url.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0, fchmod(fd, 0o600) == 0 {
                    return StagedCaptureFile(url: url, fileDescriptor: fd, cloned: true)
                }
                if fd >= 0 { _ = Darwin.close(fd) }
                _ = Darwin.unlink(url.path)
            }
            let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LinkSharingError.capture }
            return StagedCaptureFile(url: url, fileDescriptor: fd)
        }
    }

    private var ownsDirectory: Bool {
        var info = stat()
        return lstat(root.path, &info) == 0 && info.st_uid == geteuid() &&
            info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) && info.st_mode & 0o077 == 0
    }

    func cleanUpStaleFiles() { clean(ownFilesAtQuit: false) }

    func stopAndDiscardOwnFiles() {
        lock.withLock {
            stopping = true
            clean(ownFilesAtQuit: true)
        }
    }

    private func clean(ownFilesAtQuit: Bool) {
        guard ownsDirectory, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            let parts = name.components(separatedBy: ".")
            guard parts.count == 3, UUID(uuidString: parts[0])?.uuidString == parts[0],
                  UUID(uuidString: parts[1])?.uuidString == parts[1],
                  FilebinReceipt.extensions.contains(parts[2]) else { continue }
            if ownFilesAtQuit && parts[0] != instance { continue }
            // The quit path may unlink this instance's open file. All other cleanup
            // must atomically acquire the kernel lock, which dies with the owner.
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (ownFilesAtQuit ? 0 : O_EXLOCK)
            let url = root.appendingPathComponent(name)
            let fd = Darwin.open(url.path, flags)
            guard fd >= 0 else { continue }
            let candidate = StagedCaptureFile(url: url, fileDescriptor: fd)
            candidate.discard()
        }
    }
}

final class StagedCaptureFile {
    let url: URL
    let handle: FileHandle

    let cloned: Bool

    init(url: URL, fileDescriptor: Int32, cloned: Bool = false) {
        self.cloned = cloned
        self.url = url
        handle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: true)
    }

    func discard() {
        var openFile = stat()
        var namedFile = stat()
        guard fstat(handle.fileDescriptor, &openFile) == 0, lstat(url.path, &namedFile) == 0,
              openFile.st_dev == namedFile.st_dev, openFile.st_ino == namedFile.st_ino,
              openFile.st_uid == geteuid(), openFile.st_nlink == 1,
              openFile.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return }
        _ = Darwin.unlink(url.path)
    }
}

struct SharingFileVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: timespec
    let changed: timespec

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size &&
        lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
        lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }

    static func read(_ url: URL) -> Self? {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Self(info)
    }
}

struct SharingSnapshot {
    private let staged: StagedCaptureFile
    var file: URL { staged.url }
    let bytes: Int64
    let sha256: String

    static func prepare(_ original: URL, staging: FilebinStaging = .shared, expected: SharingFileVersion? = nil) throws -> Self {
        let ext = original.pathExtension.lowercased()
        guard original.isFileURL, FilebinReceipt.extensions.contains(ext) else { throw LinkSharingError.capture }
        let scoped = original.startAccessingSecurityScopedResource()
        defer { if scoped { original.stopAccessingSecurityScopedResource() } }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let values = try original.resourceValues(forKeys: keys)
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LinkSharingError.capture }
        let fd = Darwin.open(original.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw LinkSharingError.capture }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw LinkSharingError.capture
        }
        let version = SharingFileVersion(info)
        if let expected, version != expected { throw LinkSharingError.changed }
        try Task.checkCancellation()
        let staged = try staging.create(fileExtension: ext, cloning: info.st_flags == 0 ? fd : nil)
        do {
            var bytes: Int64 = 0
            var digest = SHA256()
            let input = staged.cloned ? staged.handle : source
            while true {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
                if !staged.cloned { try staged.handle.write(contentsOf: chunk) }
                bytes += Int64(chunk.count)
                digest.update(data: chunk)
            }
            guard version == SharingFileVersion.read(original) else { throw LinkSharingError.changed }
            guard bytes > 0 else { throw LinkSharingError.capture }
            return Self(staged: staged, bytes: bytes, sha256: digest.finalize().map { String(format: "%02x", $0) }.joined())
        } catch {
            staged.discard()
            throw error
        }
    }

    static func key(for original: URL) -> String {
        SHA256.hash(data: Data(original.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func discard() { staged.discard() }
}
