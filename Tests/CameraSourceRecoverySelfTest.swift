import Foundation

@MainActor
enum CameraSourceRecoverySelfTest {
    static func run() throws {
        let files = FileManager.default
        let test = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: test, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: test) }
        let suite = "CameraSourceRecoveryTest-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = test.appendingPathComponent("Private Camera Sources", isDirectory: true)
        let sources = CameraSourceRecovery(root: root, defaults: defaults)
        func reopened() -> [URL] { CameraSourceRecovery(root: root, defaults: defaults).folders }

        let session = files.temporaryDirectory.appendingPathComponent("FrameRecording-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: session, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: session) }
        let screen = session.appendingPathComponent("Recording.mp4")
        let camera = session.appendingPathComponent("Camera.mov")
        try Data([1, 2, 3]).write(to: screen)
        try Data([4, 5, 6]).write(to: camera)
        let inode = try files.attributesOfItem(atPath: camera.path)[.systemFileNumber] as? NSNumber
        let waiting = sources.retain(session, writersClosed: false)
        guard waiting == session, reopened() == [session], !files.fileExists(atPath: root.path) else {
            throw RecordingFailure("An unconfirmed camera writer was moved or forgotten across launch.")
        }
        guard sources.retain(session, writersClosed: true, keepInPlace: true) == session,
              try Data(contentsOf: screen) == Data([1, 2, 3]) else {
            throw RecordingFailure("Raw source recovery broke the original path of a pending completed export.")
        }
        try Data([9]).write(to: root)
        guard sources.retain(session, writersClosed: true) == session, reopened() == [session] else {
            throw RecordingFailure("A failed recovery move lost the original camera folder.")
        }
        try files.removeItem(at: root)
        let moved = sources.retain(session, writersClosed: true)
        let storedCamera = moved.appendingPathComponent("Camera.mov")
        guard moved != session, !files.fileExists(atPath: session.path), reopened() == [moved],
              try Data(contentsOf: moved.appendingPathComponent("Recording.mp4")) == Data([1, 2, 3]),
              try Data(contentsOf: storedCamera) == Data([4, 5, 6]), let inode,
              try files.attributesOfItem(atPath: storedCamera.path)[.systemFileNumber] as? NSNumber == inode else {
            throw RecordingFailure("A closed camera session did not move intact into private durable recovery.")
        }
        let completed = CaptureRecovery(root: test.appendingPathComponent("Completed"), defaults: defaults)
        let history = CaptureLibrary(storageDirectory: test.appendingPathComponent("History"), defaults: defaults)
        guard completed.files.isEmpty, history.entries.isEmpty else {
            throw RecordingFailure("Private camera sources appeared as a finished capture.")
        }
        try files.removeItem(at: moved)
        let screenOnly = files.temporaryDirectory.appendingPathComponent("FrameRecording-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: screenOnly, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: screenOnly) }
        let rawScreen = screenOnly.appendingPathComponent("Recording.mp4")
        try Data([7, 8, 9]).write(to: rawScreen)
        let rawInode = try files.attributesOfItem(atPath: rawScreen.path)[.systemFileNumber] as? NSNumber
        let openScreen = sources.retain(screenOnly, writersClosed: false)
        let openScreenAgain = sources.retain(screenOnly, writersClosed: false)
        guard openScreen == screenOnly, openScreenAgain == screenOnly, reopened() == [screenOnly] else {
            throw RecordingFailure("An open screen-only recording was moved, duplicated, or forgotten across launch.")
        }
        let movedScreen = sources.retain(screenOnly, writersClosed: true)
        let storedScreen = movedScreen.appendingPathComponent("Recording.mp4")
        guard movedScreen != screenOnly, !files.fileExists(atPath: screenOnly.path), reopened() == [movedScreen],
              try Data(contentsOf: storedScreen) == Data([7, 8, 9]), let rawInode,
              try files.attributesOfItem(atPath: storedScreen.path)[.systemFileNumber] as? NSNumber == rawInode,
              completed.files.isEmpty, history.entries.isEmpty else {
            throw RecordingFailure("A closed screen-only recording did not move intact into durable recovery.")
        }
        try files.removeItem(at: movedScreen)
        let link = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createSymbolicLink(at: link, withDestinationURL: test)
        guard reopened().isEmpty else {
            throw RecordingFailure("A removed camera folder or a symbolic link was offered for recovery.")
        }
    }
}
