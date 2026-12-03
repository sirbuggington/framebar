import AppKit
import SwiftUI

enum CornerLinkState: Equatable {
    case idle, preparing, uploading(Int?), verifying, cancelling, ready(FilebinReceipt, copied: Bool), failed(String)
    var inProgress: Bool {
        switch self {
        case .preparing, .uploading, .verifying, .cancelling: return true
        default: return false
        }
    }
    var label: String {
        switch self {
        case .idle: return ""
        case .preparing: return "Preparing public link…"
        case let .uploading(percent): return percent.map { "Uploading · " + String($0) + "%" } ?? "Uploading to Filebin…"
        case .verifying: return "Verifying public link…"
        case .cancelling: return "Canceling upload…"
        case let .ready(_, copied): return copied ? "Public link copied" : "Public link ready"
        case let .failed(reason): return reason
        }
    }
}

@MainActor
final class LinkSharingController: ObservableObject {
    @Published fileprivate var rows: [FilebinReceipt] = []
    @Published fileprivate var status = ""
    @Published fileprivate var working = false
    @Published fileprivate var canCancel = false
    @Published fileprivate var busyNotice: String?
    @Published fileprivate var uploadingID: String?
    private var transfer: Task<Void, Never>?
    private let history: FilebinHistory
    private let service: FilebinService
    private let writeLink: (URL) -> Bool
    private var notify: (CornerLinkState) -> Void = { _ in }
    private(set) var currentURL: URL?
    private(set) var cornerState = CornerLinkState.idle

    init(history: FilebinHistory = FilebinHistory(), service: FilebinService = FilebinService(),
         writeLink: @escaping (URL) -> Bool = { link in
             let pasteboard = NSPasteboard.general
             pasteboard.clearContents()
             return pasteboard.setString(link.absoluteString, forType: .string)
         }) {
        self.history = history
        self.service = service
        self.writeLink = writeLink
    }

    private func update(_ state: CornerLinkState) {
        cornerState = state
        status = state.label
        notify(state)
    }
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

    func share(_ url: URL, expected: SharingFileVersion? = nil, notify: @escaping (CornerLinkState) -> Void) {
        let name = url.lastPathComponent.components(separatedBy: .controlCharacters).joined()
        guard !working else {
            let message = "Another sharing operation is in progress. Try again when it finishes."
            busyNotice = message
            notify(.failed(message))
            return
        }
        self.notify = notify
        busyNotice = nil
        working = true
        canCancel = true
        currentURL = url
        update(.preparing)
        transfer = Task {
            defer { finishOperation() }
            do {
                let snapshot = try await Self.prepare(url, expected: expected)
                defer { snapshot.discard() }
                try Task.checkCancellation()
                let key = SharingSnapshot.key(for: url)
                if let previous = try history.read().first(where: {
                    $0.state == .shared && ($0.expiry ?? .distantPast) > Date() &&
                    $0.sourceKey == key && $0.contentHash == snapshot.sha256
                }) {
                    update(.verifying)
                    if try await service.confirms(previous, bytes: snapshot.bytes, sha256: snapshot.sha256),
                       (previous.expiry ?? .distantPast) > Date() {
                        try Task.checkCancellation()
                        update(.ready(previous, copied: copy(previous)))
                        return
                    }
                    // A deleted or expired capability must no longer be offered for copying.
                    try changeHistory { $0.removeAll { $0.id == previous.id } }
                }
                try Task.checkCancellation()
                var receipt = try FilebinReceipt(localName: name, fileExtension: snapshot.file.pathExtension)
                receipt.sourceKey = key
                receipt.contentHash = snapshot.sha256
                // Persist recovery details before any bytes can leave the Mac.
                try changeHistory { $0.insert(receipt, at: 0) }
                uploadingID = receipt.id
                update(.uploading(nil))
                let id = receipt.id
                do {
                    let expiry = try await service.publish(file: snapshot.file, bytes: snapshot.bytes,
                                                           sha256: snapshot.sha256, receipt: receipt) { [weak self] percent in
                        Task { @MainActor in
                            guard let self, self.uploadingID == id, case let .uploading(last) = self.cornerState,
                                  percent > (last ?? -1) else { return }
                            self.update(percent == 100 ? .verifying : .uploading(percent))
                        }
                    }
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
                    update(.ready(shared, copied: copy(shared)))
                } catch {
                    guard !quitting else { return }
                    let reason = Task.isCancelled ? "Upload canceled." : Self.message(for: error)
                    canCancel = false
                    update(.cancelling)
                    status = reason + " Checking for a partial upload…"
                    // Cleanup gets its own task because the upload task may have been canceled.
                    await Task { await cleanUp(receipt, reason: reason, afterFailedUpload: true) }.value
                    update(.failed(status))
                }
            } catch {
                let message = (error as? LinkSharingError)?.localizedDescription ??
                    ((error as? URLError) != nil ? LinkSharingError.offline.localizedDescription : "The saved capture could not be opened.")
                update(.failed(Task.isCancelled ? "Upload canceled." : message))
            }
        }
    }

    nonisolated private static func prepare(_ url: URL, expected: SharingFileVersion?) async throws -> SharingSnapshot {
        try SharingSnapshot.prepare(url, expected: expected)
    }

    func cancel(for url: URL) {
        guard currentURL == url, cornerState.inProgress else { return }
        cancel()
    }

    fileprivate func cancel() {
        guard canCancel else { return }
        canCancel = false
        update(.cancelling)
        transfer?.cancel()
    }

    func copyCurrent(for url: URL) {
        guard currentURL == url, case let .ready(row, _) = cornerState else { return }
        do {
            guard try history.read().contains(row), !row.isExpired(at: Date()) else {
                update(.failed("This public link is no longer available."))
                return
            }
            update(.ready(row, copied: copy(row)))
        } catch { update(.failed(LinkSharingError.receipt.localizedDescription)) }
    }

    @discardableResult fileprivate func copy(_ row: FilebinReceipt) -> Bool {
        guard row.state == .shared, let expiry = row.expiry, expiry > Date(),
              let link = try? row.endpoint() else {
            status = "This link is unavailable."
            return false
        }
        let copied = writeLink(link)
        status = copied ? "Link copied." : "The link is ready. Choose Copy Link to try again."
        return copied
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
            if case let .ready(current, _) = cornerState, current.id == row.id { update(.idle) }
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
                    if controller.working { ProgressView().controlSize(.small) }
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
