import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PreferencesController: NSWindowController, NSWindowDelegate {
    private let navigation = SettingsNavigation()
    private let access: CapturePermissions

    static func registerDefaults(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: [
            "captureCursor": false, "windowShadow": true, "captureDelay": 0,
            "windowBackdropMode": "transparent", "windowBackdropColor": WindowBackdrop.defaultColor,
            "areaPreset": "free", "areaWidth": 1280, "areaHeight": 720,
            "autoCopy": true, "historyDays": 30,
            CaptureSounds.enabledKey: true, CaptureSounds.shutterKey: CaptureShutterStyle.rangefinder.rawValue,
            CaptureSounds.screenshotVolumeKey: CaptureSounds.defaultScreenshotVolume,
            CaptureSounds.recordingVolumeKey: CaptureSounds.defaultRecordingVolume,
            "overlayEnabled": true, "overlayCorner": "bottomRight",
            "overlayDuration": 8.0, "overlaySize": "standard"
        ])
    }

    init(permissions: CapturePermissions? = nil, onChange: @escaping () -> Void) {
        access = permissions ?? .shared
        Self.registerDefaults()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 505),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Framebar Settings"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 490, height: 430)
        let host = NSHostingView(rootView: FramebarSettings(onChange: onChange, navigation: navigation,
                                                           permissions: access))
        host.sizingOptions = []
        window.contentView = host
        window.center()
        window.setFrameAutosaveName("FramebarSettingsWindow")
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func windowDidBecomeKey(_ notification: Notification) {
        if navigation.page == .permissions { access.refresh() }
    }

    func selectPermissions(blockedBy permission: CapturePermission? = nil) {
        navigation.blocked = permission
        navigation.page = .permissions
    }

    #if FRAMEBAR_TESTING
    func selectSavedSettings() { navigation.page = .saved }
    #endif

    func present(blockedBy permission: CapturePermission? = nil, recoveryFolder: URL? = nil) {
        navigation.recoveryFolder = recoveryFolder
        if let permission { selectPermissions(blockedBy: permission) }
        else { navigation.blocked = nil }
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

private final class SettingsNavigation: ObservableObject {
    enum Page: String, CaseIterable {
        case capture = "Capture", preview = "Preview", saved = "Saved", shortcuts = "Shortcuts", permissions = "Permissions"
        var icon: String {
            switch self {
            case .capture: return "viewfinder"
            case .preview: return "rectangle.on.rectangle"
            case .saved: return "bookmark"
            case .shortcuts: return "keyboard"
            case .permissions: return "hand.raised"
            }
        }
    }
    @Published var page = Page.capture
    @Published var blocked: CapturePermission?
    @Published var recoveryFolder: URL?
}

private struct FramebarSettings: View {
    let onChange: () -> Void
    @ObservedObject var navigation: SettingsNavigation
    let permissions: CapturePermissions
    @AppStorage("captureCursor") private var cursor = false
    @AppStorage("hideCaptureDesktopIcons") private var hideDesktopIcons = false
    @AppStorage("windowShadow") private var shadow = true
    @AppStorage("captureDelay") private var delay = 0
    @AppStorage("areaPreset") private var areaPreset = "free"
    @AppStorage("areaWidth") private var width = 1280
    @AppStorage("areaHeight") private var height = 720
    @AppStorage("autoCopy") private var copy = true
    @AppStorage("historyDays") private var historyDays = 30
    @AppStorage(CaptureSounds.enabledKey) private var playSounds = true
    @AppStorage(CaptureSounds.shutterKey) private var shutterSound = CaptureShutterStyle.rangefinder.rawValue
    @AppStorage(CaptureSounds.screenshotVolumeKey) private var screenshotVolume = CaptureSounds.defaultScreenshotVolume
    @AppStorage(CaptureSounds.recordingVolumeKey) private var recordingVolume = CaptureSounds.defaultRecordingVolume
    @AppStorage("overlayEnabled") private var overlayEnabled = true
    @AppStorage("overlayCorner") private var corner = "bottomRight"
    @AppStorage("overlayDuration") private var duration = 8.0
    @AppStorage("overlaySize") private var size = "standard"


    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings category", selection: $navigation.page) {
                ForEach(SettingsNavigation.Page.allCases, id: \.self) { page in
                    Label(page.rawValue, systemImage: page.icon).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 13)
            Divider()
            switch navigation.page {
            case .capture: capturePage
            case .preview: previewPage
            case .saved: SavedSettingsPage()
            case .shortcuts: ShortcutSettings(onChange: onChange)
            case .permissions: PermissionsSettings(permissions: permissions, blocked: navigation.blocked,
                                                  recoveryFolder: navigation.recoveryFolder)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func saving<T>(_ value: Binding<T>) -> Binding<T> {
        Binding(get: { value.wrappedValue }, set: {
            value.wrappedValue = $0
            onChange()
        })
    }

    private var capturePage: some View {
        Form {
            Section("Screenshots") {
                Toggle("Include pointer", isOn: saving($cursor))
                Toggle("Hide desktop icons in screenshots", isOn: saving($hideDesktopIcons))
                Toggle("Include window shadow", isOn: saving($shadow))
                Picker("Capture delay", selection: saving($delay)) {
                    Text("None").tag(0)
                    ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
                }
            }
            WindowBackdropSettings(onChange: onChange)
            Section("Area selection") {
                Picker("Selection mode", selection: saving($areaPreset)) {
                    Text("Free selection").tag("free")
                    Text("Fixed size").tag("fixed")
                    Text("Fixed aspect ratio").tag("aspect")
                }
                if areaPreset != "free" {
                    LabeledContent(areaPreset == "aspect" ? "Aspect ratio" : "Dimensions") {
                        HStack(spacing: 8) {
                            DimensionField(title: "Width", value: saving($width))
                            Text(areaPreset == "aspect" ? "∶" : "×").foregroundStyle(.secondary)
                            DimensionField(title: "Height", value: saving($height))
                        }
                    }
                }
            }
            Section("After capture") {
                Toggle("Automatically copy screenshots", isOn: saving($copy))
                Picker("Keep capture history", selection: saving($historyDays)) {
                    Text("1 day").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("Forever").tag(0)
                }
            }
            Section("Sound effects") {
                Toggle("Play sound effects", isOn: saving($playSounds))
                LabeledContent("Camera shutter") {
                    HStack(spacing: 8) {
                        Picker("Camera shutter", selection: Binding(
                            get: { (CaptureShutterStyle(rawValue: shutterSound) ?? .rangefinder).rawValue },
                            set: { value in
                                shutterSound = value
                                onChange()
                                CaptureSounds.shared.play(.screenshot)
                            }
                        )) {
                            ForEach(CaptureShutterStyle.allCases, id: \.rawValue) { style in
                                Text(style.title).tag(style.rawValue)
                            }
                        }
                        .labelsHidden()
                        Button {
                            CaptureSounds.shared.play(.screenshot)
                        } label: {
                            Image(systemName: "speaker.wave.2")
                        }
                        .buttonStyle(.borderless)
                        .help("Preview camera shutter sound")
                        .accessibilityLabel("Preview camera shutter sound")
                    }
                }
                .disabled(!playSounds)
                LabeledContent("Screenshot volume") {
                    let clamped = min(1.0, max(0.05, screenshotVolume.isFinite ? screenshotVolume : CaptureSounds.defaultScreenshotVolume))
                    HStack(spacing: 8) {
                        Slider(value: Binding(
                            get: { clamped },
                            set: { value in
                                screenshotVolume = value
                                onChange()
                            }
                        ), in: 0.05...1.0) { editing in
                            if !editing { CaptureSounds.shared.play(.screenshot) }
                        }
                        .frame(width: 145)
                        .accessibilityLabel("Screenshot sound volume")
                        Text("\(Int((clamped * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                }
                .disabled(!playSounds)
                LabeledContent("Recording tones") {
                    HStack(spacing: 8) {
                        Button("Start") { CaptureSounds.shared.play(.recordingStart) }
                            .help("Preview recording start tone")
                            .accessibilityLabel("Preview recording start tone")
                        Button("Stop") { CaptureSounds.shared.play(.recordingStop) }
                            .help("Preview recording stop tone")
                            .accessibilityLabel("Preview recording stop tone")
                    }
                    .controlSize(.small)
                }
                .disabled(!playSounds)
                LabeledContent("Recording volume") {
                    let clamped = min(1.0, max(0.05, recordingVolume.isFinite ? recordingVolume : CaptureSounds.defaultRecordingVolume))
                    HStack(spacing: 8) {
                        Slider(value: Binding(
                            get: { clamped },
                            set: { value in
                                recordingVolume = value
                                onChange()
                            }
                        ), in: 0.05...1.0) { editing in
                            if !editing { CaptureSounds.shared.play(.recordingStart) }
                        }
                        .frame(width: 145)
                        .accessibilityLabel("Recording sound volume")
                        Text("\(Int((clamped * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 38, alignment: .trailing)
                    }
                }
                .disabled(!playSounds)
            }
        }
        .formStyle(.grouped)
    }

    private var previewPage: some View {
        Form {
            Section("Floating preview") {
                Toggle("Show preview after capture", isOn: saving($overlayEnabled))
                Group {
                    Picker("Screen corner", selection: saving($corner)) {
                        Text("Bottom right").tag("bottomRight")
                        Text("Bottom left").tag("bottomLeft")
                        Text("Top right").tag("topRight")
                        Text("Top left").tag("topLeft")
                    }
                    Picker("Preview size", selection: saving($size)) {
                        Text("Compact").tag("compact")
                        Text("Standard").tag("standard")
                        Text("Large").tag("large")
                    }
                    Picker("Dismiss after", selection: saving($duration)) {
                        ForEach([3.0, 5.0, 8.0, 15.0, 30.0], id: \.self) { seconds in
                            Text("\(Int(seconds)) seconds").tag(seconds)
                        }
                        Text("Keep until dismissed").tag(0.0)
                    }
                }
                .disabled(!overlayEnabled)
            }
        }
        .formStyle(.grouped)
    }
}

struct SavedSettingsPage: View {
    @AppStorage(RecordingChoices.defaultsKey) private var savedRecording: Data?
    @AppStorage(SavedVideoSettings.defaultsKey) private var savedEditor: Data?

    var body: some View {
        Form {
            Section("Saved settings") {
                savedRow("Recording", data: $savedRecording) { data in
                    guard let setup = try? JSONDecoder().decode(RecordingChoices.self, from: data) else { return nil }
                    let inputs = [(setup.camera, "Camera"), (setup.microphone, "Microphone"), (setup.systemAudio, "System audio")]
                    return ([setup.gif ? "GIF" : "MP4", "\(setup.fps) fps", "\(setup.longestEdge) px"] +
                        inputs.compactMap { $0.0 ? $0.1 : nil }).joined(separator: " · ")
                }
                savedRow("Video Editor", data: $savedEditor) { data in
                    guard let setup = try? JSONDecoder().decode(SavedVideoSettings.self, from: data) else { return nil }
                    return [setup.gif ? "GIF" : "MP4", setup.aspect.rawValue, setup.background.rawValue,
                            setup.focusMode == .off ? nil : setup.focusMode.rawValue].compactMap { $0 }.joined(separator: " · ")
                }
            }
            Text("Choose “Save these settings” in either screen to replace its default. Reset restores the original settings the next time you open that screen.")
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private func savedRow(_ title: String, data: Binding<Data?>, summary: (Data) -> String?) -> some View {
        LabeledContent {
            Button("Reset") { data.wrappedValue = nil }
                .disabled(data.wrappedValue == nil)
                .accessibilityLabel("Reset saved settings for " + title)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(data.wrappedValue.map { summary($0) ?? "Saved settings couldn’t be read" } ?? "Using original settings")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct WindowBackdropSettings: View {
    let onChange: () -> Void
    @AppStorage("windowBackdropMode") private var mode = WindowBackdrop.Mode.transparent.rawValue
    @AppStorage("windowBackdropPadding") private var padding = -1
    @AppStorage("windowBackdropColor") private var hex = WindowBackdrop.defaultColor
    @AppStorage(WindowBackdrop.bookmarkKey) private var bookmark = Data()
    @State private var picking = false
    @State private var loading = false
    @State private var errorMessage: String?

    var body: some View {
        Section("Window screenshots") {
            Picker("Background", selection: Binding(get: { mode }, set: { value in
                if value == WindowBackdrop.Mode.custom.rawValue && bookmark.isEmpty {
                    picking = true
                } else {
                    mode = value
                    onChange()
                }
            })) {
                ForEach(WindowBackdrop.Mode.allCases, id: \.rawValue) { option in
                    Text(option.label).tag(option.rawValue)
                }
            }
            if mode == WindowBackdrop.Mode.custom.rawValue {
                LabeledContent("Image") {
                    HStack {
                        if let name = WindowBackdrop.customName(bookmark) {
                            Text(name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                        Button("Choose…") { picking = true }
                            .accessibilityLabel("Choose custom window background image")
                    }
                }
            }
            if mode == WindowBackdrop.Mode.solid.rawValue {
                ColorPicker("Background color", selection: Binding(get: {
                    Color(nsColor: EditorInk.from(hex: hex)?.nsColor ?? .white)
                }, set: { picked in
                    guard let color = NSColor(picked).usingColorSpace(.sRGB) else { return }
                    hex = EditorInk(r: color.redComponent, g: color.greenComponent, b: color.blueComponent).hex
                    onChange()
                }), supportsOpacity: false)
            }
            let points = (WindowBackdrop.Mode(rawValue: mode) ?? .transparent).padding(padding)
            Stepper(value: Binding(get: { points }, set: { padding = $0; onChange() }), in: 0...160, step: 4) {
                LabeledContent("Outer padding", value: "\(points) pt")
            }
        }
        .disabled(loading)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.png, .jpeg, .heic, .heif, .tiff, .bmp, .webP, .gif]) { result in
            let url: URL
            switch result {
            case .success(let selected): url = selected
            case .failure(let error):
                let failure = error as NSError
                if failure.domain != NSCocoaErrorDomain || failure.code != NSUserCancelledError {
                    errorMessage = WindowBackdrop.Failure.custom.localizedDescription
                }
                return
            }
            loading = true
            Task {
                do {
                    bookmark = try await Task.detached(priority: .userInitiated) {
                        try WindowBackdrop.selectCustomImage(url)
                    }.value
                    mode = WindowBackdrop.Mode.custom.rawValue
                    onChange()
                } catch { errorMessage = error.localizedDescription }
                loading = false
            }
        }
        .alert("Couldn’t use this background", isPresented: Binding(get: { errorMessage != nil },
                                                                    set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }
}

struct DimensionField: View {
    let title: String
    @Binding var value: Int
    @State private var draft = ""
    @FocusState private var focused: Bool

    init(title: String, value: Binding<Int>) {
        self.title = title
        _value = value
    }

    var body: some View {
        TextField(title, text: $draft)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 68)
            .accessibilityLabel(title)
            .focused($focused)
            .onAppear { draft = String(value) }
            .onChange(of: value) { _, new in draft = String(new) }
            .onChange(of: focused) { _, active in if !active { commit() } }
            .onSubmit { commit() }
            .onDisappear { commit() }
    }

    private func commit() {
        let proposed = Int(draft).map { min(max($0, 1), 32768) } ?? value
        if proposed != value { value = proposed }
        draft = String(proposed)
    }
}

private struct ShortcutSettings: View {
    let onChange: () -> Void
    @ObservedObject private var status = FramebarShortcutStatus.shared
    @State private var editing: FramebarShortcutAction?

    var body: some View {
        Form {
            Section("Global keyboard shortcuts") {
                ForEach(FramebarShortcutAction.all) { item in
                    LabeledContent {
                        Button(item.binding?.label ?? "Off") { editing = item }
                            .frame(minWidth: 74, alignment: .trailing)
                            .accessibilityLabel("Change shortcut for " + item.title)
                            .accessibilityValue(item.binding?.label ?? "Off")
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                            if let message = status.errors[item.id] {
                                Label(message, systemImage: "exclamationmark.triangle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { item in
            ShortcutEditor(item: item) { newBinding in
                item.save(newBinding)
                onChange()
                editing = nil
            } cancel: {
                editing = nil
            }
        }
    }
}

private struct ShortcutEditor: View {
    let item: FramebarShortcutAction
    let apply: (FramebarKeyBinding?) -> Void
    let cancel: () -> Void
    @State private var key: UInt32
    @State private var modifiers: UInt32

    init(item: FramebarShortcutAction, apply: @escaping (FramebarKeyBinding?) -> Void,
         cancel: @escaping () -> Void) {
        self.item = item
        self.apply = apply
        self.cancel = cancel
        let existing = item.binding ?? item.original
        _key = State(initialValue: existing.key)
        _modifiers = State(initialValue: existing.modifiers)
    }

    private var binding: FramebarKeyBinding { .init(key: key, modifiers: modifiers) }
    private var availableKeys: [FramebarKeyBinding.KeyChoice] {
        modifiers == 0
            ? FramebarKeyBinding.keyChoices.filter { FramebarKeyBinding.functionKeyCodes.contains($0.code) }
            : FramebarKeyBinding.keyChoices
    }
    private var duplicate: FramebarShortcutAction? {
        FramebarShortcutAction.all.first { $0.id != item.id && $0.binding == binding }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(item.title).font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Modifiers")
                    Picker("Modifiers", selection: $modifiers) {
                        ForEach(FramebarKeyBinding.modifierChoices, id: \.mask) { choice in
                            Text(choice.name).tag(choice.mask)
                        }
                    }.labelsHidden()
                    .onChange(of: modifiers) { _, new in
                        if new == 0 && !FramebarKeyBinding.functionKeyCodes.contains(key),
                           let f5 = FramebarKeyBinding.keyChoices.first(where: { $0.fallback == "F5" }) {
                            key = f5.code
                        }
                    }
                }
                GridRow {
                    Text("Key")
                    Picker("Key", selection: $key) {
                        ForEach(availableKeys, id: \.code) { choice in
                            Text(choice.name).tag(choice.code)
                        }
                    }.labelsHidden()
                }
            }
            if let duplicate {
                Label("Already assigned to " + duplicate.title + ".", systemImage: "exclamationmark.triangle")
                    .font(.callout)
            }
            HStack {
                Button("Turn Off") { apply(nil) }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") { apply(binding) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(duplicate != nil || !binding.isValid)
            }
        }
        .padding(24)
        .frame(width: 410)
    }
}
