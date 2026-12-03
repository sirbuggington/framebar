import AppKit
import AVFoundation
import ImageIO
import SwiftUI

@MainActor
final class LinkSharingController: ObservableObject {
    @Published fileprivate var rows: [FilebinReceipt] = []
    @Published fileprivate var status = ""
    @Published fileprivate var working = false
    @Published fileprivate var canCancel = false
    @Published fileprivate var awaitingApproval = false
    @Published fileprivate var busyNotice: String?
    @Published fileprivate var uploadingID: String?
    private var transfer: Task<Void, Never>?
    private let history = FilebinHistory()
    private let service = FilebinService()
    private var window: NSWindow?
    private var quitting = false

    static func cleanUpStaleCaptures() { FilebinStaging.shared.cleanUpStaleFiles() }

    func confirmQuit() -> Bool {
        guard working else { return true }
        let alert = NSAlert()
        alert.messageText = "Quit while sharing is in progress?"
        alert.informativeText = "Quitting cancels the current operation. If the upload reached Filebin, you can remove it from Shared Links after reopening Framebar."
        alert.addButton(withTitle: "Keep Framebar Open")
        alert.addButton(withTitle: "Cancel and Quit")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        canCancel = false
        transfer?.cancel()
        return true
    }

    func willTerminate() {
        quitting = true
        transfer?.cancel()
        service.stop()
        FilebinStaging.shared.stopAndDiscardOwnFiles()
    }

    func showLinks() {
        do { rows = try history.read() }
        catch { status = LinkSharingError.receipt.localizedDescription }
        if window == nil {
            let content = NSHostingController(rootView: SharedLinksView(controller: self))
            let manager = NSWindow(contentViewController: content)
            manager.title = "Shared Links"
            manager.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            manager.setContentSize(NSSize(width: 540, height: 390))
            manager.contentMinSize = NSSize(width: 430, height: 270)
            manager.isReleasedWhenClosed = false
            manager.center()
            window = manager
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func share(_ url: URL) {
        showLinks()
        let name = url.lastPathComponent.components(separatedBy: .controlCharacters).joined()
        guard !working else {
            busyNotice = "“" + name + "” wasn’t queued because sharing was busy. Choose Share again after the current operation finishes."
            return
        }
        busyNotice = nil
        working = true
        canCancel = true
        status = "Preparing a preview…"
        transfer = Task {
            defer { finishOperation() }
            do {
                let snapshot = try await Self.prepare(url)
                defer { snapshot.discard() }
                let preview = await Self.thumbnail(snapshot.file)
                try Task.checkCancellation()
                canCancel = false
                awaitingApproval = true
                status = "Waiting for your approval to upload."
                let approved = confirm(name: name, snapshot: snapshot, thumbnail: preview)
                awaitingApproval = false
                guard approved else {
                    status = "Upload canceled."
                    return
                }
                canCancel = true
                try Task.checkCancellation()
                let receipt = try FilebinReceipt(localName: name, fileExtension: snapshot.file.pathExtension)
                // Persist recovery details before any bytes can leave the Mac.
                try changeHistory { $0.insert(receipt, at: 0) }
                uploadingID = receipt.id
                status = "Uploading to Filebin…"
                do {
                    let expiry = try await service.publish(file: snapshot.file, bytes: snapshot.bytes,
                                                           sha256: snapshot.sha256, receipt: receipt)
                    try Task.checkCancellation()
                    var shared = receipt
                    shared.expiry = expiry
                    shared.state = .shared
                    try changeHistory { records in
                        guard let index = records.firstIndex(where: { $0.id == shared.id }) else {
                            throw LinkSharingError.receipt
                        }
                        records[index] = shared
                    }
                    copy(shared)
                } catch {
                    guard !quitting else { return }
                    let reason = Task.isCancelled ? "Upload canceled." : Self.message(for: error)
                    canCancel = false
                    status = reason + " Checking for a partial upload…"
                    // Cleanup gets its own task because the upload task may have been canceled.
                    await Task { await cleanUp(receipt, reason: reason, afterFailedUpload: true) }.value
                }
            } catch {
                if Task.isCancelled { status = "Upload canceled." }
                else if let known = error as? LinkSharingError { status = known.localizedDescription }
                else { status = "The saved capture could not be opened." }
            }
        }
    }

    nonisolated private static func prepare(_ url: URL) async throws -> SharingSnapshot {
        try SharingSnapshot.prepare(url)
    }

    private static func thumbnail(_ file: URL) async -> NSImage? {
        if ["mp4", "m4v", "mov"].contains(file.pathExtension) {
            guard let asset = try? LocalMovieAsset.open(file) else { return nil }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 360)
            guard let image = try? await generator.image(at: .zero).image else { return nil }
            return NSImage(cgImage: image, size: .zero)
        }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    private func confirm(name: String, snapshot: SharingSnapshot, thumbnail: NSImage?) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Share this capture publicly?"
        let size = ByteCountFormatter.string(fromByteCount: snapshot.bytes, countStyle: .file)
        alert.informativeText = "“" + name + "” (" + size + ") will upload to Filebin.net for free, without an account or billing. Filebin and anyone with the link can view the file. Anyone with the link can also delete it. Links usually expire within a week."
        let accessory = NSStackView()
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 8
        if let thumbnail {
            let image = NSImageView(image: thumbnail)
            image.imageScaling = .scaleProportionallyUpOrDown
            image.setAccessibilityLabel("Selected capture preview")
            image.widthAnchor.constraint(equalToConstant: 320).isActive = true
            image.heightAnchor.constraint(equalToConstant: 150).isActive = true
            accessory.addArrangedSubview(image)
        }
        let links = NSTextField(wrappingLabelWithString: "")
        links.isSelectable = true
        links.allowsEditingTextAttributes = true
        let text = NSMutableAttributedString(string: "Filebin terms   ·   Privacy", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        text.addAttribute(.link, value: "https://filebin.net/terms", range: (text.string as NSString).range(of: "Filebin terms"))
        text.addAttribute(.link, value: "https://filebin.net/privacy", range: (text.string as NSString).range(of: "Privacy"))
        links.attributedStringValue = text
        accessory.addArrangedSubview(links)
        accessory.frame.size = NSSize(width: 320, height: thumbnail == nil ? 20 : 178)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Upload & Copy Link")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    fileprivate func cancel() {
        guard canCancel else { return }
        canCancel = false
        status = "Canceling…"
        transfer?.cancel()
    }

    fileprivate func copy(_ row: FilebinReceipt) {
        guard row.state == .shared, let expiry = row.expiry, expiry > Date(),
              let link = try? row.endpoint() else {
            status = "This link is unavailable."
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        status = pasteboard.setString(link.absoluteString, forType: .string)
            ? "Link copied." : "The link is ready. Choose Copy Link to try again."
    }

    fileprivate func revoke(_ row: FilebinReceipt) {
        guard !working else { return }
        let alert = NSAlert()
        alert.messageText = "Remove this file from Filebin?"
        alert.informativeText = "Anyone who already downloaded “" + row.localName + "” can keep their copy. Your saved capture stays on this Mac."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Link")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        working = true
        status = "Removing the link…"
        transfer = Task {
            defer { finishOperation() }
            await cleanUp(row, reason: "", afterFailedUpload: false)
        }
    }

    fileprivate func forgetExpired(_ row: FilebinReceipt) {
        guard !working else { return }
        do {
            rows = try history.forgetExpired(row.id)
            status = rows.contains(where: { $0.id == row.id })
                ? "Only expired links can be forgotten on this Mac." : "Expired link forgotten on this Mac."
        } catch { status = LinkSharingError.receipt.localizedDescription }
    }

    private func cleanUp(_ row: FilebinReceipt, reason: String, afterFailedUpload: Bool) async {
        let prefix = reason.isEmpty ? "" : reason + " "
        do {
            let result = try await service.remove(row)
            // A canceled POST can still be finishing at the host when an immediate DELETE returns 404.
            if result == .absent && row.needsAbsenceRecheck(afterFailedUpload: afterFailedUpload, at: Date()) {
                status = prefix + "Filebin found no file yet. Use Retry Removal in a few minutes to confirm."
                return
            }
            try changeHistory { $0.removeAll { $0.id == row.id } }
            status = prefix + (result == .deleted ? "File removed from Filebin." : "The file is already gone.")
        } catch {
            status = prefix + "Removal could not be confirmed. Use the removal button to retry."
        }
    }

    private func changeHistory(_ update: (inout [FilebinReceipt]) throws -> Void) throws {
        rows = try history.update(update)
    }

    private func finishOperation() {
        working = false
        canCancel = false
        awaitingApproval = false
        uploadingID = nil
        transfer = nil
    }

    private static func message(for error: Error) -> String {
        (error as? LinkSharingError)?.localizedDescription ?? LinkSharingError.offline.localizedDescription
    }
}

private struct SharedLinksView: View {
    @ObservedObject var controller: LinkSharingController

    var body: some View {
        VStack(spacing: 0) {
            if controller.rows.isEmpty {
                ContentUnavailableView("No shared links", systemImage: "link",
                                       description: Text("Links you create for captures appear here."))
            } else {
                let expirations = controller.rows.compactMap(\.expiry).sorted()
                TimelineView(.explicit([Date.distantPast] + expirations)) { _ in
                    let now = Date()
                    List(controller.rows) { row in linkRow(row, now: now) }
                }
            }
            if !controller.status.isEmpty {
                Divider()
                HStack(spacing: 10) {
                    if controller.working && !controller.awaitingApproval { ProgressView().controlSize(.small) }
                    Text(controller.status).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.updatesFrequently)
                    if controller.canCancel { Button("Cancel") { controller.cancel() } }
                }.padding(14)
            }
            if let notice = controller.busyNotice {
                HStack {
                    Text(notice).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss") { controller.busyNotice = nil }
                }.padding([.horizontal, .bottom], 14)
            }
        }
    }

    private func linkRow(_ row: FilebinReceipt, now: Date) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.localName).lineLimit(1).truncationMode(.middle)
                if controller.uploadingID == row.id {
                    Text("Upload in progress").foregroundStyle(.secondary)
                } else if let expiry = row.expiry, row.state == .shared {
                    let label = expiry <= now ? "Expired " : "Expires "
                    Text(label + expiry.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                } else {
                    Text("Upload unconfirmed").foregroundStyle(.secondary)
                }
            }
            Spacer()
            if row.state == .shared, let expiry = row.expiry, expiry > now {
                Button("Copy Link") { controller.copy(row) }
            }
            if row.isExpired(at: now) {
                Button("Forget Expired Link") { controller.forgetExpired(row) }
                    .help("Remove this expired entry from Shared Links on this Mac.")
                    .disabled(controller.working)
            } else {
                Button(row.state == .shared ? "Remove" : "Retry Removal") { controller.revoke(row) }
                    .disabled(controller.working)
            }
        }
        .padding(.vertical, 5)
        .buttonStyle(.bordered)
    }
}
