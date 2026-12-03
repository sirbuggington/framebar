import Foundation
import Darwin

/// Private camera and screen inputs are folders to reveal in Finder. They
/// never become completed captures, thumbnails, or shareable History items.
@MainActor
final class CameraSourceRecovery {
    static let shared = CameraSourceRecovery()
    private let files = FileManager.default
    private let root: URL
    private let defaults: UserDefaults
    private let pendingKey = "pendingCameraSourceFolders"
    private let prefix = "FrameRecording-"

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Framebar/Camera Source Recovery", isDirectory: true),
         defaults: UserDefaults = .standard) {
        self.root = root
        self.defaults = defaults
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? files.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType == .typeDirectory
    }

    private func temporaryFolder(_ id: String) -> URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        let folder = files.temporaryDirectory.appendingPathComponent(prefix + id, isDirectory: true)
        return isDirectory(folder) ? folder : nil
    }

    var folders: [URL] {
        let pending = (defaults.stringArray(forKey: pendingKey) ?? []).compactMap(temporaryFolder)
        let durable = isDirectory(root.deletingLastPathComponent()) && isDirectory(root) ?
            (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] : []
        // Enumeration may resolve /var to /private/var. Keep the same folder
        // identity for the alert and the menu even on a host using that alias.
        let recovered = durable.compactMap { child -> URL? in
            guard UUID(uuidString: child.lastPathComponent) != nil, isDirectory(child) else { return nil }
            return root.appendingPathComponent(child.lastPathComponent, isDirectory: true)
        }
        return (pending + recovered).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @discardableResult
    func retain(_ folder: URL, writersClosed: Bool, keepInPlace: Bool = false) -> URL {
        let name = folder.lastPathComponent
        guard folder.isFileURL, name.hasPrefix(prefix),
              folder.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL ==
                files.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL else { return folder }
        let id = String(name.dropFirst(prefix.count))
        guard temporaryFolder(id) != nil else { return folder }
        var pending = (defaults.stringArray(forKey: pendingKey) ?? []).filter { temporaryFolder($0) != nil }
        if !pending.contains(id) { pending.append(id) }
        defaults.set(pending, forKey: pendingKey)
        guard writersClosed, !keepInPlace else { return folder }

        do {
            let parent = root.deletingLastPathComponent()
            if !files.fileExists(atPath: parent.path) {
                try files.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            guard isDirectory(parent) else { return folder }
            if !isDirectory(root) {
                try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            guard isDirectory(root) else { return folder }
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            var directory = root
            var privacy = URLResourceValues()
            privacy.isExcludedFromBackup = true
            try directory.setResourceValues(privacy)
        } catch { return folder }

        let destination = root.appendingPathComponent(id, isDirectory: true)
        // renamex_np never falls back to copying a large recording across volumes
        // and refuses to replace an existing recovery folder.
        guard renamex_np(folder.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { return folder }
        defaults.set(pending.filter { $0 != id }, forKey: pendingKey)
        return destination
    }
}
