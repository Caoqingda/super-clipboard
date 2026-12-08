import AppKit
import UniformTypeIdentifiers

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class ActionItem: NSMenuItem {
    private let performAction: () -> Void
    init(_ name: String, _ body: @escaping () -> Void) {
        performAction = body
        super.init(title: name, action: #selector(runAction), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("unsupported") }
    @objc private func runAction() { performAction() }
}

final class PinImageWindowController: NSWindowController, NSWindowDelegate {
    var didClose: () -> Void = {}
    init(url: URL) throws {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
            throw ClipError("图片无法打开")
        }
        let frame =
            (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1024, height: 768)
        let scale = min(1, frame.width * 0.55 / image.size.width, frame.height * 0.65 / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let p = KeyPanel(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.title = "屏幕贴图"
        super.init(window: p)
        let content = PinSurface(image: image, url: url, frame: NSRect(origin: .zero, size: size))
        p.contentView = content
        p.delegate = self
        p.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
        p.initialFirstResponder = content
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(content)
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    func windowWillClose(_ notification: Notification) { didClose() }
}

private final class PointerButton: NSButton {
    private var tracking: NSTrackingArea?
    private var inside = false
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        guard !inside else { return }
        inside = true
        PointerCursorTracker.shared.enter()
    }
    override func mouseExited(with event: NSEvent) {
        guard inside else { return }
        inside = false
        PointerCursorTracker.shared.leave()
    }
    override func cursorUpdate(with event: NSEvent) {
        if inside { NSCursor.pointingHand.set() }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, inside {
            inside = false
            PointerCursorTracker.shared.leave()
        }
        super.viewWillMove(toWindow: newWindow)
    }
}

private final class PinSurface: NSView {
    let image: NSImage
    let url: URL
    let closeButton = PointerButton()
    var tracking: NSTrackingArea?
    init(image: NSImage, url: URL, frame: NSRect) {
        self.image = image
        self.url = url
        super.init(frame: frame)
        closeButton.title = ""
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭贴图")
        closeButton.isBordered = false
        closeButton.bezelStyle = .circular
        closeButton.contentTintColor = .white
        closeButton.wantsLayer = true
        closeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        closeButton.layer?.cornerRadius = 12
        closeButton.target = self
        closeButton.action = #selector(closePin)
        closeButton.isHidden = true
        addSubview(closeButton)
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    override func draw(_ dirtyRect: NSRect) { image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1) }
    override func layout() {
        super.layout()
        closeButton.frame = NSRect(x: bounds.maxX - 30, y: bounds.maxY - 30, width: 24, height: 24)
    }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { closePin() } else { window?.performDrag(with: event) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { closePin() } else { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { closePin() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { closeButton.isHidden = false }
    override func mouseExited(with event: NSEvent) { closeButton.isHidden = true }
    override func scrollWheel(with event: NSEvent) {
        guard let window else { return }
        let f = window.frame
        let dim = max(f.width, f.height)
        let factor = exp(max(-1, min(1, event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.009 : 0.08))))
        let ratio = min(5000, max(56, dim * factor)) / dim
        let pos = window.convertPoint(toScreen: event.locationInWindow)
        let rect = NSRect(
            x: pos.x - (pos.x - f.minX) * ratio, y: pos.y - (pos.y - f.minY) * ratio, width: f.width * ratio,
            height: f.height * ratio)
        window.setFrame(rect, display: true)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        let opacity = NSMenu()
        for percent in [100, 85, 70, 50] {
            let item = ActionItem("\(percent)%") { [weak self] in self?.window?.alphaValue = CGFloat(percent) / 100 }
            item.state = Int(((window?.alphaValue ?? 1) * 100).rounded()) == percent ? .on : .off
            opacity.addItem(item)
        }
        let parent = NSMenuItem(title: "不透明度", action: nil, keyEquivalent: "")
        parent.submenu = opacity
        m.addItem(parent)
        m.addItem(ActionItem("复制图片") { [weak self] in self?.usePNG(save: false) })
        m.addItem(ActionItem("另存为…") { [weak self] in self?.usePNG(save: true) })
        m.addItem(.separator())
        m.addItem(ActionItem("关闭贴图") { [weak self] in self?.closePin() })
        return m
    }
    private func usePNG(save: Bool) {
        do {
            let data: Data
            if FileManager.default.fileExists(atPath: url.path) {
                data = try Data(contentsOf: url)
            } else {
                guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw ClipError("图片无法读取")
                }
                data = try QRCodeHelper.png(cg)
            }
            if save {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.png]
                panel.nameFieldStringValue = "屏幕贴图.png"
                if panel.runModal() == .OK, let target = panel.url { try data.write(to: target, options: .atomic) }
            } else {
                let item = NSPasteboardItem()
                item.setData(data, forType: .png)
                _ = PasteEngine.write([item])
            }
        } catch { HUD.shared.show(error.localizedDescription) }
    }
    @objc private func closePin() { window?.close() }
}
