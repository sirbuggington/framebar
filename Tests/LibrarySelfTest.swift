import AppKit
import CoreImage
import CoreText

@MainActor
enum LibrarySelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ passed: Bool, _ message: String) throws {
        if !passed { throw Failure(message: message) }
    }

    static func run() async throws {
        let files = FileManager.default
        let identifier = "FramebarLibraryTest-" + UUID().uuidString
        let base = files.temporaryDirectory.appendingPathComponent(identifier, isDirectory: true)
        let vault = base.appendingPathComponent("Framebar", isDirectory: true)
        let trash = base.appendingPathComponent("Test Trash", isDirectory: true)
        try files.createDirectory(at: trash, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        guard let settings = UserDefaults(suiteName: identifier) else { throw Failure(message: "Test preferences unavailable") }
        defer { settings.removePersistentDomain(forName: identifier) }
        var current = Date()
        var denyTrash = false
        let library = CaptureLibrary(storageDirectory: vault, defaults: settings, now: { current }, moveToTrash: { item in
            if denyTrash { throw CocoaError(.fileWriteNoPermission) }
            try files.moveItem(at: item, to: trash.appendingPathComponent(item.lastPathComponent))
        })
        try check(library.latest == nil && library.issue == nil, "New history did not open empty")
        let textImage = try makeImage(text: "Framebar local capture")
        let first = try library.store(image: textImage)
        let second = try library.store(image: textImage)
        try check(first != second && library.entries.count == 2, "Same-second screenshots collided")
        try check(NSImage(contentsOf: first) != nil, "Stored screenshot was unreadable")
        let permissions = try files.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber
        try check(permissions?.intValue == 0o600, "Stored screenshot was not private")
        let folderMode = try files.attributesOfItem(atPath: first.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
        try check(folderMode?.intValue == 0o700, "Capture folder was not private")
        try check(library.entries.allSatisfy { $0.matches("today PNG") && !$0.matches("video") }, "Type/date search failed")

        let source = base.appendingPathComponent("source.mov")
        let metadata = base.appendingPathComponent("source.framecursor.json")
        let payload = Data([0x01, 0x02, 0x03])
        let cursor = Data(#"{"samples":[]}"#.utf8)
        try payload.write(to: source)
        try cursor.write(to: metadata)
        current = current.addingTimeInterval(60)
        var importUpdates = [Double]()
        let movie = try await library.store(movieAt: source, progress: MovieProgress { _, value in
            if let value { importUpdates.append(value) }
        })
        try check(importUpdates.first == 0 && importUpdates.last == 1 && importUpdates == importUpdates.sorted(),
                  "The history import did not report actual file copy progress.")
        let largeSource = base.appendingPathComponent("Large.mov")
        let largeCopy = base.appendingPathComponent("Byte copy.mov")
        let largePayload = Data(repeating: 0x7a, count: 3 * 1024 * 1024)
        try largePayload.write(to: largeSource)
        var copyUpdates = [Double]()
        try await CaptureLibrary.copyMovieBytes(largeSource, to: largeCopy, size: largePayload.count,
                                                progress: MovieProgress { _, value in
            if let value { copyUpdates.append(value) }
        })
        try check(copyUpdates == [1.0 / 3, 2.0 / 3, 1] && (try Data(contentsOf: largeCopy)) == largePayload,
                  "A non-cloned import reported the wrong bytes or changed the movie.")
        let copiedMetadata = movie.deletingPathExtension().appendingPathExtension("framecursor.json")
        let storedBytes = try Data(contentsOf: movie)
        let originalBytes = try Data(contentsOf: source)
        let storedMetadata = try Data(contentsOf: copiedMetadata)
        try check(storedBytes == payload && originalBytes == payload && storedMetadata == cursor, "Media/metadata copy lost data")
        try check(library.entries.count == 3, "Expected three media files in history, found \(library.entries.count)")
        guard let selected = library.entries.first(where: { $0.url == movie }) else {
            throw Failure(message: "Saved movie URL did not match any entry in history")
        }
        try check(library.latest == movie, "The newly stored recording was not first in history")
        let reopened = CaptureLibrary(storageDirectory: vault, defaults: settings, now: { current })
        try check(reopened.latest == movie, "Reopened history lost the latest capture")
        denyTrash = true
        var refused = false
        do { try library.trash(selected) } catch { refused = true }
        try check(refused && files.fileExists(atPath: copiedMetadata.path) && library.latest == movie, "Failed Trash lost a capture")
        denyTrash = false
        try library.trash(selected)
        let recoveredFolder = trash.appendingPathComponent(movie.deletingLastPathComponent().lastPathComponent)
        try check(files.fileExists(atPath: recoveredFolder.appendingPathComponent(copiedMetadata.lastPathComponent).path) &&
                  files.fileExists(atPath: recoveredFolder.appendingPathComponent(movie.lastPathComponent).path) &&
                  !files.fileExists(atPath: movie.path), "Trash did not preserve media and metadata together")

        // A bad companion file must leave the source and existing library untouched.
        try files.removeItem(at: metadata)
        try files.createDirectory(at: metadata, withIntermediateDirectories: false)
        var rejected = false
        do { _ = try await library.store(movieAt: source) } catch { rejected = true }
        try check(rejected && files.fileExists(atPath: source.path) && library.entries.count == 2, "Failed import changed existing captures")
        let children = try files.contentsOfDirectory(atPath: first.deletingLastPathComponent().deletingLastPathComponent().path)
        try check(children.allSatisfy { !$0.hasPrefix(".partial-") }, "Failed save left temporary output behind")
        current = Calendar.current.date(byAdding: .day, value: 31, to: current)!
        settings.set(0, forKey: "historyDays")
        library.prune()
        try check(library.entries.count == 2, "Keep forever expired captures")
        settings.removeObject(forKey: "historyDays")
        denyTrash = true
        library.prune()
        try check(library.entries.count == 2 && library.issue != nil, "Retention hid a failed removal")
        denyTrash = false
        guard let protected = library.entries.first(where: { $0.url == first }) else {
            throw Failure(message: "Missing screenshot for protected-folder check")
        }
        let note = first.deletingLastPathComponent().appendingPathComponent("My notes.txt")
        let noteBytes = Data("Keep this file".utf8)
        try noteBytes.write(to: note)
        var refusedExtra = false
        do { try library.trash(protected) } catch { refusedExtra = true }
        try check(refusedExtra, "Trash accepted a folder containing an unrelated file")
        library.prune()
        let retainedNote = try Data(contentsOf: note)
        try check(library.entries.map(\.url) == [first] && retainedNote == noteBytes &&
                  library.issue?.contains(first.lastPathComponent) == true,
                  "Expiry failed to preserve or identify a capture with unrelated files")
        try files.removeItem(at: note)
        library.prune()
        try check(library.entries.isEmpty && library.issue == nil, "Default expiry did not remove captures after 30 days")

        try await checkFileRecovery(in: base, preferences: settings)
        try checkProjectInputs(in: base, image: textImage)

        let recognized = try await TextRecognition.recognize(textImage)
        try check(recognized.localizedCaseInsensitiveContains("Framebar local capture"), "Synthetic screenshot text was not recognized")
        let blank = try await TextRecognition.recognize(makeImage(text: ""))
        try check(blank.isEmpty, "Blank screenshot produced text")
        let qrValue = "https://example.invalid/test-qr"
        let qr = try makeQR(qrValue)
        let decoded = try await TextRecognition.recognize(qr)
        try check(decoded.contains(qrValue), "Synthetic QR code was not recognized")
    }

    private static func checkFileRecovery(in base: URL, preferences: UserDefaults) async throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("Recovery", isDirectory: true)
        let sourceFolder = fm.temporaryDirectory.appendingPathComponent("FrameRecording-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: sourceFolder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: sourceFolder) }
        let movie = sourceFolder.appendingPathComponent("Recording.gif")
        guard let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7") else {
            throw Failure(message: "Invalid GIF fixture")
        }
        try gif.write(to: movie)
        let metadata = movie.deletingPathExtension().appendingPathExtension("framecursor.json")
        let cursor = Data(#"{"samples":[]}"#.utf8)
        let recovery = CaptureRecovery(root: root, defaults: preferences)
        func pending() -> [URL] { CaptureRecovery(root: root, defaults: preferences).files }

        // A failed companion copy must keep the original pair together.
        try fm.createDirectory(at: metadata, withIntermediateDirectories: false)
        try check(recovery.preserve(movie) == movie && pending().count == 1, "An incomplete recovery copy hid the original recording")
        try check(try Data(contentsOf: movie) == gif && fm.fileExists(atPath: metadata.path), "Failed recovery separated the source pair")
        try fm.removeItem(at: metadata)
        try cursor.write(to: metadata)
        guard let durable = recovery.preserve(movie) else { throw Failure(message: "Valid recording was not recoverable") }
        let folder = durable.deletingLastPathComponent()
        let durableMetadata = durable.deletingPathExtension().appendingPathExtension("framecursor.json")
        let contents = try Data(contentsOf: durable)
        let cursorContents = try Data(contentsOf: durableMetadata)
        try check(durable != movie && contents == gif && cursorContents == cursor && pending().count == 1,
                  "Reopened recovery did not retain both the GIF and pointer file")
        let savedCopy = folder.appendingPathComponent("Recording.gif")
        try gif.write(to: savedCopy)
        recovery.resolved(durable)
        try check(try Data(contentsOf: savedCopy) == gif && pending().isEmpty &&
                  !fm.fileExists(atPath: durable.path) && !fm.fileExists(atPath: durableMetadata.path),
                  "Resolving a capture removed or requeued an independently saved copy")
        let outside = base.appendingPathComponent("outside.gif")
        try gif.write(to: outside)
        preferences.set([outside.path], forKey: "pendingCaptureRecovery")
        try check(pending().isEmpty && recovery.preserve(outside) == nil, "An unrelated file was offered for recovery")
        recovery.resolved(outside)
        try check(try Data(contentsOf: outside) == gif, "Resolving an unrelated file changed it")

        // Recovery publishes the private pointer file and the movie as one History item.
        try fm.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let mp4 = sourceFolder.appendingPathComponent("Recording.mp4")
        try Data([1, 2, 3]).write(to: mp4)
        try cursor.write(to: metadata)
        guard let retained = recovery.preserve(mp4), recovery.hasClickData(retained) else {
            throw Failure(message: "Click data was unavailable to the recovery menu.")
        }
        let blocked = base.appendingPathComponent("BlockedHistory")
        try Data().write(to: blocked)
        let unavailable = CaptureLibrary(storageDirectory: blocked, defaults: preferences)
        do { _ = try await recovery.restoreMovie(retained, to: unavailable) }
        catch { /* An unwritable History must leave both files available for retry. */ }
        try check(recovery.hasClickData(retained) && pending().count == 1, "A failed History restore consumed the recording.")
        let clearTrash = base.appendingPathComponent("ClearHistoryTrash")
        try fm.createDirectory(at: clearTrash, withIntermediateDirectories: true)
        let history = CaptureLibrary(storageDirectory: base.appendingPathComponent("RestoredHistory"), defaults: preferences,
                                     moveToTrash: { item in
                                         try fm.moveItem(at: item, to: clearTrash.appendingPathComponent(item.lastPathComponent))
                                     })
        let restored = try await recovery.restoreMovie(retained, to: history)
        let restoredClicks = restored.deletingPathExtension().appendingPathExtension("framecursor.json")
        try check(try Data(contentsOf: restoredClicks) == cursor && pending().isEmpty, "Restoring to History lost click data.")
        try history.clearHistory()
        try check(history.entries.isEmpty && !fm.fileExists(atPath: restored.path), "Clear history did not move all captures to Trash.")
    }

    private static func checkProjectInputs(in base: URL, image: NSImage) throws {
        let url = base.appendingPathComponent("check.snapedit")
        let sheet = try EditorSheet(base: EditorRaster(nsImage: image))
        try ImageEditorController.writeProject(sheet, to: url)
        let good = try Data(contentsOf: url)
        var nextVersion = sheet
        nextVersion.version += 1
        for invalid in [Data(), Data(good.prefix(12)), try PropertyListEncoder().encode(nextVersion)] {
            try invalid.write(to: url)
            var rejected = false
            do { _ = try ImageEditorController.readProject(url) } catch { rejected = true }
            try check(rejected && (try Data(contentsOf: url)) == invalid, "Invalid project was accepted or changed on open")
        }
        try good.write(to: url)
        let reopened = try ImageEditorController.readProject(url)
        try check(reopened.size == sheet.size && reopened.version == sheet.version, "A valid editable project did not reopen")
    }

    private static func makeImage(text: String) throws -> NSImage {
        guard let canvas = CGContext(data: nil, width: 960, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure(message: "Could not create fixture") }
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 960, height: 240))
        let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 60), .foregroundColor: NSColor.black])
        canvas.textPosition = CGPoint(x: 30, y: 96)
        CTLineDraw(CTLineCreateWithAttributedString(line), canvas)
        guard let pixels = canvas.makeImage() else { throw Failure(message: "Missing fixture pixels") }
        return NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
    }

    private static func makeQR(_ value: String) throws -> NSImage {
        guard let code = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(value.utf8)])?.outputImage
        else { throw Failure(message: "Could not generate QR fixture") }
        let padded = code.extent.insetBy(dx: -4, dy: -4)
        let backing = CIImage(color: .white).cropped(to: padded)
        let scaled = code.composited(over: backing).transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let pixels = CIContext().createCGImage(scaled, from: scaled.extent) else { throw Failure(message: "Missing QR pixels") }
        return NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
    }
}
