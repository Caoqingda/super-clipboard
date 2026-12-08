import AppKit
import QuartzCore
import SwiftUI

enum QuickZoomCommand: Equatable {
    case zoomIn
    case zoomOut
    case resetFit
    case actualSize
}

final class QuickPreviewState: ObservableObject {
    @Published var item: ClipboardItem?
    @Published var payload: ClipPayload?
    @Published var image: NSImage?
    @Published var fileImage: NSImage?
    @Published var activeFileIndex = 0 {
        didSet {
            if oldValue != activeFileIndex {
                loadActiveFileImageIfNeeded()
            }
        }
    }
    @Published var prettyJSON = false
    @Published var formattedJSON: String?
    @Published var zoomPercent: Int = 100
    @Published var zoomCommandID: Int = 0
    @Published var zoomCommand: QuickZoomCommand = .resetFit
    @Published var extractingOCR = false
    @Published var failure: String?

    let db: DatabaseManager
    private var loadTask: Task<Void, Never>?
    private var fileImageTask: Task<Void, Never>?

    init(db: DatabaseManager) {
        self.db = db
    }

    func sendZoom(_ command: QuickZoomCommand) {
        zoomCommand = command
        zoomCommandID += 1
    }

    func show(_ item: ClipboardItem) {
        loadTask?.cancel()
        fileImageTask?.cancel()
        self.item = item
        self.payload = nil
        self.image = nil
        self.fileImage = nil
        self.activeFileIndex = 0
        self.prettyJSON = false
        self.formattedJSON = nil
        self.zoomPercent = 100
        self.extractingOCR = false
        self.failure = nil

        let db = self.db
        let id = item.id
        loadTask = Task { @MainActor [weak self] in
            do {
                let result = try await Task.detached(priority: .userInitiated) { () throws -> (ClipPayload, NSImage?, String?) in
                    try Task.checkCancellation()
                    let p = try db.payload(id)
                    try Task.checkCancellation()
                    var img: NSImage?
                    var pretty: String?
                    if p.kind == .image {
                        img = NSImage(contentsOf: db.imageURL(p.hash))
                    } else if p.kind == .text {
                        pretty = Self.prettyJSONIfValid(p.body)
                    }
                    return (p, img, pretty)
                }.value
                guard !Task.isCancelled, let self, self.item?.id == id else { return }
                self.payload = result.0
                self.image = result.1
                self.formattedJSON = result.2
                self.prettyJSON = result.2 != nil
                self.loadActiveFileImageIfNeeded()
            } catch {
                guard !Task.isCancelled, let self, self.item?.id == id else { return }
                self.failure = error.localizedDescription
            }
        }
    }

    private func loadActiveFileImageIfNeeded() {
        fileImageTask?.cancel()
        fileImage = nil
        guard payload?.kind == .file, let path = activeFilePath else { return }
        let url = URL(fileURLWithPath: path)
        fileImageTask = Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                guard case .image(let target) = FilePreviewKind.detect(url: url) else { return nil }
                return NSImage(contentsOf: target)
            }.value
            guard !Task.isCancelled, let self, self.activeFilePath == path else { return }
            self.fileImage = loaded
        }
    }

    func clear() {
        loadTask?.cancel()
        loadTask = nil
        fileImageTask?.cancel()
        fileImageTask = nil
        item = nil
        payload = nil
        image = nil
        fileImage = nil
        formattedJSON = nil
        failure = nil
    }

    var activeFilePath: String? {
        guard let files = payload?.files, !files.isEmpty else { return nil }
        let idx = min(max(0, activeFileIndex), files.count - 1)
        return files[idx]
    }

    var activeZoomableImage: NSImage? {
        if payload?.kind == .image { return image }
        if payload?.kind == .file { return fileImage }
        return nil
    }

    private static func prettyJSONIfValid(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
            || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
            trimmed.utf8.count <= 2 * 1024 * 1024,
            let data = trimmed.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data),
            let prettyData = try? JSONSerialization.data(
                withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
            let out = String(data: prettyData, encoding: .utf8)
        else { return nil }
        return out
    }
}

final class QuickPreviewWindowController: NSObject, NSWindowDelegate {
    let panel: KeyPanel
    let state: QuickPreviewState
    private var monitor: Any?
    var onStep: ((Int) -> ClipboardItem?)?
    var onClose: (() -> Void)?

    init(db: DatabaseManager) {
        self.state = QuickPreviewState(db: db)
        panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = false
        panel.title = "快速预览"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.minSize = NSSize(width: 540, height: 400)
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let hasModifier =
                flags.contains(.command) || flags.contains(.option) || flags.contains(.control)
                || flags.contains(.shift)
            if !hasModifier {
                switch event.keyCode {
                case 49, 53: // Space or Esc
                    self.hide()
                    return nil
                case 125, 124: // Down or Right -> next
                    if let next = self.onStep?(1) { self.state.show(next) }
                    return nil
                case 126, 123: // Up or Left -> previous
                    if let prev = self.onStep?(-1) { self.state.show(prev) }
                    return nil
                case 24, 69: // = / +
                    if self.state.activeZoomableImage != nil {
                        self.state.sendZoom(.zoomIn)
                        return nil
                    }
                case 27, 78: // -
                    if self.state.activeZoomableImage != nil {
                        self.state.sendZoom(.zoomOut)
                        return nil
                    }
                case 29, 82: // 0 -> reset fit
                    if self.state.activeZoomableImage != nil {
                        self.state.sendZoom(.resetFit)
                        return nil
                    }
                default: break
                }
            } else if flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
                switch event.keyCode {
                case 24, 69:
                    if self.state.activeZoomableImage != nil {
                        self.state.sendZoom(.zoomIn)
                        return nil
                    }
                case 27, 78:
                    if self.state.activeZoomableImage != nil {
                        self.state.sendZoom(.zoomOut)
                        return nil
                    }
                case 29, 82:
                    if self.state.activeZoomableImage != nil {
                        self.state.sendZoom(.resetFit)
                        return nil
                    }
                default: break
                }
            }
            return event
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func show(item: ClipboardItem) {
        if !(panel.contentView is GlassPanelSurface) {
            panel.contentView = GlassPanelSurface(
                size: panel.frame.size,
                content: QuickPreviewView(state: state, close: { [weak self] in self?.hide() })
            )
        }
        state.show(item)
        centerOnActiveScreen()
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func hide() {
        guard panel.isVisible else { return }
        PointerCursorTracker.shared.reset()
        state.clear()
        panel.orderOut(nil)
        onClose?()
    }

    private func centerOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let f = screen.visibleFrame
        let w = min(max(panel.frame.width, 760), f.width * 0.86)
        let h = min(max(panel.frame.height, 560), f.height * 0.86)
        panel.setFrame(
            NSRect(x: f.midX - w / 2, y: f.midY - h / 2, width: w, height: h),
            display: true
        )
    }
}

private struct QuickPreviewHeaderDrag: NSViewRepresentable {
    final class Surface: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}
}

private struct ZoomableImageView: NSViewRepresentable {
    let image: NSImage
    let commandID: Int
    let command: QuickZoomCommand
    let onScaleChange: (Int) -> Void

    final class Canvas: NSView {
        private let imageLayer = CALayer()
        private var currentImage: NSImage?
        private var imagePointSize: CGSize = .zero
        private var scale: CGFloat = 1
        private var origin: CGPoint = .zero
        private var fitScale: CGFloat = 1
        private var userTransformed = false
        private var lastDragPoint: NSPoint?
        var lastCommandID = 0
        var onScaleChange: ((Int) -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            imageLayer.contentsGravity = .resize
            imageLayer.magnificationFilter = .trilinear
            imageLayer.minificationFilter = .trilinear
            layer?.addSublayer(imageLayer)
        }

        required init?(coder: NSCoder) { fatalError("unsupported") }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        func setImage(_ img: NSImage) {
            guard currentImage !== img else { return }
            currentImage = img
            let backing = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            if let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                imageLayer.contents = cg
                imageLayer.contentsScale = backing
                imagePointSize = CGSize(width: CGFloat(cg.width) / backing, height: CGFloat(cg.height) / backing)
            } else {
                imageLayer.contents = img
                imagePointSize = img.size
            }
            userTransformed = false
            resetToFit(animated: false)
        }

        override func layout() {
            super.layout()
            recomputeFitScale()
            if !userTransformed {
                resetToFit(animated: false)
            } else {
                clampOrigin()
                applyFrame(animated: false)
            }
        }

        private func recomputeFitScale() {
            guard imagePointSize.width > 0, imagePointSize.height > 0,
                bounds.width > 32, bounds.height > 32
            else {
                fitScale = 1
                return
            }
            let availW = bounds.width - 28
            let availH = bounds.height - 28
            fitScale = min(availW / imagePointSize.width, availH / imagePointSize.height, 1.0)
        }

        private var minScale: CGFloat { min(fitScale * 0.5, 0.15) }
        private var maxScale: CGFloat { max(fitScale * 16, 12.0) }

        func resetToFit(animated: Bool) {
            recomputeFitScale()
            scale = fitScale
            userTransformed = false
            centerImage()
            applyFrame(animated: animated)
            notifyScale()
        }

        func setActualSize(around anchor: NSPoint? = nil) {
            let target: CGFloat = 1.0
            let pt = anchor ?? NSPoint(x: bounds.midX, y: bounds.midY)
            zoom(to: target, around: pt, animated: true)
        }

        func stepZoom(_ factor: CGFloat) {
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            zoom(to: scale * factor, around: center, animated: true)
        }

        private func zoom(to proposed: CGFloat, around point: NSPoint, animated: Bool) {
            guard imagePointSize.width > 0, imagePointSize.height > 0 else { return }
            recomputeFitScale()
            let newScale = min(maxScale, max(minScale, proposed))
            guard abs(newScale - scale) > 0.0001 else { return }
            let imgX = (point.x - origin.x) / scale
            let imgY = (point.y - origin.y) / scale
            scale = newScale
            origin = CGPoint(x: point.x - imgX * newScale, y: point.y - imgY * newScale)
            userTransformed = abs(scale - fitScale) > 0.005
            clampOrigin()
            applyFrame(animated: animated)
            notifyScale()
        }

        private func centerImage() {
            let w = imagePointSize.width * scale
            let h = imagePointSize.height * scale
            origin = CGPoint(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2)
        }

        private func clampOrigin() {
            let w = imagePointSize.width * scale
            let h = imagePointSize.height * scale
            if w <= bounds.width {
                origin.x = (bounds.width - w) / 2
            } else {
                origin.x = min(0, max(bounds.width - w, origin.x))
            }
            if h <= bounds.height {
                origin.y = (bounds.height - h) / 2
            } else {
                origin.y = min(0, max(bounds.height - h, origin.y))
            }
        }

        private func applyFrame(animated: Bool) {
            let rect = CGRect(
                x: origin.x,
                y: origin.y,
                width: imagePointSize.width * scale,
                height: imagePointSize.height * scale
            )
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            if animated { CATransaction.setAnimationDuration(0.14) }
            imageLayer.frame = rect
            CATransaction.commit()
        }

        private func notifyScale() {
            let pct = Int((scale * 100).rounded())
            DispatchQueue.main.async { [weak self] in
                self?.onScaleChange?(pct)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            let cursor = convert(event.locationInWindow, from: nil)
            let rawDelta = event.scrollingDeltaY
            guard abs(rawDelta) > 0.001 else { return }
            let delta = event.hasPreciseScrollingDeltas ? rawDelta * 0.01 : rawDelta * 0.14
            let clamped = max(-0.45, min(0.45, delta))
            let factor = exp(clamped)
            zoom(to: scale * factor, around: cursor, animated: false)
        }

        override func magnify(with event: NSEvent) {
            let cursor = convert(event.locationInWindow, from: nil)
            let factor = max(0.5, min(2.0, 1 + event.magnification))
            zoom(to: scale * factor, around: cursor, animated: false)
        }

        override func mouseDown(with event: NSEvent) {
            let pt = convert(event.locationInWindow, from: nil)
            if event.clickCount == 2 {
                recomputeFitScale()
                if abs(scale - fitScale) < 0.05 {
                    let target = max(1.0, fitScale * 2.2)
                    zoom(to: target, around: pt, animated: true)
                } else {
                    resetToFit(animated: true)
                }
                lastDragPoint = nil
                return
            }
            lastDragPoint = pt
            if scale > fitScale * 1.01 {
                NSCursor.closedHand.push()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let prev = lastDragPoint else { return }
            let cur = convert(event.locationInWindow, from: nil)
            lastDragPoint = cur
            origin.x += cur.x - prev.x
            origin.y += cur.y - prev.y
            userTransformed = true
            clampOrigin()
            applyFrame(animated: false)
        }

        override func mouseUp(with event: NSEvent) {
            if lastDragPoint != nil, scale > fitScale * 1.01 {
                NSCursor.pop()
            }
            lastDragPoint = nil
        }
    }

    func makeNSView(context: Context) -> Canvas {
        let view = Canvas(frame: .zero)
        view.onScaleChange = onScaleChange
        view.setImage(image)
        return view
    }

    func updateNSView(_ view: Canvas, context: Context) {
        view.onScaleChange = onScaleChange
        view.setImage(image)
        if view.lastCommandID != commandID {
            view.lastCommandID = commandID
            switch command {
            case .zoomIn: view.stepZoom(1.25)
            case .zoomOut: view.stepZoom(0.8)
            case .resetFit: view.resetToFit(animated: true)
            case .actualSize: view.setActualSize()
            }
        }
    }
}

private struct QuickPreviewView: View {
    @ObservedObject var state: QuickPreviewState
    let close: () -> Void

    private var titleText: String {
        guard let p = state.payload else { return state.item?.preview ?? "快速预览" }
        switch p.kind {
        case .file:
            if let path = state.activeFilePath { return URL(fileURLWithPath: path).lastPathComponent }
            return "文件预览"
        case .image:
            return "图片预览 · \(p.width) × \(p.height)"
        case .text:
            return state.formattedJSON != nil ? "JSON 预览 · \(p.body.count) 字符" : "文本预览 · \(p.body.count) 字符"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(titleText)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let p = state.payload {
                    toolbarActions(p)
                }
                Button {
                    close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("关闭预览 (Space / Esc)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background { QuickPreviewHeaderDrag().accessibilityHidden(true) }

            PanelHairline()

            Group {
                if let p = state.payload {
                    switch p.kind {
                    case .text:
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: (state.prettyJSON ? state.formattedJSON : nil) ?? p.body)
                                .font(state.formattedJSON != nil ? .system(size: 13, design: .monospaced) : .system(size: 14))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(18)
                        }
                    case .image:
                        VStack(spacing: 0) {
                            if let image = state.image {
                                ZoomableImageView(
                                    image: image,
                                    commandID: state.zoomCommandID,
                                    command: state.zoomCommand,
                                    onScaleChange: { state.zoomPercent = $0 }
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            if !p.qr.isEmpty {
                                HStack {
                                    Image(systemName: "qrcode")
                                    Text(p.qr).lineLimit(2).textSelection(.enabled)
                                    Spacer()
                                    Button("复制") { PasteEngine.copyText(p.qr) }.pointingHand()
                                    if let url = p.qr.webURL { Link("打开", destination: url).pointingHand() }
                                }
                                .padding(10)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                                .padding(12)
                            }
                        }
                    case .file:
                        VStack(alignment: .leading, spacing: 0) {
                            if let path = state.activeFilePath {
                                if let fileImage = state.fileImage {
                                    ZoomableImageView(
                                        image: fileImage,
                                        commandID: state.zoomCommandID,
                                        command: state.zoomCommand,
                                        onScaleChange: { state.zoomPercent = $0 }
                                    )
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                } else {
                                    FilePreviewCanvas(url: URL(fileURLWithPath: path))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                                PanelHairline()
                                VStack(alignment: .leading, spacing: 6) {
                                    if p.files.count > 1 {
                                        ScrollView(.horizontal) {
                                            HStack(spacing: 5) {
                                                ForEach(Array(p.files.enumerated()), id: \.offset) { idx, filePath in
                                                    let selected = idx == min(max(0, state.activeFileIndex), p.files.count - 1)
                                                    Button {
                                                        state.activeFileIndex = idx
                                                    } label: {
                                                        HStack(spacing: 4) {
                                                            Image(nsImage: FileRowVisualCache.shared.icon(path: filePath))
                                                                .resizable()
                                                                .frame(width: 14, height: 14)
                                                            Text(URL(fileURLWithPath: filePath).lastPathComponent)
                                                                .lineLimit(1)
                                                                .truncationMode(.middle)
                                                                .frame(maxWidth: 160)
                                                        }
                                                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                                        .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.75))
                                                        .padding(.horizontal, 8)
                                                        .padding(.vertical, 4)
                                                        .background(
                                                            selected
                                                                ? Color.accentColor.opacity(0.12)
                                                                : Color.primary.opacity(0.045),
                                                            in: Capsule()
                                                        )
                                                        .contentShape(Capsule())
                                                    }
                                                    .buttonStyle(.plain)
                                                    .pointingHand()
                                                }
                                            }
                                        }.scrollIndicators(.hidden)
                                    }
                                    HStack(spacing: 7) {
                                        Image(nsImage: FileRowVisualCache.shared.icon(path: path))
                                            .resizable()
                                            .frame(width: 18, height: 18)
                                        Text(path)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .textSelection(.enabled)
                                            .help(path)
                                        Spacer(minLength: 0)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.primary.opacity(0.02))
                            } else {
                                ContentUnavailableView("无文件路径", systemImage: "doc")
                            }
                        }
                    }
                } else if let failure = state.failure {
                    Text(failure).padding()
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            PanelHairline()
            HStack {
                if state.activeZoomableImage != nil {
                    Text("滚轮以鼠标为中心缩放 · 拖拽平移 · 双击切换 1:1 · ↑/← 上一条 · ↓/→ 下一条 · Space/Esc 关闭")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("↑ / ← 上一条 · ↓ / → 下一条 · Space 或 Esc 关闭")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.02))
        }
        .ignoresSafeArea()
    }

    @ViewBuilder private var zoomControls: some View {
        if state.activeZoomableImage != nil {
            HStack(spacing: 4) {
                Button {
                    state.sendZoom(.zoomOut)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .pointingHand()
                .help("缩小 (-)")
                Button("\(state.zoomPercent)%") {
                    state.sendZoom(.actualSize)
                }
                .monospacedDigit()
                .pointingHand()
                .help("切换到 1:1 原始大小")
                Button {
                    state.sendZoom(.zoomIn)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .pointingHand()
                .help("放大 (+)")
                Button("适应") {
                    state.sendZoom(.resetFit)
                }
                .pointingHand()
                .help("适应窗口 (0)")
            }
        }
    }

    @ViewBuilder private func toolbarActions(_ p: ClipPayload) -> some View {
        HStack(spacing: 6) {
            zoomControls
            switch p.kind {
            case .text:
                if state.formattedJSON != nil {
                    Button {
                        state.prettyJSON.toggle()
                    } label: {
                        Label(state.prettyJSON ? "原文" : "格式化 JSON", systemImage: "curlybraces")
                    }
                    .pointingHand()
                }
                Button {
                    let text = (state.prettyJSON ? state.formattedJSON : nil) ?? p.body
                    PasteEngine.copyText(text)
                    HUD.shared.show("已复制文本")
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                .pointingHand()
            case .image:
                Button {
                    state.extractingOCR = true
                    AppDelegate.shared.extractOCR(forImageHash: p.hash, existingOCR: p.ocr, existingQR: p.qr) {
                        state.extractingOCR = false
                    }
                } label: {
                    Label(state.extractingOCR ? "识别中…" : "提取文字", systemImage: "text.viewfinder")
                }
                .pointingHand(!state.extractingOCR)
                .disabled(state.extractingOCR)
                Button {
                    do { try AppDelegate.shared.pin(p.hash) } catch { HUD.shared.show(error.localizedDescription) }
                } label: {
                    Label("屏幕贴图", systemImage: "pin")
                }
                .pointingHand()
            case .file:
                if let path = state.activeFilePath, FilePreviewKind.isImageFile(path: path),
                    FileManager.default.fileExists(atPath: path)
                {
                    Button {
                        state.extractingOCR = true
                        AppDelegate.shared.extractOCR(forFileURL: URL(fileURLWithPath: path)) {
                            state.extractingOCR = false
                        }
                    } label: {
                        Label(state.extractingOCR ? "识别中…" : "提取文字", systemImage: "text.viewfinder")
                    }
                    .pointingHand(!state.extractingOCR)
                    .disabled(state.extractingOCR)
                }
                if let path = state.activeFilePath, FileManager.default.fileExists(atPath: path) {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    } label: {
                        Label("打开", systemImage: "arrow.up.right.square")
                    }
                    .pointingHand()
                }
                if !p.files.isEmpty {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(p.files.map { URL(fileURLWithPath: $0) })
                    } label: {
                        Label("在 Finder 中显示", systemImage: "folder")
                    }
                    .pointingHand()
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}
