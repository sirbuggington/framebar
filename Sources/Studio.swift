import AppKit
import SwiftUI

@MainActor
final class StudioController: NSWindowController, NSToolbarDelegate {
    private let state = StudioState()
    private let action: (String) -> Void
    private let barButton = NSButton(title: "All-in-one", target: nil, action: nil)

    private static let brandItem = NSToolbarItem.Identifier("FramebarStudioBrand")
    private static let shortcutItem = NSToolbarItem.Identifier("FramebarStudioShortcut")
    private static let settingsItem = NSToolbarItem.Identifier("FramebarStudioSettings")

    init(activities: CaptureActivities = CaptureActivities(), action: @escaping (String) -> Void) {
        self.action = action
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 340),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "Framebar"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        let toolbar = NSToolbar(identifier: "FramebarStudioToolbar")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        window.toolbar = toolbar
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 448, height: 310)
        window.setAccessibilityTitle("Framebar Capture Studio")
        let host = NSHostingView(rootView: StudioView(state: state, activities: activities, action: action))
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.setFrameAutosaveName("FramebarCaptureStudio")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func refresh(latest: URL?, notice: String?) {
        state.latest = latest
        state.notice = notice?.trimmingCharacters(in: .whitespacesAndNewlines)
        refreshShortcut()
    }

    private func refreshShortcut() {
        let title = NSMutableAttributedString(string: "All-in-one", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ])
        if let shortcut = HotKeyController.shortcutLabel(for: "bar"), !shortcut.isEmpty {
            title.append(NSAttributedString(string: "   " + shortcut, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        barButton.attributedTitle = title
        barButton.sizeToFit()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.brandItem, .flexibleSpace, Self.shortcutItem, Self.settingsItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case Self.brandItem:
            let brand = NSHostingView(rootView: HStack(spacing: 7) {
                Image(systemName: "viewfinder").foregroundStyle(Color.teal).accessibilityHidden(true)
                Text("Framebar").lineLimit(1)
            }.font(.system(size: 15, weight: .semibold)).padding(.horizontal, 7).fixedSize())
            brand.setContentCompressionResistancePriority(.required, for: .horizontal)
            item.label = "Framebar"
            item.view = brand
        case Self.shortcutItem:
            barButton.target = self
            barButton.action = #selector(openBar)
            barButton.bezelStyle = .texturedRounded
            barButton.toolTip = "Show the all-in-one capture bar"
            barButton.setAccessibilityLabel("All-in-one capture")
            refreshShortcut()
            item.label = "All-in-one"
            item.view = barButton
        case Self.settingsItem:
            item.label = "Settings"
            item.toolTip = "Settings"
            item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")
            item.target = self
            item.action = #selector(showSettings)
        default:
            return nil
        }
        return item
    }

    @objc private func openBar() { action("bar") }
    @objc private func showSettings() { action("settings") }

    func present() {
        refreshShortcut()
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class StudioState: ObservableObject {
    @Published var latest: URL?
    @Published var notice: String?
}

private struct StudioMode: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let hint: String

    static let modes = [
        Self(id: "window", title: "Window", symbol: "macwindow", hint: "Capture the front window of the last app you used."),
        Self(id: "screen", title: "Full screen", symbol: "display", hint: "Capture a whole display."),
        Self(id: "lastArea", title: "Last area", symbol: "viewfinder", hint: "Capture the previous selection again."),
        Self(id: "scroll", title: "Scrolling", symbol: "arrow.up.and.down.text.horizontal", hint: "Capture content as you scroll."),
        Self(id: "ocrArea", title: "Grab text", symbol: "text.viewfinder", hint: "Select an area to recognize its text."),
        Self(id: "record", title: "Record", symbol: "record.circle", hint: "Record your screen.")
    ]
}

private struct StudioView: View {
    @ObservedObject var state: StudioState
    @ObservedObject var activities: CaptureActivities
    let action: (String) -> Void
    @State private var media: OverlayMedia?
    @Environment(\.colorScheme) private var appearance

    private var accent: Color {
        appearance == .dark ? Color(red: 0.40, green: 0.83, blue: 0.77) : Color(red: 0.02, green: 0.39, blue: 0.37)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Latest capture")
                    .font(.system(size: 20, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                captureButton
            }
            .padding(.horizontal, 18).padding(.vertical, 12)

            if let url = state.latest {
                Button { action("lastOpen") } label: {
                    VStack(spacing: 0) {
                        ZStack {
                            Rectangle().fill(Color.primary.opacity(0.045))
                            if let image = media?.image {
                                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                                    .padding(8)
                            } else {
                                Image(systemName: "doc").font(.system(size: 22)).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                if let detail = media?.detail {
                                    Text(detail).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                                }
                            }
                            Spacer()
                            Text(media?.movie == true ? "Open" : "Edit").foregroundStyle(accent)
                            Image(systemName: "chevron.right").foregroundStyle(accent)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color(nsColor: .controlBackgroundColor))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(StudioPreviewButtonStyle())
                .accessibilityLabel("Open " + url.lastPathComponent)
                .help("Open " + url.lastPathComponent)
                .padding(.horizontal, 18)
            } else {
                VStack(spacing: 9) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 28, weight: .light)).foregroundStyle(accent)
                        .accessibilityHidden(true)
                    Text("No captures yet").font(.system(size: 15, weight: .medium))
                    Button("Open file…") { action("openFile") }
                        .help("Open a screenshot or recording")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 18)
            }

            if let notice = state.notice, !notice.isEmpty {
                ScrollView {
                    Text(notice).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true).frame(maxHeight: 63)
                .foregroundStyle(.secondary).padding(.horizontal, 18).padding(.top, 7)
            }
            HStack(spacing: 12) {
                Button { action("history") } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.accessoryBar)
                Spacer()
                if state.latest != nil {
                    Button("Open file…") { action("openFile") }.buttonStyle(.accessoryBar)
                }
                Menu {
                    Button("Restore floating preview") { action("restore") }
                    Button("Shared links…") { action("links") }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 27, height: 26)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("More tools").help("More tools")
            }
            .padding(.horizontal, 16).frame(height: 42)
        }
        .font(.system(size: 13))
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: state.latest) {
            media = nil
            guard let url = state.latest else { return }
            let result = await OverlayMedia.read(url, limit: 1200)
            guard !Task.isCancelled, state.latest == url else { return }
            media = result
        }
    }

    private var captureButton: some View {
        HStack(spacing: 0) {
            Button { action("area") } label: {
                Label("Capture area", systemImage: "viewfinder")
                    .fontWeight(.medium)
                    .padding(.leading, 10).padding(.trailing, 10).frame(height: 32)
            }
            .buttonStyle(StudioCaptureButtonStyle())
            .help("Drag to capture an area")
            Rectangle().fill(.white.opacity(0.38)).frame(width: 1, height: 15)
            StudioModesMenu(recording: activities.recording, action: action).fixedSize()
        }
        .foregroundStyle(.white)
        .background(Color(red: 0.04, green: 0.40, blue: 0.38), in: RoundedRectangle(cornerRadius: 7))
    }
}

// A pull-down button owns both its complete hit area and the menu. The title
// item supplies the single centered symbol without the system's second arrow.
private struct StudioModesMenu: NSViewRepresentable {
    let recording: CaptureActivities.Recording
    let action: (String) -> Void

    final class Coordinator: NSObject {
        var action: (String) -> Void
        init(_ action: @escaping (String) -> Void) { self.action = action }

        @objc func selectMode(_ item: NSMenuItem) {
            if let mode = item.representedObject as? String { action(mode) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.identifier = NSUserInterfaceItemIdentifier("StudioCaptureModes")
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.alignment = .center
        button.contentTintColor = .white
        button.preferredEdge = .minY
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.addItem(withTitle: "")
        let icon = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
        button.item(at: 0)?.image = icon?.withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        button.menu?.autoenablesItems = false
        for mode in StudioMode.modes {
            let item = NSMenuItem(title: mode.title, action: #selector(Coordinator.selectMode(_:)), keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier(mode.id)
            item.representedObject = mode.id
            item.target = context.coordinator
            item.toolTip = mode.hint
            item.image = NSImage(systemSymbolName: mode.symbol, accessibilityDescription: nil)
            button.menu?.addItem(item)
        }
        button.setAccessibilityLabel("More capture modes")
        button.toolTip = "More capture modes"
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: 38, height: 32)
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.action = action
        if let item = button.itemArray.first(where: { $0.identifier?.rawValue == "record" }) {
            let control = recording.control
            item.title = recording == .recording ? "Stop and Save Recording" : control.title
            item.representedObject = control.action
            item.isEnabled = control.action != nil
            item.toolTip = control.help
            item.image = NSImage(systemSymbolName: control.symbol, accessibilityDescription: nil)
        }
    }
}

private struct StudioCaptureButtonStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .background(.white.opacity(configuration.isPressed ? 0.20 : hovered ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 6))
            .onHover { hovered = $0 }
    }
}

private struct StudioPreviewButtonStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(.primary.opacity(configuration.isPressed ? 0.34 : hovered ? 0.24 : 0.10))
                    .allowsHitTesting(false)
            }
            .onHover { hovered = $0 }
    }
}
