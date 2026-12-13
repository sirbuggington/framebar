import AppKit
import UniformTypeIdentifiers

private final class EditorFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class ImageEditorController: NSWindowController, NSWindowDelegate {
    private struct Revision {
        var sheet: EditorSheet
        var token = UUID()
    }
    private let canvas = EditorCanvas()
    private let onExport: (NSImage) -> Bool
    private var current: Revision?
    private var earlier: [Revision] = []
    private var later: [Revision] = []
    private var savedToken: UUID?
    private var exportedRevisions = Set<UUID>()
    private var projectURL: URL?
    private var dirty: Bool {
        guard let token = current?.token, token != savedToken else { return false }
        return projectURL != nil || !exportedRevisions.contains(token)
    }
    private var activeInk = EditorInk.palette[0].1
    private var selectedMark: EditorMark? {
        guard canvas.tool == .select, let id = canvas.selected else { return nil }
        return current?.sheet.marks.first { $0.id == id }
    }
    private var shownInk: EditorInk { selectedMark?.ink ?? activeInk }
    private var defaultWeightSegment = 1
    private let strokeLabel = NSTextField(labelWithString: "Stroke size")
    private var customPaddingItem: NSMenuItem?
    private let colorOptions = NSPopUpButton(frame: .zero, pullsDown: true)
    private static let favoriteKey = "FramebarEditorFavoriteColors"
    private let textRow = NSStackView()
    private let textStyles = NSPopUpButton()
    private let curveStyles = NSPopUpButton()
    private let smoothControl = NSButton(checkboxWithTitle: "Smooth pencil strokes", target: nil, action: nil)
    private let cropRow = NSStackView()
    private let cropStyles = NSPopUpButton()
    private let snapControl = NSButton(checkboxWithTitle: "Snap to image edges", target: nil, action: nil)
    private var newTextStyle = EditorTextStyle.plain
    private var newArrowBend = EditorArrowBend.straight
    private var newPencilSmooth = true
    private let lineSnapControl = NSButton(checkboxWithTitle: "Match text line height", target: nil, action: nil)
    private let randomMosaicControl = NSButton(checkboxWithTitle: "Vary mosaic blocks", target: nil, action: nil)
    private var newRandomMosaic = false
    private let highlightQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private struct HighlightSession {
        var request = UUID()
        let source: UUID
        var lines: [CGRect]?
        var pendingMark: UUID?
        var pendingRevision: UUID?
    }
    private var highlightSession: HighlightSession?
    var cropRatio: CGFloat? { EditorAspect.allCases[max(0, cropStyles.indexOfSelectedItem)].ratio }
    var cropSnapping: Bool { snapControl.state == .on }
    private let balanceButton = NSButton()
    private var toolButtons: [EditorTool: NSButton] = [:]
    private var swatches: [NSButton] = []
    private let weightControl = NSSegmentedControl(labels: ["Fine", "Regular", "Bold"], trackingMode: .selectOne, target: nil, action: nil)
    private let backdropControl = NSPopUpButton()
    private let paddingControl = NSPopUpButton()
    private let aspectControl = NSPopUpButton()
    private let alignmentControl = NSPopUpButton()
    private let framePresets = NSPopUpButton(frame: .zero, pullsDown: true)
    private let shapeRow = NSStackView()
    private let shapeStyle = NSPopUpButton()
    private let arrowRow = NSStackView()
    private let arrowStyle = NSPopUpButton()
    private var shapeFilled = false
    private var arrowHead = EditorArrowHead.open
    private let toolName = NSTextField(labelWithString: "")
    private let toolHelp = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let undoButton = NSButton()
    private let redoButton = NSButton()
    private let exportButton = NSButton()
    private let copyButton = NSButton()

    init(image: NSImage, startsUnsaved: Bool = false, onExport: @escaping (NSImage) -> Bool) {
        self.onExport = onExport
        let imageSheet = try? EditorSheet(base: EditorRaster(nsImage: image))
        self.current = imageSheet.map { Revision(sheet: $0) }
        super.init(window: Self.makeWindow())
        if !startsUnsaved { savedToken = current?.token }
        finishSetup()
        if imageSheet == nil { status.stringValue = EditorFailure.badImage.rawValue }
    }

    init(projectURL: URL, onExport: @escaping (NSImage) -> Bool) throws {
        self.onExport = onExport
        self.current = Revision(sheet: try Self.readProject(projectURL))
        self.projectURL = projectURL
        super.init(window: Self.makeWindow())
        savedToken = current?.token
        finishSetup()
    }

    required init?(coder: NSCoder) { fatalError("Use an image or project URL.") }

    static let projectExtension = "snapedit"
    private static var projectType: UTType {
        UTType(filenameExtension: projectExtension, conformingTo: .data) ?? .data
    }
    static func readProject(_ url: URL) throws -> EditorSheet {
        let data = try FramebarImageInput.fileData(at: url, limit: 512 * 1024 * 1024 - 1, tooLarge: .projectTooLarge)
        try EditorProjectBudget.preflight(data)
        let document = try PropertyListDecoder().decode(EditorSheet.self, from: data)
        try document.validate()
        return document
    }
    static func writeProject(_ sheet: EditorSheet, to url: URL) throws {
        try sheet.validate()
        let coder = PropertyListEncoder()
        coder.outputFormat = .binary
        let data = try coder.encode(sheet)
        guard data.count < 512 * 1024 * 1024 else { throw EditorFailure.projectTooLarge }
        try data.write(to: url, options: .atomic)
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 790, height: 490)
        window.title = "Image Editor"
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("ScreenshotImageEditor")
        window.center()
        return window
    }
    private func finishSetup() {
        guard let window, let root = window.contentView else { return }
        let openingSize = root.bounds.size
        window.delegate = self
        canvas.owner = self
        let toolbar = NSStackView()
        toolbar.orientation = .horizontal; toolbar.spacing = 8
        toolbar.alignment = .centerY
        toolbar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let project = menuButton("Project", symbol: "doc", items: [
            ("Open Project…", #selector(openProject)), ("Save Project", #selector(saveDocument(_:))), ("Save Project As…", #selector(saveProject)),
            ("Save Flattened PNG…", #selector(savePNG))
        ])
        toolbar.addArrangedSubview(project)
        configureIcon(undoButton, symbol: "arrow.uturn.backward", title: "Undo", action: #selector(undoEdit))
        configureIcon(redoButton, symbol: "arrow.uturn.forward", title: "Redo", action: #selector(redoEdit))
        toolbar.addArrangedSubview(undoButton); toolbar.addArrangedSubview(redoButton)
        toolbar.addArrangedSubview(menuButton("Transform", symbol: "crop.rotate", items: [
            ("Crop", #selector(startCrop)), ("Resize…", #selector(resizeImage)),
            ("Rotate Clockwise", #selector(rotateClockwise)), ("Rotate Counterclockwise", #selector(rotateCounterclockwise)),
            ("Flip Horizontally", #selector(flipHorizontal)), ("Flip Vertically", #selector(flipVertical))
        ]))
        toolbar.addArrangedSubview(menuButton("Add image", symbol: "photo.on.rectangle", items: [
            ("Place Image…", #selector(placeImage)), ("Paste Image", #selector(pasteImage)), ("Append to Right…", #selector(appendRight)),
            ("Append Below…", #selector(appendBelow))
        ]))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        toolbar.addArrangedSubview(spacer)
        configureIcon(copyButton, symbol: "doc.on.doc", title: "Copy flattened image", action: #selector(copyFlattened))
        toolbar.addArrangedSubview(copyButton)
        let dragHandle = EditorDragHandle(frame: .zero)
        dragHandle.owner = self
        toolbar.addArrangedSubview(dragHandle)
        dragHandle.widthAnchor.constraint(equalToConstant: 24).isActive = true
        dragHandle.heightAnchor.constraint(equalToConstant: 26).isActive = true
        exportButton.title = "Export Image"; exportButton.bezelStyle = .rounded
        exportButton.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        exportButton.imagePosition = .imageLeading
        exportButton.bezelColor = .controlAccentColor
        exportButton.target = self; exportButton.action = #selector(exportImage)
        exportButton.toolTip = "Export a flattened image with all edits applied"
        toolbar.addArrangedSubview(exportButton)

        let barLine = NSBox(); barLine.boxType = .separator
        let divider = NSBox(); divider.boxType = .separator
        let inspector = makeInspector()
        let statusLine = NSBox(); statusLine.boxType = .separator
        status.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        status.textColor = .secondaryLabelColor
        let statusBar = NSStackView(); statusBar.spacing = 8
        statusBar.addArrangedSubview(status)
        statusBar.addArrangedSubview(NSView())
        let fit = NSButton(title: "Fit", target: self, action: #selector(fitView))
        fit.bezelStyle = .inline; fit.toolTip = "Fit image in window"
        let minus = NSButton(), plus = NSButton()
        configureIcon(minus, symbol: "minus.magnifyingglass", title: "Zoom out", action: #selector(zoomOut))
        configureIcon(plus, symbol: "plus.magnifyingglass", title: "Zoom in", action: #selector(zoomIn))
        [minus,fit,plus].forEach { statusBar.addArrangedSubview($0) }
        for view in [toolbar,barLine,canvas,inspector,divider,statusLine,statusBar] {
            view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14), toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            toolbar.topAnchor.constraint(equalTo: root.topAnchor), toolbar.heightAnchor.constraint(equalToConstant: 46),
            barLine.topAnchor.constraint(equalTo: toolbar.bottomAnchor), barLine.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            barLine.trailingAnchor.constraint(equalTo: root.trailingAnchor), barLine.heightAnchor.constraint(equalToConstant: 1),
            inspector.trailingAnchor.constraint(equalTo: root.trailingAnchor), inspector.widthAnchor.constraint(equalToConstant: 210),
            inspector.topAnchor.constraint(equalTo: barLine.bottomAnchor), inspector.bottomAnchor.constraint(equalTo: statusLine.topAnchor),
            divider.trailingAnchor.constraint(equalTo: inspector.leadingAnchor), divider.topAnchor.constraint(equalTo: inspector.topAnchor),
            divider.bottomAnchor.constraint(equalTo: inspector.bottomAnchor), divider.widthAnchor.constraint(equalToConstant: 1),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor), canvas.topAnchor.constraint(equalTo: barLine.bottomAnchor),
            canvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 300),
            canvas.trailingAnchor.constraint(equalTo: divider.leadingAnchor), canvas.bottomAnchor.constraint(equalTo: statusLine.topAnchor),
            statusLine.leadingAnchor.constraint(equalTo: root.leadingAnchor), statusLine.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusLine.bottomAnchor.constraint(equalTo: statusBar.topAnchor), statusLine.heightAnchor.constraint(equalToConstant: 1),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14), statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            statusBar.heightAnchor.constraint(equalToConstant: 32), statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        choose(.arrow); repaint()
        window.contentMinSize = NSSize(width: 790, height: 490)
        window.setContentSize(NSSize(width: max(790, openingSize.width), height: max(490, openingSize.height)))
        root.layoutSubtreeIfNeeded()
        window.initialFirstResponder = canvas
        window.makeFirstResponder(canvas)
    }

    private func configureIcon(_ button: NSButton, symbol: String, title: String, action: Selector) {
        button.title = ""; button.bezelStyle = .texturedRounded
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageOnly; button.toolTip = title; button.setAccessibilityLabel(title)
        button.target = self; button.action = action
    }

    private func menuButton(_ title: String, symbol: String, items: [(String, Selector)]) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.bezelStyle = .texturedRounded
        button.addItem(withTitle: title)
        button.item(at: 0)?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        for (label, action) in items {
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self; button.menu?.addItem(item)
        }
        button.setAccessibilityLabel(title)
        return button
    }

    private func makeInspector() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        let document = EditorFlippedView()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(stack)
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -14)
        ])
        func heading(_ text: String) {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            stack.addArrangedSubview(label)
        }
        func sectionBreak() {
            let line = NSBox(); line.boxType = .separator
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            stack.setCustomSpacing(12, after: line)
        }
        heading("Annotation tools")
        let tools = EditorTool.allCases.filter { $0 != .image }
        for from in stride(from: 0, to: tools.count, by: 4) {
            let row = NSStackView(); row.spacing = 5
            for t in tools[from..<min(from+4, tools.count)] {
                let button = NSButton()
                configureIcon(button, symbol: t.symbol, title: "\(t.label) (\(t.key.uppercased()))", action: #selector(toolClicked(_:)))
                if button.image == nil { button.title = String(t.label.prefix(2)); button.imagePosition = .noImage }
                button.setButtonType(.pushOnPushOff); button.bezelStyle = .regularSquare
                button.widthAnchor.constraint(equalToConstant: 39).isActive = true
                button.heightAnchor.constraint(equalToConstant: 32).isActive = true
                toolButtons[t] = button; row.addArrangedSubview(button)
            }
            stack.addArrangedSubview(row)
        }
        toolName.font = .systemFont(ofSize: 12, weight: .semibold); stack.addArrangedSubview(toolName)
        toolHelp.font = .systemFont(ofSize: 11); toolHelp.textColor = .secondaryLabelColor
        stack.addArrangedSubview(toolHelp); toolHelp.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sectionBreak(); heading("Color")
        let colors = NSStackView(); colors.spacing = 4
        for (index, item) in EditorInk.palette.enumerated() {
            let button = NSButton(title: "", target: self, action: #selector(inkClicked(_:)))
            button.tag = index; button.isBordered = false; button.imagePosition = .imageOnly
            button.toolTip = item.0; button.setAccessibilityLabel(item.0)
            button.widthAnchor.constraint(equalToConstant: 21).isActive = true
            button.heightAnchor.constraint(equalToConstant: 23).isActive = true
            swatches.append(button); colors.addArrangedSubview(button)
        }
        stack.addArrangedSubview(colors)
        colorOptions.setAccessibilityLabel("Color sampler and favorite colors")
        stack.addArrangedSubview(colorOptions)
        colorOptions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        updateSwatches()
        strokeLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        stack.addArrangedSubview(strokeLabel)
        weightControl.selectedSegment = 1; weightControl.controlSize = .small
        weightControl.target = self; weightControl.action = #selector(weightChanged)
        stack.addArrangedSubview(weightControl)
        shapeStyle.addItems(withTitles: ["Outline", "Filled"])
        shapeStyle.setAccessibilityLabel("Shape style"); shapeStyle.target = self; shapeStyle.action = #selector(markStyleChanged(_:))
        shapeRow.addArrangedSubview(NSTextField(labelWithString: "Shape")); shapeRow.addArrangedSubview(shapeStyle)
        stack.addArrangedSubview(shapeRow)
        arrowStyle.addItems(withTitles: EditorArrowHead.allCases.map(\.rawValue))
        arrowStyle.setAccessibilityLabel("Arrowheads"); arrowStyle.target = self; arrowStyle.action = #selector(markStyleChanged(_:))
        arrowRow.orientation = .vertical
        arrowRow.alignment = .leading
        arrowRow.spacing = 3
        arrowRow.addArrangedSubview(NSTextField(labelWithString: "Arrowhead"))
        arrowRow.addArrangedSubview(arrowStyle)
        stack.addArrangedSubview(arrowRow)
        arrowRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        arrowStyle.widthAnchor.constraint(equalTo: arrowRow.widthAnchor).isActive = true
        func toolPopup(_ row: NSStackView, _ popup: NSPopUpButton, label: String, titles: [String], action: Selector?) {
            if row !== arrowRow {
                row.orientation = .vertical; row.alignment = .leading; row.spacing = 3
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            row.addArrangedSubview(NSTextField(labelWithString: label))
            row.addArrangedSubview(popup)
            popup.addItems(withTitles: titles); popup.target = self; popup.action = action
            popup.setAccessibilityLabel(label)
            popup.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        }
        toolPopup(arrowRow, curveStyles, label: "Path", titles: EditorArrowBend.allCases.map(\.rawValue), action: #selector(extraStyleChanged(_:)))
        toolPopup(textRow, textStyles, label: "Text style", titles: EditorTextStyle.allCases.map(\.rawValue), action: #selector(extraStyleChanged(_:)))
        smoothControl.target = self; smoothControl.action = #selector(extraStyleChanged(_:))
        stack.addArrangedSubview(smoothControl)
        lineSnapControl.state = .on
        lineSnapControl.toolTip = "Use local text detection for horizontal strokes. Freehand strokes keep their drawn shape."
        stack.addArrangedSubview(lineSnapControl)
        randomMosaicControl.target = self; randomMosaicControl.action = #selector(extraStyleChanged(_:))
        stack.addArrangedSubview(randomMosaicControl)
        toolPopup(cropRow, cropStyles, label: "Crop ratio", titles: EditorAspect.allCases.map { $0 == .fit ? "Freeform" : $0.rawValue }, action: nil)
        snapControl.state = .on; cropRow.addArrangedSubview(snapControl)
        sectionBreak(); heading("Background")
        for style in EditorBackdrop.allCases {
            backdropControl.addItem(withTitle: style.rawValue)
            if style != .original && style != .clear && style != .photo {
                let colors = style.gradient
                backdropControl.lastItem?.image = NSImage(size: NSSize(width: 16, height: 12), flipped: false) { rect in
                    let patch = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
                    NSGradient(colors: colors)?.draw(in: patch, angle: -35)
                    return true
                }
            }
        }
        backdropControl.target = self; backdropControl.action = #selector(backdropChanged)
        backdropControl.setAccessibilityLabel("Background preset")
        stack.addArrangedSubview(backdropControl); backdropControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let padRow = NSStackView(); padRow.spacing = 9
        padRow.addArrangedSubview(NSTextField(labelWithString: "Padding"))
        for n in [0, 16, 32, 48, 64, 96, 128, 192, 256] {
            paddingControl.addItem(withTitle: "\(n) px"); paddingControl.lastItem?.tag = n
        }
        paddingControl.target = self; paddingControl.action = #selector(frameChanged)
        paddingControl.setAccessibilityLabel("Frame padding"); padRow.addArrangedSubview(paddingControl)
        stack.addArrangedSubview(padRow)
        heading("Canvas ratio")
        aspectControl.addItems(withTitles: EditorAspect.allCases.map(\.rawValue))
        aspectControl.target = self; aspectControl.action = #selector(frameChanged)
        aspectControl.setAccessibilityLabel("Canvas aspect ratio")
        stack.addArrangedSubview(aspectControl); aspectControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        heading("Image alignment")
        alignmentControl.addItems(withTitles: EditorAlignment.allCases.map(\.rawValue))
        alignmentControl.target = self; alignmentControl.action = #selector(frameChanged)
        alignmentControl.setAccessibilityLabel("Image alignment")
        stack.addArrangedSubview(alignmentControl); alignmentControl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        framePresets.setAccessibilityLabel("Named frame presets")
        stack.addArrangedSubview(framePresets); framePresets.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        refreshPresets()
        balanceButton.title = "Auto Balance"; balanceButton.bezelStyle = .rounded
        balanceButton.target = self; balanceButton.action = #selector(autoBalance)
        balanceButton.toolTip = "Trim excess uniform margins and balance the space around the content"
        stack.addArrangedSubview(balanceButton)
        return scroll
    }

    private func updateSwatches() {
        rebuildColorMenu()
        for button in swatches {
            let chosen = EditorInk.palette[button.tag].1.hex == shownInk.hex
            let color = EditorInk.palette[button.tag].1.nsColor
            button.image = NSImage(size: NSSize(width: 21, height: 21), flipped: false) { _ in
                let ring = NSBezierPath(ovalIn: NSRect(x: 1, y: 1, width: 19, height: 19))
                if chosen { NSColor.controlAccentColor.setStroke(); ring.lineWidth = 2; ring.stroke() }
                let dot = NSBezierPath(ovalIn: NSRect(x: 4, y: 4, width: 13, height: 13))
                color.setFill(); dot.fill(); NSColor.gray.withAlphaComponent(0.55).setStroke(); dot.lineWidth = 0.5; dot.stroke()
                return true
            }
            button.setAccessibilityValue(chosen ? "Selected" : "")
        }
    }

    func choose(_ tool: EditorTool) {
        canvas.tool = tool
        if tool != .select { canvas.selected = nil }
        if tool == .highlight && activeInk.hex == EditorInk.palette[0].1.hex { activeInk = EditorInk.palette[1].1; updateSwatches() }
        for (key, button) in toolButtons { button.state = key == tool ? .on : .off }
        toolName.stringValue = tool.label; toolHelp.stringValue = tool.hint
        syncMarkOptions()
        window?.makeFirstResponder(canvas)
    }
    func syncMarkOptions() {
        let mark = selectedMark
        let shownWeight = mark?.weight ?? weightForSegment(defaultWeightSegment)
        let matchedSegment = (0...2).first { abs(weightForSegment($0)-shownWeight) < 0.01 }
        weightControl.selectedSegment = matchedSegment ?? -1
        strokeLabel.stringValue = String(format: "Stroke size · %.2f px", shownWeight)
        updateSwatches()
        let tool = mark?.tool ?? canvas.tool
        shapeRow.isHidden = tool != .rectangle && tool != .ellipse
        arrowRow.isHidden = tool != .arrow
        textRow.isHidden = tool != .text
        smoothControl.isHidden = tool != .pencil
        lineSnapControl.isHidden = canvas.tool != .highlight
        randomMosaicControl.isHidden = tool != .pixelate
        randomMosaicControl.state = (mark.map { $0.randomizedMosaic ?? false } ?? newRandomMosaic) ? .on : .off
        cropRow.isHidden = tool != .crop
        curveStyles.selectItem(withTitle: (mark.map { $0.arrowBend ?? .straight } ?? newArrowBend).rawValue)
        textStyles.selectItem(withTitle: (mark.map { $0.textStyle ?? .plain } ?? newTextStyle).rawValue)
        smoothControl.state = (mark.map { $0.smoothPencil ?? false } ?? newPencilSmooth) ? .on : .off
        shapeStyle.selectItem(at: (mark.map { $0.filled ?? false } ?? shapeFilled) ? 1 : 0)
        arrowStyle.selectItem(withTitle: (mark.map { $0.arrowHead ?? .open } ?? arrowHead).rawValue)
    }
    @objc private func markStyleChanged(_ sender: NSPopUpButton) {
        if sender === shapeStyle {
            shapeFilled = sender.indexOfSelectedItem == 1
            updateSelected { $0.filled = self.shapeFilled }
        } else {
            arrowHead = EditorArrowHead(rawValue: sender.titleOfSelectedItem ?? "") ?? .open
            updateSelected { $0.arrowHead = self.arrowHead }
        }
        window?.makeFirstResponder(canvas)
    }
    @objc private func toolClicked(_ sender: NSButton) { if let t = toolButtons.first(where: { $0.value === sender })?.key { choose(t) } }
    @objc private func extraStyleChanged(_ sender: NSControl) {
        if sender === curveStyles {
            newArrowBend = EditorArrowBend(rawValue: curveStyles.titleOfSelectedItem ?? "") ?? .straight
            updateSelected { $0.arrowBend = self.newArrowBend }
        } else if sender === textStyles {
            newTextStyle = EditorTextStyle(rawValue: textStyles.titleOfSelectedItem ?? "") ?? .plain
            updateSelected { $0.textStyle = self.newTextStyle }
        } else if sender === randomMosaicControl {
            newRandomMosaic = randomMosaicControl.state == .on
            updateSelected {
                $0.randomizedMosaic = self.newRandomMosaic
                if self.newRandomMosaic && $0.mosaicSeed == nil { $0.mosaicSeed = .random(in: 1...UInt32.max) }
            }
        } else {
            newPencilSmooth = smoothControl.state == .on
            updateSelected { $0.smoothPencil = self.newPencilSmooth }
        }
        window?.makeFirstResponder(canvas)
    }
    private func setInk(_ ink: EditorInk) {
        activeInk = ink
        updateSelected { $0.ink = ink }
        updateSwatches()
        window?.makeFirstResponder(canvas)
    }
    @objc private func inkClicked(_ sender: NSButton) { setInk(EditorInk.palette[sender.tag].1) }
    private var favoriteHex: [String] {
        let saved = UserDefaults.standard.stringArray(forKey: Self.favoriteKey) ?? []
        return saved.prefix(24).compactMap { EditorInk.from(hex: $0)?.hex }
    }
    private func rebuildColorMenu() {
        colorOptions.removeAllItems()
        colorOptions.addItem(withTitle: "Color options")
        func chip(_ ink: EditorInk) -> NSImage {
            NSImage(size: NSSize(width: 15, height: 15), flipped: false) { rect in
                let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
                ink.nsColor.setFill(); dot.fill(); NSColor.gray.setStroke(); dot.lineWidth = 0.7; dot.stroke()
                return true
            }
        }
        colorOptions.item(at: 0)?.image = chip(shownInk)
        func item(_ title: String, action: Selector) -> NSMenuItem {
            let result = NSMenuItem(title: title, action: action, keyEquivalent: "")
            result.target = self; colorOptions.menu?.addItem(result); return result
        }
        _ = item("Sample Screen Color…", action: #selector(sampleScreenColor))
        let favorites = favoriteHex
        if favorites.contains(shownInk.hex) { _ = item("Remove " + shownInk.hex + " from Favorites", action: #selector(toggleFavorite)) }
        else if favorites.count < 24 { _ = item("Save " + shownInk.hex + " to Favorites", action: #selector(toggleFavorite)) }
        if !favorites.isEmpty { colorOptions.menu?.addItem(.separator()) }
        for hex in favorites {
            guard let ink = EditorInk.from(hex: hex) else { continue }
            let pick = item(hex, action: #selector(favoriteClicked(_:)))
            pick.image = chip(ink); pick.representedObject = hex
        }
    }
    func windowDidBecomeKey(_ notification: Notification) { rebuildColorMenu() }
    @objc private func sampleScreenColor() {
        let originalMark = canvas.selected, originalTool = canvas.tool, originalRevision = current?.token
        Task { @MainActor [weak self] in
            guard let color = await NSColorSampler().sample()?.usingColorSpace(.sRGB), let self,
                  self.current?.token == originalRevision, self.canvas.selected == originalMark, self.canvas.tool == originalTool else { return }
            func channel(_ value: CGFloat) -> CGFloat { min(1,max(0,value)) }
            self.setInk(.init(r: channel(color.redComponent), g: channel(color.greenComponent), b: channel(color.blueComponent)))
        }
    }
    @objc private func toggleFavorite() {
        var values = favoriteHex
        if let i = values.firstIndex(of: shownInk.hex) { values.remove(at: i) }
        else if values.count < 24 { values.append(shownInk.hex) }
        UserDefaults.standard.set(values, forKey: Self.favoriteKey)
        rebuildColorMenu()
    }
    @objc private func favoriteClicked(_ sender: NSMenuItem) {
        if let hex = sender.representedObject as? String, let ink = EditorInk.from(hex: hex) { setInk(ink) }
    }
    private var weight: CGFloat { weightForSegment(defaultWeightSegment) }
    private func weightForSegment(_ segment: Int) -> CGFloat {
        let multiplier: [CGFloat] = [0.55,1,1.8]
        let s = current?.sheet.size ?? CGSize(width: 1000, height: 1000)
        return max(1, min(18, max(2, min(s.width,s.height)*0.006)) * multiplier[max(0, min(2,segment))])
    }
    @objc private func weightChanged() {
        guard weightControl.selectedSegment >= 0 else { return }
        defaultWeightSegment = weightControl.selectedSegment
        updateSelected { $0.weight = self.weight }
        syncMarkOptions()
        window?.makeFirstResponder(canvas)
    }
    private func updateSelected(_ update: (inout EditorMark) -> Void) {
        guard canvas.tool == .select, let id = canvas.selected, var mark = current?.sheet.marks.first(where: { $0.id == id }) else { return }
        update(&mark); replace(mark)
    }

    private func repaint() {
        canvas.sheet = current?.sheet
        window?.title = projectURL?.deletingPathExtension().lastPathComponent ?? "Image Editor"
        window?.isDocumentEdited = dirty
        undoButton.isEnabled = !earlier.isEmpty; redoButton.isEnabled = !later.isEmpty
        exportButton.isEnabled = current != nil; copyButton.isEnabled = current != nil
        if let s = current?.sheet {
            backdropControl.selectItem(withTitle: s.backdrop.rawValue)
            if let item = customPaddingItem, item.tag != s.padding { paddingControl.menu?.removeItem(item); customPaddingItem = nil }
            if paddingControl.menu?.item(withTag: s.padding) == nil {
                paddingControl.addItem(withTitle: "\(s.padding) px")
                customPaddingItem = paddingControl.lastItem
                customPaddingItem?.tag = s.padding
            }
            paddingControl.selectItem(withTag: s.padding)
            paddingControl.isEnabled = s.backdrop != .original
            aspectControl.selectItem(withTitle: (s.frameAspect ?? .fit).rawValue)
            alignmentControl.selectItem(withTitle: (s.frameAlignment ?? .center).rawValue)
            aspectControl.isEnabled = s.backdrop != .original
            alignmentControl.isEnabled = s.backdrop != .original && (s.frameAspect ?? .fit) != .fit
            syncMarkOptions()
            status.stringValue = "\(Int(s.outputSize.width)) × \(Int(s.outputSize.height)) px    ·    \(s.marks.count) \(s.marks.count == 1 ? "mark" : "marks")"
        }
    }
    private func commit(_ s: EditorSheet) {
        guard EditorSheet.validSize(s.outputSize) && EditorSheet.validSize(s.size) else { showError(EditorFailure.tooLarge); repaint(); return }
        do { _ = try s.workload() }
        catch { showError(error); repaint(); return }
        highlightSession = nil
        if let current { earlier.append(current) }
        if earlier.count > 50 { earlier.removeFirst() }
        exportedRevisions.formIntersection(earlier.map(\.token))
        current = Revision(sheet: s); later.removeAll(); repaint()
    }
    @objc func undoEdit() {
        guard let previous = earlier.popLast(), let current else { return }
        highlightSession = nil
        later.append(current); self.current = previous; canvas.selected = nil; repaint()
    }
    @objc func redoEdit() {
        guard let next = later.popLast(), let current else { return }
        highlightSession = nil
        earlier.append(current); self.current = next; canvas.selected = nil; repaint()
    }
    func newMark(_ tool: EditorTool, points: [CGPoint]) -> EditorMark {
        var mark = EditorMark(tool: tool, points: points, ink: activeInk, weight: weight)
        if tool == .rectangle || tool == .ellipse { mark.filled = shapeFilled }
        if tool == .arrow { mark.arrowHead = arrowHead; mark.arrowBend = newArrowBend }
        if tool == .text { mark.textStyle = newTextStyle }
        if tool == .pencil { mark.smoothPencil = newPencilSmooth }
        if tool == .pixelate && newRandomMosaic { mark.randomizedMosaic = true; mark.mosaicSeed = .random(in: 1...UInt32.max) }
        return mark
    }
    @discardableResult
    func prepareHighlight(near point: CGPoint) -> UUID? {
        highlightQueue.cancelAllOperations()
        highlightSession = nil
        guard lineSnapControl.state == .on, let revision = current, let rendered = canvas.flattenedCG else { return nil }
        let radius = min(180,max(70,weight*10))
        let region = CGRect(x: point.x-400, y: point.y-radius, width: 1000, height: radius*2).integral.intersection(revision.sheet.bounds)
        guard !region.isEmpty else { return nil }
        let origin = revision.sheet.contentOrigin
        let topLeft = CGRect(x: region.minX+origin.x, y: CGFloat(rendered.height)-region.maxY-origin.y, width: region.width, height: region.height)
        guard let patch = rendered.cropping(to: topLeft) else { return nil }
        let session = HighlightSession(source: revision.token)
        highlightSession = session
        highlightQueue.addOperation { [weak self] in
            let lines = EditorHighlightGuide.lines(in: patch, documentRect: region)
            Task { @MainActor [weak self] in self?.receiveHighlightLines(lines, for: session.request) }
        }
        return session.request
    }
    func receiveHighlightLines(_ lines: [CGRect], for request: UUID) {
        guard var session = highlightSession, session.request == request, lineSnapControl.state == .on else { return }
        if current?.token == session.source {
            session.lines = lines
            highlightSession = session
            canvas.needsDisplay = true
            return
        }
        highlightSession = nil
        guard session.pendingRevision == current?.token, let id = session.pendingMark, var s = current?.sheet,
              let i = s.marks.firstIndex(where: { $0.id == id }), !canvas.hasActiveGesture, window?.attachedSheet == nil else { return }
        let original = s.marks[i]
        let fitted = EditorHighlightGuide.fitted(original,to: lines)
        guard fitted.points != original.points || fitted.weight != original.weight else { return }
        s.marks[i] = fitted
        // The detected geometry completes this single gesture; undo returns to
        // the state before the stroke without an extra intermediate undo.
        current = Revision(sheet: s)
        repaint()
    }
    func guidedHighlight(_ mark: EditorMark) -> EditorMark {
        guard lineSnapControl.state == .on, let lines = highlightSession?.lines else { return mark }
        return EditorHighlightGuide.fitted(mark, to: lines)
    }
    func finishHighlight(_ mark: EditorMark) {
        guard var session = highlightSession, session.source == current?.token, lineSnapControl.state == .on else { add(mark); return }
        if let lines = session.lines { add(EditorHighlightGuide.fitted(mark, to: lines)); return }
        add(mark)
        guard current?.sheet.marks.last?.id == mark.id else { return }
        session.pendingRevision = current?.token
        session.pendingMark = mark.id
        highlightSession = session
    }
    func add(_ mark: EditorMark) {
        guard var s = current?.sheet else { return }
        s.marks.append(mark); commit(s)
    }
    func replace(_ mark: EditorMark) {
        guard var s = current?.sheet, let i = s.marks.firstIndex(where: { $0.id == mark.id }) else { return }
        s.marks[i] = mark; commit(s)
    }
    func deleteSelected() {
        guard var s = current?.sheet, let id = canvas.selected, let i = s.marks.firstIndex(where: { $0.id == id }) else { return }
        s.marks.remove(at: i); canvas.selected = nil; commit(s)
    }
    func addNumber(at point: CGPoint) {
        var mark = newMark(.number, points: [point])
        let highest = current?.sheet.marks.filter { $0.tool == .number }.compactMap { Int($0.text) }.max() ?? 0
        mark.text = String(highest < Int.max ? highest+1 : highest); add(mark)
    }
    func editText(at point: CGPoint, existing: EditorMark?) {
        guard let window else { return }
        let alert = NSAlert(); alert.messageText = existing == nil ? "Add text" : "Edit text"
        alert.addButton(withTitle: existing == nil ? "Add" : "Apply"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24)); field.stringValue = existing?.text ?? ""
        field.placeholderString = "Annotation"; alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return }
            var mark = existing ?? self.newMark(.text, points: [point])
            mark.text = field.stringValue
            if existing != nil { self.replace(mark) } else { self.add(mark) }
        }
    }
    @objc private func autoBalance() {
        guard let revision = current, balanceButton.isEnabled else { return }
        var plain = revision.sheet
        plain.backdrop = .original
        guard let pixels = revision.sheet.backdrop == .original ? canvas.flattenedCG : EditorRenderer.render(plain) else { return }
        balanceButton.isEnabled = false
        status.stringValue = "Checking margins…"
        Task { @MainActor [weak self] in
            let region = await Task.detached(priority: .userInitiated) { EditorAutoBalance.balancedCrop(in: pixels) }.value
            guard let self else { return }
            self.balanceButton.isEnabled = true
            guard self.current?.token == revision.token else { return }
            if let region { self.crop(region) }
            else { self.status.stringValue = "No uneven blank margins found" }
        }
    }
    @objc private func startCrop() { choose(.crop) }
    func crop(_ proposed: CGRect) {
        guard var s = current?.sheet else { return }
        let b = proposed.integral.intersection(s.bounds)
        guard !b.isEmpty && b != s.bounds else { return }
        s.clipTo(b)
        s.transform(by: CGAffineTransform(translationX: -b.minX, y: -b.minY), to: b.size)
        canvas.resetView(); choose(.select); commit(s)
    }
    @objc private func rotateClockwise() { rotate(clockwise: true) }
    @objc private func rotateCounterclockwise() { rotate(clockwise: false) }
    private func rotate(clockwise: Bool) {
        guard var s = current?.sheet else { return }
        let w = s.size.width, h = s.size.height
        let t = clockwise ? CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w) : CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        s.transform(by: t, to: CGSize(width: h, height: w)); canvas.resetView(); commit(s)
    }
    @objc private func flipHorizontal() { flip(horizontal: true) }
    @objc private func flipVertical() { flip(horizontal: false) }
    private func flip(horizontal: Bool) {
        guard var s = current?.sheet else { return }
        let t = horizontal ? CGAffineTransform(a: -1,b: 0,c: 0,d: 1,tx: s.size.width,ty: 0) : CGAffineTransform(a: 1,b: 0,c: 0,d: -1,tx: 0,ty: s.size.height)
        s.transform(by: t, to: s.size); commit(s)
    }
    @objc private func resizeImage() {
        guard let window, var s = current?.sheet else { return }
        let alert = NSAlert(); alert.messageText = "Resize image"; alert.informativeText = "Enter a width in pixels. The height scales proportionally."
        alert.addButton(withTitle: "Resize"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24)); field.stringValue = String(Int(s.size.width))
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertFirstButtonReturn else { return }
            guard let width = Int(field.stringValue), (1...32_768).contains(width) else { self.showError(EditorFailure.tooLarge); return }
            let h = max(1, (CGFloat(width)*s.size.height/s.size.width).rounded())
            s.transform(by: CGAffineTransform(scaleX: CGFloat(width)/s.size.width, y: h/s.size.height), to: CGSize(width: CGFloat(width), height: h))
            self.canvas.resetView(); self.commit(s)
        }
    }
    @objc private func backdropChanged() {
        guard backdropControl.titleOfSelectedItem == EditorBackdrop.photo.rawValue else { frameChanged(); return }
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a background photo"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, var s = self.current?.sheet else { return }
            guard answer == .OK, let url = panel.url else { self.repaint(); return }
            do {
                let remaining = try s.workload(excludingBackground: true).remainingPixels
                s.backgroundImage = try FramebarImageInput.raster(at: url, maxPixels: remaining)
                s.backdrop = .photo
                self.commit(s)
            } catch { self.repaint(); self.showError(error) }
        }
    }
    @objc private func frameChanged() {
        guard var s = current?.sheet, let title = backdropControl.titleOfSelectedItem, let style = EditorBackdrop(rawValue: title) else { return }
        s.backdrop = style; s.padding = paddingControl.selectedItem?.tag ?? s.padding
        s.frameAspect = EditorAspect(rawValue: aspectControl.titleOfSelectedItem ?? "") ?? .fit
        s.frameAlignment = EditorAlignment(rawValue: alignmentControl.titleOfSelectedItem ?? "") ?? .center
        if style != .photo { s.backgroundImage = nil }
        commit(s)
    }
    private func refreshPresets() {
        framePresets.removeAllItems()
        framePresets.addItem(withTitle: "Frame presets")
        let save = NSMenuItem(title: "Save Current Frame…", action: #selector(saveFramePreset), keyEquivalent: "")
        save.target = self; framePresets.menu?.addItem(save)
        let files = EditorFramePreset.files()
        if !files.isEmpty { framePresets.menu?.addItem(.separator()) }
        for url in files {
            let item = NSMenuItem(title: url.deletingPathExtension().lastPathComponent, action: #selector(loadFramePreset(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = url
            framePresets.menu?.addItem(item)
        }
    }
    @objc private func loadFramePreset(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL, var s = current?.sheet else { return }
        do { try EditorFramePreset.load(from: url).apply(to: &s); commit(s) }
        catch { showError(error) }
    }
    @objc private func saveFramePreset() {
        guard let window, let s = current?.sheet else { return }
        let preset = EditorFramePreset(sheet: s)
        let alert = NSAlert(); alert.messageText = "Save frame preset"
        alert.informativeText = "Reuse this background, padding, canvas ratio and alignment on another image."
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); field.placeholderString = "Preset name"
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .alertFirstButtonReturn else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 64, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else {
                let invalid = NSError(domain: "Framebar.Editor", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a name of up to 64 characters without slashes, colons or a leading period."])
                self.showError(invalid); return
            }
            let url = EditorFramePreset.folder.appendingPathComponent(name).appendingPathExtension("framepreset")
            if FileManager.default.fileExists(atPath: url.path) {
                let replace = NSAlert(); replace.messageText = "Replace “\(name)”?"
                replace.addButton(withTitle: "Replace"); replace.addButton(withTitle: "Cancel")
                guard replace.runModal() == .alertFirstButtonReturn else { return }
            }
            do { try preset.save(to: url); self.refreshPresets(); self.status.stringValue = "Saved frame preset “\(name)”" }
            catch { self.showError(error) }
        }
    }
    @objc private func placeImage() { insertImage(.place) }
    @objc private func appendRight() { insertImage(.right) }
    @objc private func appendBelow() { insertImage(.below) }
    private enum Placement { case place, right, below }
    private func insertImage(_ placement: Placement) {
        guard let window else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .OK, let url = panel.url else { return }
            do {
                guard let remaining = try self.current?.sheet.workload().remainingPixels else { return }
                let raster = try FramebarImageInput.raster(at: url, maxPixels: remaining)
                self.compose(raster, placement: placement)
            } catch { self.showError(error) }
        }
    }
    static let pasteImageTypes = [UTType.png, .jpeg, .heic, .tiff, .gif, .webP, .bmp].map { NSPasteboard.PasteboardType($0.identifier) }
    @objc func pasteImage() { if !placeImages(from: .general, at: nil) { NSSound.beep() } }

    @discardableResult
    func placeImages(from board: NSPasteboard, at point: CGPoint?) -> Bool {
        guard var s = current?.sheet else { return false }
        do {
            let budget = try s.workload()
            var images = [EditorRaster]()
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                guard urls.count <= 32 else { throw NSError(domain: "Framebar.Editor", code: 2, userInfo: [NSLocalizedDescriptionKey: "Drop up to 32 images at once."]) }
                for url in urls {
                    let raster = try FramebarImageInput.raster(at: url, maxPixels: budget.remainingPixels)
                    try budget.addPixels(raster.cg.width*raster.cg.height)
                    images.append(raster)
                }
            } else {
                guard let type = board.availableType(from: Self.pasteImageTypes), let data = board.data(forType: type) else { return false }
                let checked = try FramebarImageInput.inspect(data)
                images = [EditorRaster(try FramebarImageInput.decode(checked, maxPixels: budget.remainingPixels))]
            }
            let anchor = point ?? CGPoint(x: s.size.width/2, y: s.size.height/2)
            let offset = max(2,min(s.size.width,s.size.height)*0.025)
            var selected: UUID?
            for (index, raster) in images.enumerated() {
                let position = CGPoint(x: anchor.x+CGFloat(index)*offset, y: anchor.y-CGFloat(index)*offset)
                let region = placementRect(for: raster, on: s, at: position)
                var mark = newMark(.image, points: [region.origin, CGPoint(x: region.maxX,y: region.maxY)])
                mark.bitmap = raster
                s.marks.append(mark)
                selected = mark.id
            }
            _ = try s.workload()
            choose(.select); canvas.selected = selected
            commit(s)
            return true
        } catch { showError(error); return false }
    }
    private func placementRect(for raster: EditorRaster, on s: EditorSheet, at point: CGPoint) -> CGRect {
        let w = CGFloat(raster.cg.width), h = CGFloat(raster.cg.height)
        let factor = min(1,min(s.size.width*0.65/w, s.size.height*0.65/h))
        let width = w*factor, height = h*factor
        return CGRect(x: min(max(0,point.x-width/2),s.size.width-width), y: min(max(0,point.y-height/2),s.size.height-height), width: width, height: height)
    }
    func flattenedDrag() -> (provider: NSFilePromiseProvider, preview: NSImage)? {
        highlightSession = nil
        guard let token = current?.token, let cg = canvas.flattenedCG, let data = try? EditorRenderer.png(cg), let preview = canvas.flattened() else { return nil }
        let writer = EditorPromiseWriter(data: data) { [weak self] in self?.acknowledgeFlattenedSave(token) }
        let promise = EditorPNGPromise(fileType: UTType.png.identifier, delegate: writer)
        promise.userInfo = writer
        return (promise,preview)
    }
    private func compose(_ raster: EditorRaster, placement: Placement) {
        guard var s = current?.sheet else { return }
        let w = CGFloat(raster.cg.width), h = CGFloat(raster.cg.height)
        let region: CGRect
        switch placement {
        case .place:
            region = placementRect(for: raster, on: s, at: CGPoint(x: s.size.width/2, y: s.size.height/2))
        case .right, .below:
            let old = s.size
            s.clipTo(s.bounds)
            let combined: CGSize
            let shift: CGPoint
            if placement == .right {
                combined = CGSize(width: old.width+w, height: max(old.height,h))
                shift = CGPoint(x: 0, y: combined.height-old.height)
                region = CGRect(x: old.width, y: combined.height-h, width: w, height: h)
            } else {
                combined = CGSize(width: max(old.width,w), height: old.height+h)
                shift = CGPoint(x: 0, y: h)
                region = CGRect(x: 0, y: 0, width: w, height: h)
            }
            s.transform(by: CGAffineTransform(translationX: shift.x, y: shift.y), to: combined)
        }
        var mark = newMark(.image, points: [region.origin, CGPoint(x: region.maxX, y: region.maxY)])
        mark.bitmap = raster
        s.marks.append(mark)
        choose(.select)
        canvas.selected = mark.id
        canvas.resetView()
        commit(s)
    }
    @objc private func fitView() { canvas.resetView() }
    @objc private func zoomOut() { canvas.zoomBy(0.8) }
    @objc private func zoomIn() { canvas.zoomBy(1.25) }

    private var handlesCanvasMenuActions: Bool {
        guard let window else { return false }
        return window.attachedSheet == nil && !(window.firstResponder is NSText)
    }
    @objc(undo:) private func undoFromMenu(_ sender: Any?) { if handlesCanvasMenuActions { undoEdit() } }
    @objc(redo:) private func redoFromMenu(_ sender: Any?) { if handlesCanvasMenuActions { redoEdit() } }
    @objc(copy:) private func copyFromMenu(_ sender: Any?) { if handlesCanvasMenuActions { copyFlattened() } }
    @objc(paste:) private func pasteFromMenu(_ sender: Any?) { if handlesCanvasMenuActions { pasteImage() } }

    private func acknowledgeFlattenedSave(_ token: UUID) {
        guard projectURL == nil else { return }
        exportedRevisions.insert(token)
        window?.isDocumentEdited = dirty
    }
    @objc private func exportImage() {
        highlightSession = nil
        guard let token = current?.token, let image = canvas.flattened() else { showError(EditorFailure.encode); return }
        if onExport(image) { acknowledgeFlattenedSave(token) }
    }
    @objc func copyFlattened() {
        highlightSession = nil
        guard let image = canvas.flattenedCG, let png = try? EditorRenderer.png(image) else { showError(EditorFailure.encode); return }
        let board = NSPasteboard.general; board.clearContents()
        if board.setData(png, forType: .png) {
            status.stringValue = "Copied flattened image"
            CaptureSounds.shared.play(.copy)
        }
    }
    @objc private func savePNG() {
        highlightSession = nil
        guard let window, let token = current?.token, let cg = canvas.flattenedCG else { return }
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = (projectURL?.deletingPathExtension().lastPathComponent ?? "Edited capture") + ".png"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let data = try EditorRenderer.png(cg)
                try data.write(to: url, options: .atomic)
                self?.acknowledgeFlattenedSave(token)
                self?.status.stringValue = "Saved flattened PNG"
            } catch { self?.showError(error) }
        }
    }
    private func projectSavePanel() -> NSSavePanel {
        let panel = NSSavePanel(); panel.allowedContentTypes = [Self.projectType]
        panel.nameFieldStringValue = projectURL?.lastPathComponent ?? "Edited capture.\(Self.projectExtension)"
        panel.directoryURL = projectURL?.deletingLastPathComponent()
        panel.prompt = "Save Project"; panel.title = "Save Editable Project"
        panel.message = "Editable projects retain original pixels beneath every mark, including redactions and cropped areas. Use Export Image or Save Flattened PNG for sharing."
        return panel
    }
    private func saveCurrentProject(to url: URL) -> Bool {
        highlightSession = nil
        guard let current else { return false }
        do {
            try Self.writeProject(current.sheet, to: url)
            savedToken = current.token; projectURL = url; exportedRevisions.removeAll(); repaint()
            return true
        } catch { showError(error); return false }
    }
    @objc func saveDocument(_ sender: Any?) {
        guard window?.attachedSheet == nil else { return }
        if let projectURL { _ = saveCurrentProject(to: projectURL) }
        else { saveProject() }
    }
    @objc func saveProject() {
        highlightSession = nil
        guard let window, current != nil else { return }
        let panel = projectSavePanel()
        panel.beginSheetModal(for: window) { [weak self] answer in
            if answer == .OK, let url = panel.url { _ = self?.saveCurrentProject(to: url) }
        }
    }
    @objc func openProject() {
        guard let window else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [Self.projectType]; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard let self, answer == .OK, let url = panel.url else { return }
            do {
                let next = Revision(sheet: try Self.readProject(url))
                guard self.confirmDiscardForTermination() else { return }
                self.current = next; self.savedToken = next.token; self.projectURL = url
                self.earlier.removeAll(); self.later.removeAll(); self.exportedRevisions.removeAll()
                self.canvas.resetView(); self.choose(.select)
                self.canvas.selected = nil; self.repaint()
            } catch { self.showError(error) }
        }
    }
    func confirmDiscardForTermination() -> Bool {
        guard dirty else { return true }
        let alert = NSAlert(); alert.messageText = "Save your editable project?"
        alert.informativeText = "You have unsaved edits in “\(window?.title ?? "Image Editor")”."
        alert.addButton(withTitle: projectURL == nil ? "Save Project…" : "Save Project"); alert.addButton(withTitle: "Discard"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let projectURL { return saveCurrentProject(to: projectURL) }
            let panel = projectSavePanel()
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK, let url = panel.url else { return false }
            return saveCurrentProject(to: url)
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmDiscardForTermination() }
    private func showError(_ error: Error) {
        guard let window else { return }
        let alert = NSAlert(error: error); alert.beginSheetModal(for: window)
    }
}
