import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// These are completed exports that still need a permanent home. An intact movie
/// remains retryable even when Application Support is temporarily unwritable.
@MainActor
final class CaptureRecovery {
    private let fm = FileManager.default
    private let key = "pendingCaptureRecovery"
    private let root: URL
    private let defaults: UserDefaults

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Framebar/Recovery", isDirectory: true),
         defaults: UserDefaults = .standard) {
        self.root = root
        self.defaults = defaults
    }

    private static let mediaTypes = ["png", "mp4", "gif", "mov", "m4v"]
    private let recordName = ".framebar-recovery"

    private static func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    private static func path(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    var files: [URL] {
        let recorded = (defaults.stringArray(forKey: key) ?? []).map { URL(fileURLWithPath: $0) }
        var candidates = recorded
        if Self.type(of: root) == .typeDirectory {
            let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            for folder in folders where isDurableFolder(folder) {
                let children = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
                let record = folder.appendingPathComponent(recordName)
                if let attributes = try? fm.attributesOfItem(atPath: record.path) {
                    guard attributes[.type] as? FileAttributeType == .typeRegular,
                          let bytes = attributes[.size] as? NSNumber, bytes.intValue <= 255,
                          let name = try? String(contentsOf: record, encoding: .utf8) else { continue }
                    candidates += children.filter { $0.lastPathComponent == name }
                    continue
                }
                candidates += children.filter { item in
                    // Include filenames produced by earlier releases if a quit interrupted preference storage.
                    let stem = item.deletingPathExtension().lastPathComponent
                    return ["Recovered Screenshot", "Recovered Recording", "Recording", "With Camera"].contains(stem) || stem.hasSuffix(" Edited")
                }
            }
        }
        let verified = candidates.filter(isOwnedMedia).map { URL(fileURLWithPath: Self.path($0)) }
        return Array(Set(verified)).sorted { $0.path < $1.path }
    }

    static func isOwnedMovieFolder(_ folder: URL) -> Bool {
        let hasOwnedName = ["FrameRecording-", "FramebarVideoExport-"].contains { prefix in
            folder.lastPathComponent.hasPrefix(prefix) && UUID(uuidString: String(folder.lastPathComponent.dropFirst(prefix.count))) != nil
        }
        return folder.isFileURL && hasOwnedName && path(folder.deletingLastPathComponent()) == path(FileManager.default.temporaryDirectory)
            && type(of: folder) == .typeDirectory
    }

    private func isDurableFolder(_ folder: URL) -> Bool {
        UUID(uuidString: folder.lastPathComponent) != nil && Self.path(folder.deletingLastPathComponent()) == Self.path(root)
            && Self.type(of: root) == .typeDirectory && Self.type(of: folder) == .typeDirectory
    }

    private func isOwnedMedia(_ url: URL) -> Bool {
        guard url.isFileURL, Self.mediaTypes.contains(url.pathExtension.lowercased()) else { return false }
        let folder = url.deletingLastPathComponent()
        return (isDurableFolder(folder) || Self.isOwnedMovieFolder(folder)) && Self.type(of: url) == .typeRegular
    }

    private func stagedFile(named name: String, write: (URL) throws -> Void) throws -> URL {
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.type(of: root) == .typeDirectory else { throw CocoaError(.fileWriteInvalidFileName) }
        let id = UUID().uuidString
        let staging = root.appendingPathComponent(".partial-" + id, isDirectory: true)
        let destination = root.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if fm.fileExists(atPath: staging.path) { try? fm.removeItem(at: staging) } }
        try write(staging.appendingPathComponent(name))
        try Data(name.utf8).write(to: staging.appendingPathComponent(recordName), options: .withoutOverwriting)
        try fm.moveItem(at: staging, to: destination)
        return destination.appendingPathComponent(name)
    }

    private func sidecar(_ media: URL) -> URL {
        media.deletingPathExtension().appendingPathExtension("framecursor.json")
    }

    func hasClickData(_ media: URL) -> Bool {
        isOwnedMedia(media) && media.pathExtension.lowercased() == "mp4" && Self.type(of: sidecar(media)) == .typeRegular
    }

    func restoreMovie(_ media: URL, to library: CaptureLibrary, progress: MovieProgress = .silent) async throws -> URL {
        guard files.contains(where: { Self.path($0) == Self.path(media) }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let restored = try await library.store(movieAt: media, progress: progress)
        resolved(media)
        return restored
    }

    func preserve(_ movie: URL) -> URL? {
        guard Self.isOwnedMovieFolder(movie.deletingLastPathComponent()), isOwnedMedia(movie) else { return nil }
        // Remember the complete source before copying. Even a failed or interrupted copy remains retryable.
        var paths = defaults.stringArray(forKey: key) ?? []
        if !paths.contains(movie.path) { paths.append(movie.path) }
        defaults.set(paths, forKey: key)
        do {
            let result = try stagedFile(named: "Recovered Recording." + movie.pathExtension.lowercased()) { output in
                try fm.copyItem(at: movie, to: output)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                let companion = sidecar(movie)
                let attributes: [FileAttributeKey: Any]
                do {
                    attributes = try fm.attributesOfItem(atPath: companion.path)
                } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                    [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                    return
                }
                guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadInvalidFileName) }
                let copied = sidecar(output)
                try fm.copyItem(at: companion, to: copied)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copied.path)
            }
            removeOwnedMovieFolder(movie)
            defaults.set(paths.filter { $0 != movie.path } + [result.path], forKey: key)
            return result
        } catch {
            return isOwnedMedia(movie) ? movie : nil
        }
    }

    func preserve(_ image: NSImage) throws -> URL {
        try stagedFile(named: "Recovered Screenshot.png") { output in
            try Self.write(image: image, to: output)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
        }
    }

    static func write(image: NSImage, to url: URL) throws {
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw CocoaError(.fileWriteUnknown) }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, pixels, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        try (buffer as Data).write(to: url, options: .atomic)
    }

    private func removeMedia(_ media: URL) throws {
        guard isOwnedMedia(media) else { throw CocoaError(.fileReadInvalidFileName) }
        try fm.removeItem(at: media)
        let companion = sidecar(media)
        if Self.type(of: companion) == .typeRegular { try fm.removeItem(at: companion) }
        let folder = media.deletingLastPathComponent()
        if isDurableFolder(folder), let names = try? fm.contentsOfDirectory(atPath: folder.path) {
            let record = folder.appendingPathComponent(recordName)
            if names == [recordName], Self.type(of: record) == .typeRegular {
                try fm.removeItem(at: record)
            } else if !names.isEmpty, !names.contains(recordName) {
                // A legacy folder may now contain a copy the user saved beside the recovered capture.
                try? Data(media.lastPathComponent.utf8).write(to: record, options: .withoutOverwriting)
            }
        }
        // rmdir is atomic and leaves every independently saved file in place.
        _ = Darwin.rmdir(folder.path)
    }

    func removeOwnedMovieFolder(_ movie: URL) {
        guard Self.isOwnedMovieFolder(movie.deletingLastPathComponent()) else { return }
        try? removeMedia(movie)
    }

    func resolved(_ url: URL) {
        guard isOwnedMedia(url), files.contains(where: { Self.path($0) == Self.path(url) }),
              (try? removeMedia(url)) != nil else { return }
        let remaining = (defaults.stringArray(forKey: key) ?? []).filter { Self.path(URL(fileURLWithPath: $0)) != Self.path(url) }
        defaults.set(remaining, forKey: key)
    }
}
