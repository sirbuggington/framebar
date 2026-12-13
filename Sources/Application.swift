import AppKit
import Combine
import UniformTypeIdentifiers

/// The recording setup and screenshot tools share a picker. Once the movie is
/// running, its lifetime is independent of the next screenshot or scroll.
final class CaptureActivities: ObservableObject {
    enum Recording {
        case idle, preparing, recording, finishing

        var control: (title: String, symbol: String, action: String?, help: String) {
            switch self {
            case .idle: return ("Record", "video", "record", "Record your screen")
            case .preparing: return ("Starting", "video", nil, "Starting recording")
            case .recording: return ("Stop", "stop.circle.fill", "stop", "Stop and save recording")
            case .finishing: return ("Saving", "clock", nil, "Finishing recording")
            }
        }
    }

    @Published private(set) var recording: Recording = .idle
    private(set) var capture: String?
    private var savingPercent: Int?
    var menuSavingTitle: String? {
        if recording == .idle && savingPercent == 100 { return "Saved 100%" }
        guard recording == .finishing else { return nil }
        return savingPercent.map { "Saving \($0)%" } ?? "Saving…"
    }
    var canOpenTools: Bool { capture == nil && recording != .preparing }

    func begin(_ id: String) -> Bool {
        guard canOpenTools else { return false }
        if id == "record" {
            guard recording == .idle else { return false }
            savingPercent = nil
            recording = .preparing
        } else {
            capture = id
        }
        return true
    }

    func recordingStarted() { recording = .recording }
    func recordingStopped() { savingPercent = nil; recording = .finishing }
    func updateSavingProgress(_ percent: Int?) {
        guard recording == .finishing else { return }
        savingPercent = percent
    }
    func endRecording(saved: Bool = false) { savingPercent = saved ? 100 : nil; recording = .idle }
    func clearSavedNotice() { if recording == .idle { savingPercent = nil } }
    func endCapture() { capture = nil }
}

@MainActor
final class FramebarDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let library = CaptureLibrary()
    private let recovery = CaptureRecovery()
    private let sounds = CaptureSounds.shared
    private var recoveringMovies = Set<URL>()
    private var studio: StudioController?
    private var prefs: PreferencesController?
    private let activities = CaptureActivities()
    private var lastExternalApp: NSRunningApplication?
    private lazy var captureBar = CaptureBarController(activities: activities) { [weak self] in self?.perform($0) }
    private lazy var shortcuts = HotKeyController { [weak self] in self?.perform($0) }
    private lazy var overlay = OverlayController { [weak self] in self?.fileAction($0, $1) }
    private lazy var sharing = LinkSharingController()
    private lazy var recorder = RecordingController(onFinish: { [weak self] url, progress in
        guard let self else { return false }
        let saved = try await self.receiveMovie(url, progress: progress)
        self.finishRecording(saved: saved)
        self.completeDeferredQuit()
        return saved
    }, onError: { [weak self] error in self?.recordingFailed(error) }, onState: { [weak self] active in
        self?.recordingStateChanged(active)
    }, onSavingProgress: { [weak self] percent in
        self?.activities.updateSavingProgress(percent)
        self?.updateStatusTitle()
    }, beforeStartCapture: { [weak self] in
        guard let self, !self.isQuitting, !self.waitingForRecorderToQuit else { return }
        await self.sounds.playAndWait(.recordingStart)
    })
    private lazy var scrolling = ScrollingController(onFinish: { [weak self] image in
        self?.finishActivity()
        self?.sounds.play(.screenshot)
        self?.receiveImage(image)
    }, onError: { [weak self] error in self?.failedActivity(error) })
    private var status: NSStatusItem!
    private let statusMenu = NSMenu()
    private var editors = [NSWindowController]()
    private var closeObservers = [ObjectIdentifier: NSObjectProtocol]()
    private var captureTask: Task<Void, Never>?
    private struct CaptureOrigin {
        let studio: Bool
        let bar: Bool
    }
    private var captureOrigin: CaptureOrigin?
    private var recordingOrigin: CaptureOrigin?
    private var captureStatus = ""
    private var recordStarted: Date?
    private var savedNotice: Task<Void, Never>?
    private var clock: Timer?
    private var textFeedback: Task<Void, Never>?
    private var isQuitting = false
    private var waitingForRecorderToQuit = false
    private var pendingOpen: [URL] = []
    private var ready = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(workspaceActivated(_:)),
                                                         name: NSWorkspace.didActivateApplicationNotification, object: nil)
        rememberExternalApp(NSWorkspace.shared.frontmostApplication)
        LocalDiagnostics.shared.record(.appLaunched)
        PreferencesController.registerDefaults()
        sounds.warmUp()
        LinkSharingController.cleanUpStaleCaptures()
        applySelectionPreferences()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.delegate = self
        status.button?.target = self
        status.button?.action = #selector(statusClicked(_:))
        status.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        captureBar.ignoredClickWindow = { [weak self] in self?.status?.button?.window }
        captureBar.frontWindow = { [weak self] in self?.frontWindowTarget() }
        overlay.previousApp = { [weak self] in self?.lastExternalApp }
        updateRecordingIndicator()
        setupMainMenu()
        _ = shortcuts
        ready = true
        if pendingOpen.isEmpty {
            if !ProcessInfo.processInfo.arguments.contains("--background") { captureBar.present(toggle: false) }
        }
        else { pendingOpen.forEach(openDocument); pendingOpen.removeAll() }
        // Run the same explicit check as Settings under this installed app's identity.
        if LocalDiagnostics.shared.enabled && CommandLine.arguments.contains("--check-screen-access") {
            Task { await CapturePermissions.shared.verifyScreenAccess() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if ready && activities.canOpenTools { captureBar.present(toggle: false) }
        return true
    }

    @objc private func workspaceActivated(_ notification: Notification) {
        rememberExternalApp(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    private func rememberExternalApp(_ app: NSRunningApplication?) {
        if let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier { lastExternalApp = app }
    }

    private func frontWindowTarget() -> FrontWindowTarget? {
        rememberExternalApp(NSWorkspace.shared.frontmostApplication)
        return FrontWindowTarget.snapshot(for: lastExternalApp)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let local = urls.filter(\.isFileURL)
        if ready { local.forEach(openDocument) } else { pendingOpen += local }
    }

    func applicationWillTerminate(_ notification: Notification) {
        LocalDiagnostics.shared.flush()
        isQuitting = true
        sharing.willTerminate()
        cancelActivity()
        if recorder.isBusy { recorder.cancel() }
        clock?.invalidate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for editor in editors {
            if let imageEditor = editor as? ImageEditorController, !imageEditor.confirmDiscardForTermination() { return .terminateCancel }
            if let videoEditor = editor as? VideoEditorController, !videoEditor.confirmDiscardForTermination() { return .terminateCancel }
        }
        if activities.capture == "scroll" && scrolling.isBusy {
            let prompt = NSAlert()
            prompt.messageText = "Keep your scrolling capture?"
            prompt.informativeText = "Keep Framebar open and choose Finish to save what you've captured."
            prompt.addButton(withTitle: "Keep Framebar Open")
            prompt.addButton(withTitle: "Discard and Quit")
            NSApp.activate(ignoringOtherApps: true)
            guard prompt.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        if recorder.isBusy {
            let prompt = NSAlert()
            prompt.messageText = "A recording is in progress"
            prompt.informativeText = "Stop the recording and let it finish saving before quitting, or discard this recording."
            prompt.addButton(withTitle: "Keep Framebar Open")
            prompt.addButton(withTitle: "Discard and Quit")
            NSApp.activate(ignoringOtherApps: true)
            if prompt.runModal() != .alertSecondButtonReturn { return .terminateCancel }
        }
        guard sharing.confirmQuit() else { return .terminateCancel }
        if recorder.isBusy {
            waitingForRecorderToQuit = true
            cancelActivity()
            Task { @MainActor in self.recorder.cancel() }
            return .terminateLater
        }
        return .terminateNow
    }

    private func setupMainMenu() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(); bar.addItem(item)
            let menu = NSMenu(title: title); item.submenu = menu
            return menu
        }
        let app = submenu("Framebar")
        menuItem(app, "All-in-One Capture", "bar")
        menuItem(app, "Capture Studio", "studio")
        menuItem(app, "Settings…", "settings", key: ",")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Framebar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = submenu("File")
        menuItem(file, "Open Image, Video or Project…", "openFile", key: "o")
        file.addItem(withTitle: "Save", action: NSSelectorFromString("saveDocument:"), keyEquivalent: "s")
        menuItem(file, "Capture History", "history")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = submenu("Edit")
        for (title, action, key) in [("Undo","undo:","z"),("Redo","redo:","Z"),("Cut","cut:","x"),("Copy","copy:","c"),
                                     ("Paste","paste:","v"),("Select All","selectAll:","a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let window = submenu("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.windowsMenu = window
        NSApp.mainMenu = bar
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for url in recovery.files {
            let item = NSMenuItem(title: "Recover " + url.lastPathComponent + "…", action: #selector(recoverAction(_:)), keyEquivalent: "")
            item.representedObject = url; item.target = self
            menu.addItem(item)
        }
        let sources = CameraSourceRecovery.shared.folders
        for folder in sources {
            var title = "Show Recovered Recording Files in Finder…"
            if sources.count > 1 {
                let created = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate
                let label = created?.formatted(date: .abbreviated, time: .standard) ?? folder.lastPathComponent
                title = "Show Recording Files from " + label + " in Finder…"
            }
            let item = NSMenuItem(title: title, action: #selector(revealRecordingSources(_:)), keyEquivalent: "")
            item.representedObject = folder
            item.target = self
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        if activities.recording != .idle {
            if activities.recording == .recording { menuItem(menu, "Stop and Save Recording", "stop") }
            menuItem(menu, "Cancel Recording", "cancelRecording")
            menu.addItem(.separator())
        }
        if activities.capture != nil {
            menuItem(menu, "Cancel Capture", "cancel")
            menu.addItem(.separator())
        }
        if activities.canOpenTools {
            menuItem(menu, "All-in-One Capture", "bar")
            menuItem(menu, "Capture Studio…", "studio")
            menu.addItem(.separator())
            for (title, id) in [("Capture Area","area"),("Capture Window","window"),("Capture Display","screen"),
                                ("Capture Last Area","lastArea"),("Scrolling Capture…","scroll"),("Capture Text or QR Code","ocrArea")] {
                menuItem(menu, title, id)
            }
            if activities.recording == .idle { menuItem(menu, "Record Screen…", "record") }
            menu.addItem(.separator())
        }
        for (title, id) in [("Capture History…","history"),("Open File…","openFile"),("Restore Last Preview","restore"),
                            ("Unlock Floating Screenshots","unlock"),("Shared Links…","links"),("Settings…","settings")] {
            menuItem(menu, title, id)
        }
        if overlay.canTogglePreviewVisibility {
            menuItem(menu, overlay.isPreviewTemporarilyHidden ? "Show Floating Preview" : "Hide Floating Preview", "togglePreview")
        }
        if LocalDiagnostics.shared.enabled {
            menuItem(menu, "Show Diagnostic Logs…", "diagnostics")
        }
        menu.addItem(.separator())
        menuItem(menu, "Quit Framebar", "quit", key: "q")
    }

    private func menuItem(_ menu: NSMenu, _ title: String, _ id: String, key: String = "") {
        let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: key)
        item.target = self; item.representedObject = id
        menu.addItem(item)
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { perform(id) }
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let contextClick = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if !activities.canOpenTools || contextClick || !recovery.files.isEmpty {
            captureBar.hideForFramebarWindow()
            menuNeedsUpdate(statusMenu)
            statusMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
        } else {
            perform("bar")
        }
    }

    private func presentStudio(notice: String? = nil) {
        captureBar.hideForFramebarWindow()
        if studio == nil { studio = StudioController(activities: activities) { [weak self] in self?.perform($0) } }
        studio?.refresh(latest: library.latest, notice: notice)
        studio?.present()
    }

    private func showPreferences(blockedBy permission: CapturePermission? = nil, recoveryFolder: URL? = nil) {
        captureBar.hideForFramebarWindow()
        if prefs == nil {
            prefs = PreferencesController { [weak self] in
                guard let self else { return }
                self.shortcuts.reload()
                self.applySelectionPreferences()
                self.overlay.preferencesChanged()
                self.library.prune()
                self.studio?.refresh(latest: self.library.latest, notice: nil)
            }
        }
        prefs?.present(blockedBy: permission, recoveryFolder: recoveryFolder)
    }

    private func applySelectionPreferences() {
        let d = UserDefaults.standard
        let width = max(1, min(32768, d.integer(forKey: "areaWidth")))
        let height = max(1, min(32768, d.integer(forKey: "areaHeight")))
        switch d.string(forKey: "areaPreset") {
        case "fixed": CaptureEngine.areaPreset = .fixed(width: width, height: height)
        case "aspect": CaptureEngine.areaPreset = .aspect(width: width, height: height)
        default: CaptureEngine.areaPreset = .free
        }
    }

    func perform(_ id: String) {
        switch id {
        case "diagnostics" where LocalDiagnostics.shared.enabled:
            LocalDiagnostics.shared.flush()
            NSWorkspace.shared.open(LocalDiagnostics.shared.directory)
        case "hideBar": captureBar.dismiss()
        case "quit": NSApp.terminate(nil)
        case "cancel": cancelActivity()
        case "cancelRecording": if recorder.isBusy { recorder.cancel() }
        case "stop": if activities.recording == .recording { recorder.stop() }
        case "studio": if activities.canOpenTools { presentStudio() }
        case "bar": if activities.canOpenTools { studio?.window?.orderOut(nil); captureBar.present() }
        case "settings": showPreferences()
        case "history":
            captureBar.hideForFramebarWindow()
            library.showHistory(onOpen: { [weak self] in self?.openDocument($0) },
                                onShare: { [weak self] in self?.shareCapture($0, expected: $1) },
                                onPin: { [weak self] in self?.overlay.pin($0) },
                                onPreview: { [weak self] in _ = self?.overlay.restore($0) })
        case "restore":
            if !overlay.restore(fallback: library.latest) { presentStudio(notice: "No saved capture is available to preview.") }
        case "togglePreview":
            if !overlay.togglePreviewVisibility(fallback: library.latest) { presentStudio(notice: "No saved capture is available to preview.") }
        case "links":
            captureBar.hideForFramebarWindow()
            sharing.showLinks()
        case "unlock": overlay.unlockPins()
        case "openFile": chooseFile()
        case "lastOpen": if let latest = library.latest { openDocument(latest) }
        case "record" where activities.recording == .recording: recorder.stop()
        case "timer3", "timer5", "timer10": beginActivity("area", delayOverride: Int(id.dropFirst(5)))
        case "record","scroll","area","window","screen","lastArea","ocrArea": beginActivity(id)
        default: break
        }
    }

    private func beginActivity(_ id: String, delayOverride: Int? = nil) {
        guard !waitingForRecorderToQuit, activities.begin(id) else { NSSound.beep(); return }
        // Pin the intended window or display before dismissing the bar changes focus.
        let mode: StillMode
        switch id {
        case "window":
            mode = .window(captureBar.window?.isVisible == true ? captureBar.windowTarget : frontWindowTarget())
        case "screen": mode = .screen
        case "lastArea": mode = .lastArea
        default: mode = .area
        }
        textFeedback?.cancel()
        setCaptureStatus("")
        applySelectionPreferences()
        let origin = CaptureOrigin(studio: studio?.window?.isVisible == true, bar: captureBar.window?.isVisible == true)
        studio?.window?.orderOut(nil)
        prefs?.window?.orderOut(nil)
        overlay.hide()
        if id == "record" {
            recordingOrigin = origin
            updateRecordingIndicator()
            captureBar.hideForFramebarWindow()
            recorder.showOptions()
            return
        }
        captureOrigin = origin
        captureBar.dismiss(playSound: false)
        if id == "scroll" { scrolling.start(); return }
        let d = UserDefaults.standard
        let delay = id == "ocrArea" ? 0 : delayOverride ?? max(0,min(10,d.integer(forKey: "captureDelay")))
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for seconds in (0..<delay).reversed() {
                    setCaptureStatus("\(seconds + 1)")
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                setCaptureStatus("")
                if id != "screen" && id != "window" { try await Task.sleep(nanoseconds: 120_000_000) }
                try Task.checkCancellation()
                let image: NSImage
                if id == "ocrArea" { image = try await CaptureEngine.captureTextRegion() }
                else { image = try await CaptureEngine.capture(mode, cursor: d.bool(forKey: "captureCursor"),
                                                               shadow: d.bool(forKey: "windowShadow")) }
                try Task.checkCancellation()
                if id == "ocrArea" {
                    let text = try await TextRecognition.recognize(image)
                    try Task.checkCancellation()
                    finishActivity()
                    presentRecognition(text)
                } else {
                    finishActivity()
                    sounds.play(.screenshot)
                    receiveImage(image)
                }
            } catch { failedActivity(error) }
        }
    }

    private func cancelActivity() {
        switch activities.capture {
        case "scroll": scrolling.cancel()
        case nil: break
        default: captureTask?.cancel(); CaptureEngine.cancelSelection()
        }
    }

    private func finishActivity() {
        guard activities.capture != nil else { return }
        captureTask = nil
        captureOrigin = nil
        activities.endCapture()
        setCaptureStatus("")
        overlay.endCapture()
    }

    private func failedActivity(_ error: Error) {
        let origin = captureOrigin
        finishActivity()
        guard !waitingForRecorderToQuit else { return }
        handleCaptureError(error, origin: origin)
    }

    private func releaseRecordingSetup() {
        guard recordingOrigin != nil else { return }
        recordingOrigin = nil
        overlay.endCapture()
    }

    private func finishRecording(saved: Bool = false) {
        releaseRecordingSetup()
        clock?.invalidate()
        clock = nil
        recordStarted = nil
        activities.endRecording(saved: saved)
        updateRecordingIndicator()
        savedNotice?.cancel()
        if saved {
            savedNotice = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                self?.activities.clearSavedNotice()
                self?.updateStatusTitle()
            }
        }
    }

    private func recordingFailed(_ error: Error) {
        let origin = recordingOrigin
        finishRecording()
        if waitingForRecorderToQuit {
            if error is CancellationError { completeDeferredQuit() }
            else {
                waitingForRecorderToQuit = false
                NSApp.reply(toApplicationShouldTerminate: false)
                showError(error)
            }
            return
        }
        handleCaptureError(error, origin: origin)
    }

    private func handleCaptureError(_ error: Error, origin: CaptureOrigin?) {
        guard !isQuitting else { return }
        if origin?.studio == true { presentStudio() }
        if origin?.bar == true { captureBar.present(toggle: false) }
        if !(error is CancellationError) { showError(error) }
    }

    private func completeDeferredQuit() {
        guard waitingForRecorderToQuit else { return }
        waitingForRecorderToQuit = false
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func recordingStateChanged(_ active: Bool) {
        let wasRecording = activities.recording == .recording
        clock?.invalidate(); clock = nil
        recordStarted = active ? Date() : nil
        if active {
            activities.recordingStarted()
            releaseRecordingSetup()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStatusTitle() }
            }
            RunLoop.main.add(timer, forMode: .common)
            clock = timer
        } else {
            activities.recordingStopped()
        }
        if CaptureSounds.shouldPlayRecordingStop(
            wasRecording: wasRecording,
            active: active,
            discarding: recorder.isDiscarding,
            quitting: isQuitting || waitingForRecorderToQuit
        ) {
            sounds.play(.recordingStop)
        }
        updateRecordingIndicator()
    }

    private func updateRecordingIndicator() {
        let active = activities.recording == .recording
        let symbol = active ? "record.circle.fill" : "viewfinder"
        status.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: active ? "Recording" : "Framebar")
        status.button?.contentTintColor = active ? .systemRed : nil
        status.button?.toolTip = active ? "Framebar is recording. Click for capture tools or to stop." :
            "Framebar • Click to capture, right-click for the menu"
        updateStatusTitle()
    }

    private func setCaptureStatus(_ text: String) {
        captureStatus = text
        updateStatusTitle()
    }

    private func updateStatusTitle() {
        var labels = [String]()
        if let start = recordStarted {
            let seconds = max(0, Int(Date().timeIntervalSince(start)))
            labels.append(String(format: "%d:%02d", seconds / 60, seconds % 60))
        } else if let saving = activities.menuSavingTitle {
            labels.append(saving)
        }
        if !captureStatus.isEmpty { labels.append(captureStatus) }
        status.button?.title = labels.isEmpty ? "" : " " + labels.joined(separator: " · ")
    }

    @discardableResult private func receiveImage(_ image: NSImage, fromEditor: Bool = false) -> Bool {
        do {
            try received(library.store(image: image), focusPreview: !fromEditor)
            return true
        }
        catch {
            if let stored = try? recovery.preserve(image) { return recover(stored, error: error) }
            // A full disk can prevent even a recovery copy. Keep the pixels in an
            // editor so the user can export to another disk without recapturing.
            if !fromEditor {
                let editor = ImageEditorController(image: image, startsUnsaved: true) { [weak self] in
                    self?.receiveImage($0, fromEditor: true) ?? false
                }
                track(editor)
            }
            let alert = NSAlert(error: error)
            alert.informativeText += "\nThe screenshot is open in the editor. Choose Project → Save Flattened PNG to save it to another location."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return false
        }
    }

    private func receiveMovie(_ url: URL, progress: MovieProgress, fromEditor: Bool = false) async throws -> Bool {
        do {
            let stored = try await library.store(movieAt: url, progress: progress)
            LocalDiagnostics.shared.record(.movieImported)
            recovery.removeOwnedMovieFolder(url)
            received(stored, showPreview: fromEditor)
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            LocalDiagnostics.shared.record(.movieImportFailed, error: error)
            let preserved = recovery.preserve(url)
            if fromEditor {
                showError(error)
                return false
            }
            if let preserved {
                return await recoverMovie(preserved, error: error, progress: progress)
            }
            showError(error)
            return false
        }
    }

    @objc private func recoverAction(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        Task { await recoverMovie(url, error: nil, progress: .silent) }
    }

    @objc private func revealRecordingSources(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? URL,
              CameraSourceRecovery.shared.folders.contains(folder) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    @discardableResult private func recoverMovie(_ url: URL, error: Error?, progress: MovieProgress) async -> Bool {
        guard recovery.hasClickData(url) else { return recover(url, error: error) }
        let key = url.standardizedFileURL.resolvingSymlinksInPath()
        guard recoveringMovies.insert(key).inserted else { return false }
        defer { recoveringMovies.remove(key) }
        captureBar.hideForFramebarWindow()
        let alert = NSAlert()
        alert.messageText = "Recover your recording"
        alert.informativeText = [error?.localizedDescription,
            "Restore to History to keep Follow clicks. Saving a video copy leaves the original and its click data available here."
        ].compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: "Restore to History")
        alert.addButton(withTitle: "Save Video Copy…")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            do {
                let stored = try await recovery.restoreMovie(url, to: library, progress: progress)
                received(stored)
                return true
            } catch { showError(error); return false }
        case .alertSecondButtonReturn: return saveCopy(url)
        default: return false
        }
    }

    @discardableResult private func recover(_ url: URL, error: Error?) -> Bool {
        captureBar.hideForFramebarWindow()
        let alert = NSAlert()
        alert.messageText = "Recover your capture"
        alert.informativeText = [error?.localizedDescription, "Save a copy or retry from the Framebar menu later."].compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: "Save As…"); alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, saveCopy(url) else { return false }
        recovery.resolved(url)
        return true
    }

    private func received(_ url: URL, showPreview: Bool = false, focusPreview: Bool = false) {
        let copied = CaptureCopy.copyAutomatically(url, to: .general, defaults: .standard, sounds: sounds)
        studio?.refresh(latest: url, notice: nil)
        // Leave the previous app ready for Command-V after a successful copy.
        overlay.present(url, explicitlyRequested: showPreview, focus: focusPreview && !copied)
    }

    private func fileAction(_ id: String, _ url: URL) {
        switch id {
        case "open": openDocument(url)
        case "pin": overlay.pin(url)
        case "share": shareCapture(url)
        case "cancelShare": sharing.cancel(for: url)
        case "copyLink": sharing.copyCurrent(for: url)
        case "save": saveCopy(url)
        case "copy", "copyFromKeyboard":
            if CaptureCopy.copyToPasteboard(url, to: .general) {
                sounds.play(.copy)
            }
        case "ocr":
            Task {
                do {
                    let image = try FramebarImageInput.still(at: url)
                    presentRecognition(try await TextRecognition.recognize(image))
                } catch { showError(error) }
            }
        default: break
        }
    }

    private func shareCapture(_ url: URL, expected: SharingFileVersion? = nil) {
        guard let card = overlay.showShareCard(for: url), !card.linkState.inProgress else { return }
        guard let version = SharingFileVersion.read(url) else {
            overlay.updateLink(.failed(LinkSharingError.capture.localizedDescription), for: card)
            return
        }
        guard card.version == version, expected == nil || expected == version else {
            overlay.refreshMedia(card)
            overlay.updateLink(.failed(LinkSharingError.changed.localizedDescription), for: card)
            return
        }
        sharing.share(url, expected: version) { [weak self, weak card] state in
            guard let self, let card else { return }
            if case .failed = state, card.version != SharingFileVersion.read(url) { self.overlay.refreshMedia(card) }
            self.overlay.updateLink(state, for: card)
        }
    }

    private func presentRecognition(_ text: String) {
        if !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        let notice = text.isEmpty ? "No text or QR code found" : "Text copied"
        studio?.refresh(latest: library.latest, notice: notice)
        guard activities.canOpenTools else { return }
        textFeedback?.cancel()
        setCaptureStatus(notice)
        textFeedback = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            guard let self, self.activities.canOpenTools else { return }
            self.setCaptureStatus("")
        }
    }

    private func chooseFile() {
        captureBar.hideForFramebarWindow()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png,.jpeg,.heic,.tiff,.gif,.mpeg4Movie,.quickTimeMovie,
                                     UTType(filenameExtension: "snapedit") ?? .data]
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openDocument(url)
    }

    private func openDocument(_ url: URL) {
        guard url.isFileURL else { return }
        captureBar.hideForFramebarWindow()
        let imageResult: (NSImage) -> Bool = { [weak self] in self?.receiveImage($0, fromEditor: true) ?? false }
        do {
            let controller: NSWindowController
            switch url.pathExtension.lowercased() {
            case "mp4","mov","m4v":
                controller = VideoEditorController(url: url) { [weak self] file, progress in
                    try await self?.receiveMovie(file, progress: progress, fromEditor: true) ?? false
                }
            case "snapedit": controller = try ImageEditorController(projectURL: url, onExport: imageResult)
            case "gif": controller = try AnimationPreview(url: url)
            default:
                let img = try FramebarImageInput.still(at: url)
                controller = ImageEditorController(image: img, onExport: imageResult)
            }
            track(controller)
        } catch { showError(error) }
    }

    private func track(_ controller: NSWindowController) {
        guard let window = controller.window else { return }
        captureBar.hideForFramebarWindow()
        editors.append(controller)
        let id = ObjectIdentifier(controller)
        closeObservers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak controller] _ in
            Task { @MainActor in
                guard let self, let controller else { return }
                self.editors.removeAll { $0 === controller }
                if let observer = self.closeObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil); window.makeKeyAndOrderFront(nil)
    }

    @discardableResult private func saveCopy(_ source: URL) -> Bool {
        captureBar.hideForFramebarWindow()
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: source.pathExtension) { panel.allowedContentTypes = [type] }
        panel.nameFieldStringValue = source.lastPathComponent
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let dest = panel.url else { return false }
        guard dest.standardizedFileURL != source.standardizedFileURL else { return false }
        do { try CaptureCopy.write(source, to: dest); return true } catch { showError(error); return false }
    }

    private func showError(_ error: Error) {
        LocalDiagnostics.shared.record(.appError, error: error)
        if let permission = CapturePermission.blocked(by: error) {
            if permission == .screen { CapturePermissions.shared.screenCaptureWasDenied() }
            showPreferences(blockedBy: permission, recoveryFolder: (error as? RecordingRecoveryError)?.folder)
            return
        }
        if let recoveryError = error as? RecordingRecoveryError {
            let prompt = NSAlert()
            prompt.messageText = recoveryError.localizedDescription
            prompt.informativeText = recoveryError.recoverySuggestion ?? recoveryError.folder.path
            if CameraSourceRecovery.shared.folders.contains(recoveryError.folder) {
                prompt.informativeText += "\nYou can find these sources again from Framebar’s menu by right-clicking its menu-bar icon."
            }
            prompt.addButton(withTitle: "Show Recovery Folder")
            prompt.addButton(withTitle: "Close")
            NSApp.activate(ignoringOtherApps: true)
            if prompt.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([recoveryError.folder])
            }
            return
        }
        let alert = NSAlert(error: error)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

enum CaptureCopy {
    @MainActor static func copyAutomatically(_ url: URL, to board: NSPasteboard,
                                            defaults: UserDefaults, sounds: CaptureSounds) -> Bool {
        guard defaults.bool(forKey: "autoCopy"), url.pathExtension.lowercased() == "png",
              copyToPasteboard(url, to: board) else { return false }
        sounds.confirmAutomaticCopy()
        return true
    }

    @MainActor static func copyToPasteboard(_ url: URL, to board: NSPasteboard) -> Bool {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return false }
        switch url.pathExtension.lowercased() {
        case "png":
            guard let bytes = try? Data(contentsOf: url), !bytes.isEmpty else { return false }
            board.clearContents()
            return board.setData(bytes, forType: .png)
        case "jpg", "jpeg", "heic":
            guard let image = try? FramebarImageInput.still(at: url) else { return false }
            board.clearContents()
            return board.writeObjects([image])
        default:
            board.clearContents()
            return board.writeObjects([url as NSURL])
        }
    }

    static func write(_ source: URL, to dest: URL) throws {
        let fm = FileManager.default
        if source.standardizedFileURL == dest.standardizedFileURL { return }
        if !fm.fileExists(atPath: dest.path) { try fm.copyItem(at: source, to: dest); return }
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dest, create: true)
        defer { try? fm.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent("capture")
        try fm.copyItem(at: source, to: copy)
        _ = try fm.replaceItemAt(dest, withItemAt: copy)
    }
}

@MainActor
private final class AnimationPreview: NSWindowController {
    init(url: URL) throws {
        let image = try FramebarImageInput.animatedGIF(at: url)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                              styleMask: [.titled,.closable,.resizable,.miniaturizable], backing: .buffered, defer: false)
        let view = NSImageView()
        view.animates = true; view.imageScaling = .scaleProportionallyUpOrDown; view.image = image
        window.contentView = view; window.title = "GIF Preview"; window.center(); window.isReleasedWhenClosed = false
        super.init(window: window)
    }
    required init?(coder: NSCoder) { nil }
}
