import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct OverlayDismissSwipe {
    private var horizontal: CGFloat = 0
    private var verticalTravel: CGFloat = 0
    private var lastTime = -TimeInterval.infinity

    mutating func consume(x: CGFloat, y: CGFloat, at time: TimeInterval, begins: Bool, precise: Bool) -> Bool {
        if begins || time - lastTime > 0.25 {
            horizontal = 0
            verticalTravel = 0
        }
        lastTime = time
        let pointsPerUnit: CGFloat = precise ? 1 : 12
        horizontal += x * pointsPerUnit
        verticalTravel += abs(y) * pointsPerUnit
        return abs(horizontal) >= 60 && abs(horizontal) > verticalTravel * 1.6
    }
}

enum OverlayPreviewKey {
    static func action(characters: String?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags,
                       offersStillActions: Bool) -> String? {
        let mods = modifiers.intersection([.command, .control, .option, .shift])
        if keyCode == 53 && mods.isEmpty { return "dismiss" }
        if (keyCode == 36 || keyCode == 76 || keyCode == 49) && mods.isEmpty { return "open" }
        let key = characters?.lowercased()
        if mods == .command {
            switch key {
            case "c": return "copy"
            case "s": return "save"
            case "w": return "dismiss"
            default: return nil
            }
        }
        guard mods.isEmpty else { return nil }
        switch key {
        case "c": return "copy"
        case "e": return "open"
        case "s": return "save"
        case "u": return "share"
        case "p": return offersStillActions ? "pin" : nil
        case "t": return offersStillActions ? "ocr" : nil
        default: return nil
        }
    }
}

@MainActor
final class OverlayPreviewPanel: NSPanel {
    var onSwipeDismiss: (() -> Void)?
    var onKeyAction: ((String) -> Bool)?
    var onFocusChange: ((Bool) -> Void)?
    var offersStillActions = true
    private var swipe = OverlayDismissSwipe()

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        onFocusChange?(true)
    }

    override func resignKey() {
        super.resignKey()
        onFocusChange?(false)
    }

    override func cancelOperation(_ sender: Any?) {
        _ = onKeyAction?("dismiss")
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, isVisible, !event.isARepeat,
           let action = OverlayPreviewKey.action(characters: event.charactersIgnoringModifiers,
                                                 keyCode: event.keyCode,
                                                 modifiers: event.modifierFlags,
                                                 offersStillActions: offersStillActions),
           onKeyAction?(action) == true {
            return
        }
        // Scroll/swipe events are distinct from mouse-down drags that export
        // the file. Listening on this panel covers its buttons and thumbnail.
        if NSEvent.pressedMouseButtons == 0 {
            switch event.type {
            case .swipe where abs(event.deltaX) > abs(event.deltaY) * 1.6:
                onSwipeDismiss?()
                return
            case .scrollWheel where event.momentumPhase.isEmpty && !event.phase.contains(.cancelled):
                if swipe.consume(x: event.scrollingDeltaX, y: event.scrollingDeltaY, at: event.timestamp,
                                 begins: event.phase.contains(.began), precise: event.hasPreciseScrollingDeltas) {
                    onSwipeDismiss?()
                    return
                }
            default: break
            }
        }
        super.sendEvent(event)
    }
}

@MainActor
final class OverlayCardModel: NSObject, ObservableObject {
    @Published var media: OverlayMedia?
    @Published var linkState = CornerLinkState.idle
    @Published var isFocused = false
    @Published var copied = false
    var version: SharingFileVersion?
    let url: URL
    let action: (String) -> Void
    private let hover: (Bool) -> Void
    private var copiedReset: Task<Void, Never>?
    private var mouseInside = false
    private var fileDrag = false
    var movie: Bool { media?.movie ?? (UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true) }
    var offersStillActions: Bool { !movie && url.pathExtension.lowercased() != "gif" }
    var openTitle: String {
        if url.pathExtension.lowercased() == "gif" { return "Preview GIF" }
        return movie ? "Open Recording" : "Edit Screenshot"
    }

    init(url: URL, action: @escaping (String) -> Void, hover: @escaping (Bool) -> Void) {
        self.url = url
        self.version = SharingFileVersion.read(url)
        self.action = action
        self.hover = hover
    }

    func setHover(_ value: Bool) {
        mouseInside = value
        hover(mouseInside || fileDrag)
    }

    func setDragging(_ value: Bool) {
        fileDrag = value
        hover(mouseInside || fileDrag)
    }

    func markCopied() {
        copied = true
        copiedReset?.cancel()
        copiedReset = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1400)) } catch { return }
            self?.copied = false
        }
    }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        var items = [(openTitle, "open"),
                     ("Copy", "copy"), ("Save As…", "save"), ("Upload to Filebin & Copy Public Link", "share")]
        if offersStillActions { items.append(("Copy Text", "ocr")); items.append(("Pin to Screen", "pin")) }
        items.append(("Dismiss Preview", "dismiss"))
        for (title, id) in items {
            if id == "dismiss" { menu.addItem(.separator()) }
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            menu.addItem(item)
        }
        return menu
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { action(id) }
    }
}

struct OverlayCard: View {
    @ObservedObject var model: OverlayCardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                Rectangle().fill(.primary.opacity(0.055))
                if let image = model.media?.image {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: model.movie ? "film" : "photo")
                        .font(.system(size: 21)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityHidden(true)
                }
                OverlayDragTarget(model: model)
                Button { model.action("dismiss") } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white).frame(width: 24, height: 24)
                        .background(.black.opacity(0.68), in: Circle())
                }
                .buttonStyle(.plain).help("Dismiss preview").accessibilityLabel("Dismiss preview")
                .padding(6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 7))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(model.url.lastPathComponent).fontWeight(.medium)
                    Spacer(minLength: 0)
                    Text(model.media?.detail ?? "").foregroundStyle(.secondary).monospacedDigit()
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if let detail = model.media?.detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4).padding(.top, 5)
            .help([model.url.lastPathComponent, model.media?.detail].compactMap { $0 }.joined(separator: " · "))

            if model.linkState != .idle {
                linkFeedback
                    .padding(.horizontal, 4).padding(.top, 3)
            }
            HStack(spacing: 2) {
                copyButton
                linkAction
                Spacer(minLength: 1)
                Menu {
                    Button(model.openTitle) { model.action("open") }
                    Button("Save as…") { model.action("save") }
                    if model.offersStillActions {
                        Button("Copy text") { model.action("ocr") }
                        Button("Pin to screen") { model.action("pin") }
                    }
                    Divider()
                    Button("Dismiss preview") { model.action("dismiss") }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More actions").accessibilityLabel("More capture actions")
            }
            .padding(.horizontal, 1).padding(.top, 2)
        }
        .font(.system(size: 13))
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(model.isFocused ? Color.accentColor.opacity(0.45) : .primary.opacity(0.16),
                              lineWidth: model.isFocused ? 1.25 : 1)
                .allowsHitTesting(false)
        }
        .onHover { model.setHover($0) }
    }

    @ViewBuilder private var linkFeedback: some View {
        if case let .ready(row, _) = model.linkState, let url = try? row.endpoint() {
            Text(url.absoluteString).lineLimit(1).truncationMode(.middle)
                .font(.caption.monospaced()).help(url.absoluteString)
                .accessibilityLabel(model.linkState.label + ". " + url.absoluteString)
        } else {
            Text(model.linkState.label).font(.caption).lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.updatesFrequently).help(model.linkState.label)
        }
    }

    @ViewBuilder private var linkAction: some View {
        switch model.linkState {
        case let .ready(_, copied):
            actionButton(copied ? "Link copied" : "Copy link", copied ? "checkmark" : "link", "copyLink")
                .accessibilityLabel("Copy public link again").help("Copy public link again")
        case .preparing, .uploading, .verifying:
            actionButton("Cancel", "xmark", "cancelShare").accessibilityLabel("Cancel upload")
        case .cancelling:
            Text("Finishing…").font(.caption).foregroundStyle(.secondary)
        case .idle, .failed:
            Button { model.action("share") } label: {
                HStack(spacing: 4) {
                    Image(systemName: "link")
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Upload link").fontWeight(.medium)
                        Text("Public via Filebin").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }.fixedSize().padding(.horizontal, 3).frame(height: 29)
            }
            .buttonStyle(OverlayActionStyle())
            .accessibilityLabel("Upload to Filebin and copy public link")
            .help("Upload this capture to Filebin. Anyone with the link can view or delete it.")
        }
    }

    private var copyButton: some View {
        Button { model.action("copy") } label: {
            HStack(spacing: 5) {
                Image(systemName: model.copied ? "checkmark" : "square.on.square")
                    .foregroundStyle(model.copied ? Color.accentColor : Color.secondary)
                Text(model.copied ? "Copied" : "Copy").fontWeight(.medium)
                if model.isFocused && !model.copied {
                    Text("C")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .fixedSize().padding(.horizontal, 5).frame(height: 26)
        }
        .buttonStyle(OverlayActionStyle())
        .help("Copy (C)")
        .accessibilityLabel(model.copied ? "Copied" : "Copy")
    }

    private func actionButton(_ title: String, _ symbol: String, _ id: String) -> some View {
        Button { model.action(id) } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(title).fontWeight(.medium)
            }
            .fixedSize().padding(.horizontal, 5).frame(height: 26)
        }
        .buttonStyle(OverlayActionStyle()).help(title).accessibilityLabel(title)
    }
}

private struct OverlayActionStyle: ButtonStyle {
    @Environment(\.colorScheme) private var appearance
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let dark = appearance == .dark
        let label = Color(white: dark ? 0.96 : 0.10)
        let muted = Color(white: dark ? 0.68 : 0.39)
        let accent = dark ? Color(red: 0.40, green: 0.83, blue: 0.77) : Color(red: 0.02, green: 0.39, blue: 0.37)
        configuration.label
            .foregroundStyle(enabled ? label : muted, enabled ? accent : muted)
            .background(label.opacity(configuration.isPressed && enabled ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
    }
}

private struct OverlayDragTarget: NSViewRepresentable {
    let model: OverlayCardModel

    func makeNSView(context: Context) -> OverlayFileView { OverlayFileView(model: model) }
    func updateNSView(_ nsView: OverlayFileView, context: Context) { nsView.model = model }
}

@MainActor
private final class OverlayFileView: NSView, NSDraggingSource {
    var model: OverlayCardModel {
        didSet { updateDescription() }
    }
    private var start: NSPoint?
    private var dragging = false

    init(model: OverlayCardModel) {
        self.model = model
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityCustomActions([NSAccessibilityCustomAction(name: "Dismiss preview") { [weak self] in
            guard let self else { return false }
            self.model.action("dismiss")
            return true
        }])
        updateDescription()
    }

    private func updateDescription() {
        let dragHelp = "Drag to copy the file. Swipe horizontally to dismiss the preview."
        toolTip = "\(model.openTitle). \(dragHelp)"
        setAccessibilityLabel(model.openTitle)
        setAccessibilityHelp(dragHelp)
    }

    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { model.action("open"); return true }
    override func menu(for event: NSEvent) -> NSMenu? { model.contextMenu() }

    override func mouseDown(with event: NSEvent) {
        start = event.locationInWindow
        dragging = false
    }

    override func mouseUp(with event: NSEvent) {
        let click = start != nil && !dragging && bounds.contains(convert(event.locationInWindow, from: nil))
        start = nil
        if click { model.action("open") }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start, !dragging else { return }
        let point = event.locationInWindow
        guard hypot(point.x - start.x, point.y - start.y) >= 4 else { return }
        dragging = true
        model.setDragging(true)
        let item = NSDraggingItem(pasteboardWriter: model.url as NSURL)
        let image = model.media?.image ?? NSWorkspace.shared.icon(forFile: model.url.path)
        let scale = min(bounds.width / max(1, image.size.width), bounds.height / max(1, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
        item.setDraggingFrame(rect, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        start = nil
        dragging = false
        model.setDragging(false)
    }
}
