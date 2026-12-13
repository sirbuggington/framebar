import AppKit
import AVFoundation
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct LibraryHistoryView: View {
    @ObservedObject var library: CaptureLibrary
    let onOpen: (URL) -> Void
    let onShare: (URL, SharingFileVersion?) -> Void
    let onPin: (URL) -> Void
    let onPreview: (URL) -> Void
    @State private var search = ""
    @State private var filter: LibraryFormat?
    @State private var selectedForTrash: LibraryEntry?
    @State private var confirmingClearHistory = false
    @State private var actionError: String?
    @FocusState private var searchIsFocused: Bool

    private var matches: [LibraryEntry] {
        library.entries.filter { entry in
            (filter == nil || filter == entry.format) && (search.isEmpty || entry.matches(search))
        }
    }

    private func refresh() {
        actionError = nil
        library.prune()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search by name, date or type", text: $search)
                        .textFieldStyle(.plain)
                        .focused($searchIsFocused)
                        .accessibilityLabel("Search captures")
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 9).frame(height: 29)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                Picker("Capture type", selection: $filter) {
                    Text("All").tag(nil as LibraryFormat?)
                    Text("Images").tag(LibraryFormat.screenshot as LibraryFormat?)
                    Text("GIFs").tag(LibraryFormat.gif as LibraryFormat?)
                    Text("Videos").tag(LibraryFormat.video as LibraryFormat?)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                    .keyboardShortcut("r").accessibilityLabel("Refresh history").help("Refresh history (⌘R)")
                Button("Clear History") { confirmingClearHistory = true }
                    .disabled(library.entries.isEmpty)
                    .help("Move all captures in history to the Trash")
            }
            .padding(.horizontal, 19).padding(.vertical, 13)
            Divider()

            if let message = actionError ?? library.issue {
                HStack {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(message).font(.callout)
                    Spacer()
                }
                .padding(.horizontal, 20).padding(.vertical, 9)
                Divider()
            }
            let shown = matches
            if shown.isEmpty {
                if library.entries.isEmpty && library.issue == nil {
                    ContentUnavailableView("No captures yet", systemImage: "photo.stack",
                                           description: Text("Take a screenshot or record your screen from the Framebar menu."))
                } else if library.entries.isEmpty {
                    ContentUnavailableView("History unavailable", systemImage: "folder.badge.questionmark",
                                           description: Text("Refresh to try opening your captures again."))
                } else {
                    ContentUnavailableView {
                        Label("No matching captures", systemImage: "magnifyingglass")
                    } description: {
                        Text("Try another name, date or file type.")
                    } actions: {
                        Button("Clear filters") { search = ""; filter = nil }
                    }
                }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 212), spacing: 14)], spacing: 14) {
                        ForEach(shown) { entry in
                            LibraryTile(entry: entry, open: { onOpen(entry.url) }, share: { onShare(entry.url, $0) },
                                        pin: { onPin(entry.url) }, preview: { onPreview(entry.url) },
                                        trash: { selectedForTrash = entry })
                        }
                    }
                    .padding(18)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .background {
            Button("Find") { searchIsFocused = true }.keyboardShortcut("f").hidden()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if library.isHistoryVisible { refresh() }
        }
        .alert("Move this capture to the Trash?", isPresented: Binding(
            get: { selectedForTrash != nil },
            set: { if !$0 { selectedForTrash = nil } }
        ), presenting: selectedForTrash) { entry in
            Button("Move to Trash", role: .destructive) {
                do { try library.trash(entry); actionError = nil }
                catch { actionError = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(entry.title)
        }
        .alert("Clear capture history?", isPresented: $confirmingClearHistory) {
            Button("Clear History", role: .destructive) {
                do {
                    try library.clearHistory()
                    actionError = nil
                    search = ""
                    filter = nil
                } catch {
                    actionError = error.localizedDescription
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let count = library.entries.count
            Text(count == 1
                 ? "1 capture will be moved to the Trash."
                 : "All \(count) captures will be moved to the Trash.")
        }
    }
}

private struct LibraryTile: View {
    let entry: LibraryEntry
    let open: () -> Void
    let share: (SharingFileVersion?) -> Void
    @State private var version: SharingFileVersion?
    let pin: () -> Void
    let preview: () -> Void
    let trash: () -> Void
    @State private var thumbnail: CGImage?
    @Environment(\.displayScale) private var displayScale

    private var symbol: String {
        switch entry.format {
        case .screenshot: return "photo"
        case .gif: return "photo.on.rectangle.angled"
        case .video: return "film"
        }
    }
    private var name: String {
        entry.format.rawValue + " at " + entry.date.formatted(date: .omitted, time: .standard)
    }
    private var detail: String {
        let day = entry.date.formatted(date: .abbreviated, time: .omitted)
        let size = ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)
        return day + " · " + size
    }

    @ViewBuilder private var actions: some View {
        Button("Open", action: open)
        Button("Show Preview", action: preview)
        if entry.format == .screenshot { Button("Pin", action: pin) }
        Button("Upload to Filebin & Copy Public Link") { share(version) }
            .disabled(version == nil)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
        Divider()
        Button("Move to Trash…", role: .destructive, action: trash)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                ZStack {
                    Rectangle().fill(Color(nsColor: .underPageBackgroundColor))
                    if let thumbnail {
                        Image(decorative: thumbnail, scale: displayScale)
                            .resizable().scaledToFit()
                    } else {
                        Image(systemName: symbol).font(.largeTitle).foregroundStyle(.tertiary)
                    }
                }
                .frame(height: 128).frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open " + name).help("Open or drag " + entry.title)
            .onDrag {
                let url = entry.url
                let provider = NSItemProvider(object: url as NSURL)
                if let type = UTType(filenameExtension: url.pathExtension) {
                    provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { complete in
                        complete(url, false, nil)
                        return nil
                    }
                }
                provider.suggestedName = url.lastPathComponent
                return provider
            }
            Divider()
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.headline).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 2)
                Menu { actions } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 25, height: 28)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Actions for " + name)
            }
            .padding(10)
        }
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary))
        .contextMenu { actions }
        .task(id: entry.modifiedAt) {
            let selected = SharingFileVersion.read(entry.url)
            version = selected
            thumbnail = nil
            let image = await loadThumbnail()
            if !Task.isCancelled, selected == SharingFileVersion.read(entry.url) { thumbnail = image }
        }
    }

    private func loadThumbnail() async -> CGImage? {
        guard entry.url.isFileURL else { return nil }
        let size = CGSize(width: 350, height: 168)
        let imageType: UTType
        switch entry.format {
        case .video:
            guard let asset = try? LocalMovieAsset.open(entry.url) else { return nil }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: size.width * displayScale, height: size.height * displayScale)
            return try? await generator.image(at: .zero).image
        case .screenshot: imageType = .png
        case .gif: imageType = .gif
        }
        let request = QLThumbnailGenerator.Request(fileAt: entry.url, size: size, scale: displayScale,
                                                  representationTypes: .thumbnail)
        request.contentType = imageType
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
    }
}
