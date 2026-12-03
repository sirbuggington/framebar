import AppKit

struct EditorFramePreset: Codable {
    private static let maxFileBytes = 64 * 1024 * 1024
    private struct SizeLimit: LocalizedError {
        var errorDescription: String? { "Frame presets can contain up to 64 MB. Choose a smaller background photo." }
    }

    var backdrop: EditorBackdrop
    var padding: Int
    var aspect: EditorAspect
    var alignment: EditorAlignment
    var photo: EditorRaster?

    init(sheet: EditorSheet) {
        backdrop = sheet.backdrop
        padding = sheet.padding
        aspect = sheet.frameAspect ?? .fit
        alignment = sheet.frameAlignment ?? .center
        photo = sheet.backdrop == .photo ? sheet.backgroundImage : nil
    }

    func apply(to sheet: inout EditorSheet) throws {
        guard (0...512).contains(padding), backdrop != .photo || photo != nil else { throw EditorFailure.badProject }
        sheet.backdrop = backdrop
        sheet.padding = padding
        sheet.frameAspect = aspect
        sheet.frameAlignment = alignment
        sheet.backgroundImage = photo
        guard EditorSheet.validSize(sheet.outputSize) else { throw EditorFailure.tooLarge }
    }

    static var folder: URL { URL.applicationSupportDirectory.appending(path: "Framebar/Frame Presets", directoryHint: .isDirectory) }
    static func files(in folder: URL = EditorFramePreset.folder) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files.filter { $0.pathExtension == "framepreset" }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    static func load(from url: URL) throws -> Self {
        let data: Data
        do { data = try FramebarImageInput.fileData(at: url, limit: maxFileBytes, tooLarge: .fileTooLarge) }
        catch EditorFailure.fileTooLarge { throw SizeLimit() }
        return try PropertyListDecoder().decode(Self.self, from: data)
    }
    func save(to url: URL) throws {
        let store = FileManager.default
        try store.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(self)
        guard data.count <= Self.maxFileBytes else { throw SizeLimit() }
        try data.write(to: url, options: .atomic)
    }
}
