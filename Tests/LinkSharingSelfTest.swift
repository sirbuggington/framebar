import Foundation

enum LinkSharingSelfTest {
    struct Failure: LocalizedError {
        let check: String
        var errorDescription: String? { "Shared Links test failed: " + check }
    }

    static func run() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let capture = directory.appendingPathComponent("Synthetic Example.png")
        try Data("abc".utf8).write(to: capture)
        let staging = FilebinStaging(root: directory.appendingPathComponent("staging"))
        let snapshot = try SharingSnapshot.prepare(capture, staging: staging)
        defer { snapshot.discard() }
        try verifyStaging(staging, capture: capture, live: snapshot)
        try Data("edited".utf8).write(to: capture)
        let receipt = try FilebinReceipt(localName: capture.lastPathComponent, fileExtension: "png")
        let otherReceipt = try FilebinReceipt(localName: capture.lastPathComponent, fileExtension: "png")
        let endpoint = try receipt.endpoint(file: true)
        guard receipt.id != otherReceipt.id, endpoint.host == "filebin.net", endpoint.scheme == "https",
              endpoint.path == "/" + receipt.id + "/capture.png", snapshot.bytes == 3,
              try Data(contentsOf: snapshot.file) == Data("abc".utf8),
              snapshot.sha256 == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" else {
            throw Failure(check: "stable capture and neutral destination")
        }

        let history = FilebinHistory(directory: directory.appendingPathComponent("history"))
        guard try history.read().isEmpty else { throw Failure(check: "new history") }
        try history.update { $0.append(receipt) }
        guard try history.read() == [receipt] else { throw Failure(check: "recover interrupted upload") }
        try await verifyHistoryTransactions(at: directory.appendingPathComponent("shared-history"), existing: receipt)
        try verifyOfflineExpiry(at: directory.appendingPathComponent("expired-history"))
        var tampered = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as! [String: Any]
        tampered["id"] = "../other"
        let invalid = try JSONDecoder().decode(FilebinReceipt.self, from: JSONSerialization.data(withJSONObject: tampered))
        do {
            _ = try invalid.endpoint()
            throw Failure(check: "reject invalid receipt")
        } catch LinkSharingError.destination {}

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LinkSharingMockProtocol.self]
        let service = FilebinService(configuration: config)
        func publish() async throws -> Date {
            try await service.publish(file: snapshot.file, bytes: snapshot.bytes, sha256: snapshot.sha256, receipt: receipt)
        }
        let mock = LinkSharingMockProtocol.script
        mock.reset(.success)
        let expiry = try await publish()
        guard expiry > Date(), mock.requests == ["POST", "PUT", "GET"] else { throw Failure(check: "verified locked upload") }
        var shared = receipt
        shared.state = .shared
        shared.expiry = expiry
        try history.update { $0[0] = shared }
        guard try history.read() == [shared] else { throw Failure(check: "persist verified link and expiry") }
        guard try await service.remove(receipt) == .deleted else { throw Failure(check: "remove") }
        mock.reset(.absent)
        guard try await service.remove(receipt) == .absent else { throw Failure(check: "remove already absent") }
        mock.reset(.htmlAbsent)
        guard try await service.remove(receipt) == .absent else { throw Failure(check: "recognize a same-origin HTML 404") }
        for mode in [LinkSharingScript.Mode.wrongHostAbsent, .htmlDeletion] {
            mock.reset(mode)
            do {
                _ = try await service.remove(receipt)
                throw Failure(check: "accepted unverified removal response")
            } catch LinkSharingError.response {}
        }
        for mode in [LinkSharingScript.Mode.badHash, .wrongHost, .badExpiry, .wrongBin, .redirect, .html, .wrongBytes,
                     .largeDeclaredResponse, .largeStreamedResponse] {
            mock.reset(mode)
            do {
                _ = try await publish()
                throw Failure(check: "invalid response accepted")
            } catch LinkSharingError.response {}
            guard mock.requests == ["POST"] else { throw Failure(check: "continued after invalid upload") }
        }
        mock.reset(.capacity)
        do {
            _ = try await publish()
            throw Failure(check: "accepted full host")
        } catch LinkSharingError.capacity {}
        mock.reset(.lockRefused)
        do {
            _ = try await publish()
            throw Failure(check: "accepted failed lock")
        } catch LinkSharingError.response {}

        for mode in [LinkSharingScript.Mode.unlockedInventory, .otherInventoryBin, .emptyInventory, .extraInventoryFile,
                     .wrongInventoryName, .wrongInventorySize, .wrongInventoryHash, .otherInventoryHost] {
            mock.reset(mode)
            do {
                _ = try await publish()
                throw Failure(check: "accepted invalid locked inventory")
            } catch LinkSharingError.response {}
            guard mock.requests == ["POST", "PUT", "GET"] else { throw Failure(check: "missing inventory verification") }
        }

        // Exercise the same redirect delegate attached to the real client. Never start the task.
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: endpoint)
        let target = URLRequest(url: URL(string: "https://elsewhere.invalid/new")!)
        let redirect = HTTPURLResponse(url: endpoint, statusCode: 307, httpVersion: nil,
                                       headerFields: ["Location": target.url!.absoluteString])!
        var blocked = false
        FilebinTransferDelegate().urlSession(session, task: task, willPerformHTTPRedirection: redirect,
                                           newRequest: target) { blocked = $0 == nil }
        guard blocked else { throw Failure(check: "redirect followed") }

        mock.reset(.stall)
        let pending = Task { try await publish() }
        for _ in 0..<200 where mock.requests.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        guard mock.requests == ["POST"] else {
            pending.cancel()
            throw Failure(check: "cancellation setup")
        }
        pending.cancel()
        do {
            _ = try await pending.value
            throw Failure(check: "cancellation ignored")
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {}
        guard mock.requests == ["POST"] else { throw Failure(check: "locked after cancellation") }
        try history.update { $0.removeAll() }
        guard try history.read().isEmpty else { throw Failure(check: "removal persisted") }
    }

    private static func verifyHistoryTransactions(at directory: URL, existing: FilebinReceipt) async throws {
        // Seed the pre-lock on-disk format, then exercise independent writers.
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("links.json")
        try JSONEncoder().encode([existing]).write(to: file)
        let additions = try (0..<8).map { try FilebinReceipt(localName: "Fixture " + String($0), fileExtension: "png") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for receipt in additions {
                group.addTask {
                    _ = try FilebinHistory(directory: directory).update { rows in
                        Thread.sleep(forTimeInterval: 0.002)
                        rows.append(receipt)
                    }
                }
            }
            try await group.waitForAll()
        }
        let rows = try FilebinHistory(directory: directory).read()
        guard rows.count == additions.count + 1, rows.contains(existing), additions.allSatisfy(rows.contains) else {
            throw Failure(check: "a concurrent history update lost a receipt")
        }
        let original = try Data(contentsOf: file)
        do {
            try FilebinHistory(directory: directory).update { rows in
                rows.removeAll()
                throw LinkSharingError.receipt
            }
            throw Failure(check: "history committed a failed update")
        } catch LinkSharingError.receipt {}
        guard try Data(contentsOf: file) == original else { throw Failure(check: "failed history update changed the file") }
    }

    private static func verifyOfflineExpiry(at directory: URL) throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let history = FilebinHistory(directory: directory)
        var expired = try FilebinReceipt(localName: "Expired.png", fileExtension: "png")
        expired.state = .shared
        expired.expiry = date
        var active = try FilebinReceipt(localName: "Active.png", fileExtension: "png")
        active.state = .shared
        active.expiry = date.addingTimeInterval(60)
        let pending = try FilebinReceipt(localName: "Unconfirmed.png", fileExtension: "png")
        try history.update { $0 = [active, expired, pending] }
        let before = date.addingTimeInterval(-1)
        guard !expired.isExpired(at: before), expired.isExpired(at: date),
              try history.forgetExpired(expired.id, at: before) == [active, expired, pending],
              try history.forgetExpired(active.id, at: date) == [active, expired, pending],
              try history.forgetExpired(pending.id, at: date) == [active, expired, pending],
              try history.forgetExpired(expired.id, at: date) == [active, pending],
              try FilebinHistory(directory: directory).read() == [active, pending] else {
            throw Failure(check: "forget only the selected expired local receipt")
        }
        guard pending.needsAbsenceRecheck(afterFailedUpload: false, at: pending.createdAt),
              pending.needsAbsenceRecheck(afterFailedUpload: true, at: pending.createdAt.addingTimeInterval(500)),
              !pending.needsAbsenceRecheck(afterFailedUpload: false, at: pending.createdAt.addingTimeInterval(120)),
              !active.needsAbsenceRecheck(afterFailedUpload: false, at: active.createdAt) else {
            throw Failure(check: "retain unconfirmed receipts after an early 404")
        }
    }

    private static func verifyStaging(_ first: FilebinStaging, capture: URL, live: SharingSnapshot) throws {
        let other = FilebinStaging(root: first.root)
        let stale = try other.create(fileExtension: "png")
        try stale.handle.write(contentsOf: Data("abandoned".utf8))
        // Process death closes the descriptor without running normal cleanup.
        try stale.handle.close()
        let unrelated = first.root.appendingPathComponent("leave-alone.png")
        try Data("unrelated".utf8).write(to: unrelated)
        let link = first.root.appendingPathComponent(UUID().uuidString + "." + UUID().uuidString + ".png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unrelated)
        let otherLive = try SharingSnapshot.prepare(capture, staging: other)
        defer { otherLive.discard() }
        FilebinStaging(root: first.root).cleanUpStaleFiles()
        let manager = FileManager.default
        guard !manager.fileExists(atPath: stale.url.path),
              manager.fileExists(atPath: live.file.path), manager.fileExists(atPath: otherLive.file.path),
              try Data(contentsOf: unrelated) == Data("unrelated".utf8),
              try manager.destinationOfSymbolicLink(atPath: link.path) == unrelated.path else {
            throw Failure(check: "recover abandoned staging and preserve live instances and unrelated files")
        }
        other.stopAndDiscardOwnFiles()
        guard !manager.fileExists(atPath: otherLive.file.path), manager.fileExists(atPath: live.file.path) else {
            throw Failure(check: "quit removed another instance’s capture or left its own")
        }
        do {
            _ = try SharingSnapshot.prepare(capture, staging: other)
            throw Failure(check: "quit allowed a new staging file")
        } catch is CancellationError {}
    }
}

private final class LinkSharingScript: @unchecked Sendable {
    enum Mode {
        case success, absent, badHash, wrongHost, badExpiry, wrongBin, redirect, html, wrongBytes, capacity, lockRefused, stall
        case htmlAbsent, wrongHostAbsent, htmlDeletion
        case largeDeclaredResponse, largeStreamedResponse
        case unlockedInventory, otherInventoryBin, emptyInventory, extraInventoryFile
        case wrongInventoryName, wrongInventorySize, wrongInventoryHash, otherInventoryHost
    }
    private let lock = NSLock()
    private var mode: Mode = .success
    private var methods: [String] = []

    var requests: [String] { lock.withLock { methods } }

    func reset(_ value: Mode) {
        lock.withLock { mode = value; methods = [] }
    }

    func next(_ method: String) -> Mode {
        lock.withLock {
            methods.append(method)
            return mode
        }
    }
}

private final class LinkSharingMockProtocol: URLProtocol {
    static let script = LinkSharingScript()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "filebin.net", url.scheme == "https",
              url.query == nil, let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: LinkSharingSelfTest.Failure(check: "unexpected request"))
            return
        }
        let mode = Self.script.next(method)
        if mode == .stall { return }
        var responseURL = url
        var status = 200
        var type = "text/plain"
        var data = Data()
        if method == "POST" {
            guard request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream",
                  request.value(forHTTPHeaderField: "Accept") == "application/json",
                  request.value(forHTTPHeaderField: "Content-Length") == "3",
                  let hash = request.value(forHTTPHeaderField: "Content-SHA256"),
                  url.lastPathComponent == "capture.png" else {
                client?.urlProtocol(self, didFailWithError: LinkSharingSelfTest.Failure(check: "upload headers or name"))
                return
            }
            let id = url.deletingLastPathComponent().lastPathComponent
            status = 201
            type = "application/json"
            let file: [String: Any] = ["filename": "capture.png", "bytes": mode == .wrongBytes ? 4 : 3,
                                       "sha256": mode == .badHash ? "wrong" : hash]
            let bin: [String: Any] = ["id": mode == .wrongBin ? "wrong" : id, "files": 0,
                                     "expired_at": mode == .badExpiry ? "invalid" : "2099-12-01T13:01:02.123456Z"]
            data = try! JSONSerialization.data(withJSONObject: ["file": file, "bin": bin])
            if mode == .capacity { status = 507 }
            if mode == .redirect { status = 307 }
            if mode == .html { type = "text/html" }
            if mode == .wrongHost { responseURL = URL(string: "https://elsewhere.invalid/")! }
        } else if method == "DELETE" {
            if [.absent, .htmlAbsent, .wrongHostAbsent].contains(mode) { status = 404 }
            if mode == .htmlAbsent || mode == .htmlDeletion { type = "text/html" }
            if mode == .wrongHostAbsent { responseURL = URL(string: "https://elsewhere.invalid/")! }
        } else if method == "PUT" {
            status = mode == .lockRefused ? 500 : 200
        } else if method == "GET" {
            guard request.value(forHTTPHeaderField: "Accept") == "application/json", url.pathComponents.count == 2 else {
                client?.urlProtocol(self, didFailWithError: LinkSharingSelfTest.Failure(check: "inventory destination or headers"))
                return
            }
            type = "application/json"
            let bin: [String: Any] = ["id": mode == .otherInventoryBin ? "wrong" : url.lastPathComponent,
                                      "readonly": mode != .unlockedInventory]
            let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            let file: [String: Any] = ["filename": mode == .wrongInventoryName ? "other.png" : "capture.png",
                                       "bytes": mode == .wrongInventorySize ? 4 : 3,
                                       "sha256": mode == .wrongInventoryHash ? "wrong" : hash]
            var files = [file]
            if mode == .emptyInventory { files = [] }
            if mode == .extraInventoryFile { files.append(file) }
            if mode == .otherInventoryHost { responseURL = URL(string: "https://elsewhere.invalid/")! }
            data = try! JSONSerialization.data(withJSONObject: ["bin": bin, "files": files])
        } else {
            status = 405
        }
        var headers = ["Content-Type": type]
        if mode == .largeDeclaredResponse { headers["Content-Length"] = String(FilebinTransferDelegate.maximumResponseBytes + 1) }
        let response = HTTPURLResponse(url: responseURL, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        if mode == .largeStreamedResponse {
            let padding = Data(repeating: 32, count: FilebinTransferDelegate.maximumResponseBytes / 2)
            client?.urlProtocol(self, didLoad: padding)
            client?.urlProtocol(self, didLoad: padding)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
