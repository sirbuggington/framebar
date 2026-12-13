import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum LibraryFormat: String, CaseIterable {
    case screenshot = "Screenshot"
    case gif = "GIF"
    case video = "Recording"

    init?(file: URL) {
        switch file.pathExtension.lowercased() {
        case "png": self = .screenshot
        case "gif": self = .gif
        case "mov", "mp4", "m4v": self = .video
        default: return nil
        }
    }

    var searchTerms: String {
        switch self {
        case .screenshot: return "image photo screenshot PNG"
        case .gif: return "animation animated GIF"
        case .video: return "video movie recording"
        }
    }
}

struct LibraryEntry: Identifiable {
    let url: URL
    let format: LibraryFormat
    let date: Date
    let bytes: Int64
    let savedAt: Date
    let modifiedAt: Date

    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }

    func matches(_ query: String) -> Bool {
        let calendar = Calendar.current
        let relative = calendar.isDateInToday(date) ? "today" : calendar.isDateInYesterday(date) ? "yesterday" : ""
        let searchable = [url.lastPathComponent, format.searchTerms, relative,
                          date.formatted(date: .complete, time: .standard),
                          date.formatted(date: .abbreviated, time: .omitted),
                          date.formatted(date: .numeric, time: .omitted)].joined(separator: " ")
        return query.split(whereSeparator: { $0.isWhitespace })
            .allSatisfy { searchable.localizedStandardContains(String($0)) }
    }
}

private enum LibraryFailure: LocalizedError {
    case invalidFolder, unsupportedFormat, invalidImage, failedEncoding, missingFile, unexpectedContents

    var errorDescription: String? {
        switch self {
        case .invalidFolder: return "Framebar couldn’t open its private capture folder."
        case .unsupportedFormat: return "Framebar can store MOV, MP4, M4V and GIF recordings."
        case .invalidImage: return "This image could not be read."
        case .failedEncoding: return "The screenshot could not be saved as a PNG."
        case .missingFile: return "This capture is no longer in its original location."
        case .unexpectedContents: return "This capture folder contains other files. Review it in Finder before moving it to the Trash."
        }
    }
}

@MainActor
final class CaptureLibrary: ObservableObject {
    @Published private(set) var entries: [LibraryEntry] = []
    @Published private(set) var issue: String?
    private let storageDirectory: URL
    private let defaults: UserDefaults
    private let now: () -> Date
    private let moveToTrash: (URL) throws -> Void
    private let files = FileManager.default
    private var historyWindow: NSWindow?
    private var capturesDirectory: URL { storageDirectory.appendingPathComponent("Captures", isDirectory: true) }
    private let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .creationDateKey,
                                             .contentModificationDateKey, .fileSizeKey]

    convenience init() {
        self.init(storageDirectory: URL.applicationSupportDirectory.appendingPathComponent("Framebar", isDirectory: true))
    }

    init(storageDirectory: URL, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         moveToTrash: @escaping (URL) throws -> Void = { url in
             try FileManager.default.trashItem(at: url, resultingItemURL: nil)
         }) {
        self.storageDirectory = storageDirectory
        self.defaults = defaults
        self.now = now
        self.moveToTrash = moveToTrash
        prune()
    }

    var latest: URL? { entries.first(where: { files.fileExists(atPath: $0.url.path) })?.url }
    var isHistoryVisible: Bool { historyWindow?.isVisible == true }

    @discardableResult
    func store(image: NSImage) throws -> URL {
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw LibraryFailure.invalidImage
        }
        return try save(format: .screenshot, fileExtension: "png") { temporary in
            guard let output = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw LibraryFailure.failedEncoding
            }
            CGImageDestinationAddImage(output, pixels, nil)
            guard CGImageDestinationFinalize(output) else { throw LibraryFailure.failedEncoding }
        }
    }

    @discardableResult
    func store(movieAt source: URL, progress: MovieProgress = .silent) async throws -> URL {
        guard source.isFileURL, let format = LibraryFormat(file: source), format != .screenshot else {
            throw LibraryFailure.unsupportedFormat
        }
        let resource = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard resource.isRegularFile == true, resource.isSymbolicLink != true, (resource.fileSize ?? 0) > 0 else {
            throw LibraryFailure.missingFile
        }
        let save = try stage(format: format, fileExtension: source.pathExtension.lowercased())
        // Quit can end the process before the suspended copy returns to defer.
        let termination = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                 object: nil, queue: .main) { _ in
            try? FileManager.default.removeItem(at: save.staging)
        }
        defer {
            NotificationCenter.default.removeObserver(termination)
            try? files.removeItem(at: save.staging)
        }
        try await Self.copyMovie(source, to: save.temporary, size: resource.fileSize ?? 0, progress: progress)
        try Task.checkCancellation()
        progress.waiting("Finishing save")
        let metadata = source.deletingPathExtension().appendingPathExtension("framecursor.json")
        let destination = save.temporary.deletingPathExtension().appendingPathExtension("framecursor.json")
        let attributes: [FileAttributeKey: Any]?
        do {
            attributes = try files.attributesOfItem(atPath: metadata.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            attributes = nil
        }
        if let attributes {
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw LibraryFailure.invalidFolder }
            try files.copyItem(at: metadata, to: destination)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
        return try publish(save)
    }

    /// APFS can clone private media instantly. On another filesystem copy in
    /// bounded chunks on the background executor and report the bytes written.
    private nonisolated static func copyMovie(_ source: URL, to destination: URL, size: Int,
                                              progress: MovieProgress) async throws {
        try Task.checkCancellation()
        await progress.report(0)
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            await progress.report(1)
            return
        }
        try await copyMovieBytes(source, to: destination, size: size, progress: progress)
    }

    nonisolated static func copyMovieBytes(_ source: URL, to destination: URL, size: Int,
                                           progress: MovieProgress) async throws {
        let sourceFD = open(source.path, O_RDONLY | O_NOFOLLOW)
        guard sourceFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
        defer { try? input.close() }
        let fd = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var written = 0
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
            let previous = written
            written += chunk.count
            await progress.advanced(from: previous, to: written, total: size)
        }
        try output.close()
        guard written == size else { throw LibraryFailure.missingFile }
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0
        else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private struct PendingSave {
        let staging: URL
        let folder: URL
        let name: String
        let date: Date
        var temporary: URL { staging.appendingPathComponent(name) }
    }

    private func save(format: LibraryFormat, fileExtension: String, write: (URL) throws -> Void) throws -> URL {
        let save = try stage(format: format, fileExtension: fileExtension)
        defer { try? files.removeItem(at: save.staging) }
        try write(save.temporary)
        return try publish(save)
    }

    private func stage(format: LibraryFormat, fileExtension: String) throws -> PendingSave {
        try prepareDirectory()
        let date = now()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let id = UUID().uuidString
        let stem = "\(format.rawValue) \(formatter.string(from: date))"
        let name = stem + "." + fileExtension
        let folder = capturesDirectory.appendingPathComponent(stem + " · " + id, isDirectory: true)
        let staging = capturesDirectory.appendingPathComponent(".partial-" + id, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return PendingSave(staging: staging, folder: folder, name: name, date: date)
    }

    private func publish(_ save: PendingSave) throws -> URL {
        try files.setAttributes([.posixPermissions: 0o600, .creationDate: save.date, .modificationDate: save.date],
                                ofItemAtPath: save.temporary.path)
        // Publish the media and its optional pointer metadata together in one rename.
        try files.moveItem(at: save.staging, to: save.folder)
        prune()
        return save.folder.appendingPathComponent(save.name, isDirectory: false)
    }

    private func prepareDirectory() throws {
        // Sandbox Application Support itself may not exist on a fresh install.
        try files.createDirectory(at: storageDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
        for directory in [storageDirectory, capturesDirectory] {
            if !files.fileExists(atPath: directory.path) {
                try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                          attributes: [.posixPermissions: 0o700])
            }
            let status = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard status.isDirectory == true, status.isSymbolicLink != true else { throw LibraryFailure.invalidFolder }
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }

    private func scan() throws -> [LibraryEntry] {
        try prepareDirectory()
        let folderKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        let folders = try files.contentsOfDirectory(at: capturesDirectory, includingPropertiesForKeys: Array(folderKeys),
                                                    options: [.skipsHiddenFiles])
        var result: [LibraryEntry] = []
        for folder in folders {
            let stem = folder.lastPathComponent
            guard let separator = stem.range(of: " · ", options: .backwards),
                  UUID(uuidString: String(stem[separator.upperBound...])) != nil else { continue }
            let folderValues = try folder.resourceValues(forKeys: folderKeys)
            guard folderValues.isDirectory == true, folderValues.isSymbolicLink != true else { continue }
            let children = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles])
            let title = String(stem[..<separator.lowerBound])
            guard let url = children.first(where: { $0.deletingPathExtension().lastPathComponent == title && LibraryFormat(file: $0) != nil })
            else { continue }
            guard let format = LibraryFormat(file: url) else { continue }
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                continue
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let date = values.creationDate ?? values.contentModificationDate else { continue }
            // Enumeration can resolve aliases such as /var to /private/var. Keep the same URL identity used by save.
            let media = capturesDirectory.appendingPathComponent(stem, isDirectory: true)
                .appendingPathComponent(url.lastPathComponent, isDirectory: false)
            result.append(LibraryEntry(url: media, format: format, date: date, bytes: Int64(values.fileSize ?? 0),
                                       savedAt: folderValues.creationDate ?? date, modifiedAt: values.contentModificationDate ?? date))
        }
        return result.sorted { lhs, rhs in
            lhs.date == rhs.date ? lhs.savedAt > rhs.savedAt : lhs.date > rhs.date
        }
    }

    func prune() {
        do {
            var current = try scan()
            let days = (defaults.object(forKey: "historyDays") as? NSNumber)?.intValue ?? 30
            var failures: [String] = []
            if days > 0, let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now()) {
                var removed = Set<URL>()
                for entry in current where entry.date < cutoff {
                    do {
                        try trashFolder(for: entry)
                        removed.insert(entry.url)
                    } catch {
                        failures.append("Couldn’t move \(entry.url.lastPathComponent) to the Trash. \(error.localizedDescription)")
                    }
                }
                current.removeAll { removed.contains($0.url) }
            }
            entries = current
            issue = failures.first.map { message in
                guard failures.count > 1 else { return message }
                return message + " \(failures.count) captures remain in history."
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    func trash(_ entry: LibraryEntry) throws {
        // Revalidate the directory and membership before acting on an old window selection.
        guard try scan().contains(where: { $0.url == entry.url }) else { throw LibraryFailure.missingFile }
        try trashFolder(for: entry)
        entries.removeAll { $0.url == entry.url }
    }

    func clearHistory() throws {
        var current = try scan()
        var removed = Set<URL>()
        var failures: [String] = []
        for entry in current {
            do {
                try trashFolder(for: entry)
                removed.insert(entry.url)
            } catch {
                failures.append("Couldn’t move \(entry.url.lastPathComponent) to the Trash. \(error.localizedDescription)")
            }
        }
        current.removeAll { removed.contains($0.url) }
        entries = current
        issue = failures.first.map { message in
            guard failures.count > 1 else { return message }
            return message + " \(failures.count) captures remain in history."
        }
        if let firstFailure = failures.first {
            throw NSError(domain: "FramebarLibrary", code: 1, userInfo: [NSLocalizedDescriptionKey: issue ?? firstFailure])
        }
    }

    private func trashFolder(for entry: LibraryEntry) throws {
        let folder = entry.url.deletingLastPathComponent()
        let metadata = entry.url.deletingPathExtension().appendingPathExtension("framecursor.json")
        let allowed = Set([entry.url.lastPathComponent, metadata.lastPathComponent, ".DS_Store"])
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let children = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(resourceKeys))
        let names = Set(children.map(\.lastPathComponent))
        guard names.contains(entry.url.lastPathComponent), names.isSubset(of: allowed) else {
            throw LibraryFailure.unexpectedContents
        }
        for child in children {
            let values = try child.resourceValues(forKeys: resourceKeys)
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LibraryFailure.unexpectedContents }
        }
        // A single Trash operation preserves both files on failure and keeps them together for restoration.
        try moveToTrash(folder)
    }

    func showHistory(onOpen: @escaping (URL) -> Void, onShare: @escaping (URL, SharingFileVersion?) -> Void,
                     onPin: @escaping (URL) -> Void, onPreview: @escaping (URL) -> Void) {
        prune()
        let content = LibraryHistoryView(library: self, onOpen: onOpen, onShare: onShare, onPin: onPin, onPreview: onPreview)
        let window: NSWindow
        if let existing = historyWindow {
            window = existing
            if let host = existing.contentViewController as? NSHostingController<LibraryHistoryView> {
                host.rootView = content
            }
        } else {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
            window.title = "Capture History"
            window.contentViewController = NSHostingController(rootView: content)
            window.setContentSize(NSSize(width: 780, height: 540))
            window.contentMinSize = NSSize(width: 590, height: 330)
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("FramebarCaptureHistory")
            if !window.setFrameUsingName("FramebarCaptureHistory") { window.center() }
            historyWindow = window
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
