import AppKit
import SwiftUI

enum ClipSheet: Identifiable {
    case groups
    case lanSync
    case qr(ClipPayload)
    case edit(ClipPayload)
    case note(ClipPayload)
    var id: String {
        switch self {
        case .groups: return "groups"
        case .lanSync: return "lanSync"
        case .qr(let p): return "qr" + p.hash
        case .edit(let p): return "edit" + p.hash
        case .note(let p): return "note" + p.hash
        }
    }
}

final class HistoryState: ObservableObject {
    let db: DatabaseManager
    let mini: Bool
    @Published var active = false
    @Published var query = "" { didSet { if oldValue != query { refresh(delay: 0.075) } } }
    @Published var category = Category.all { didSet { if oldValue != category { refresh(selectFirst: true) } } }
    @Published var sourceFilter = SourceFilter.all { didSet { if oldValue != sourceFilter { refresh(selectFirst: true) } } }
    @Published var items: [ClipboardItem] = []
    @Published var count = 0
    @Published var groups: [PinboardGroup] = []
    @Published var selected: Int64?
    @Published var sheet: ClipSheet?
    @Published var multi = false {
        didSet {
            if !multi {
                checked = []
                anchor = nil
                reversedOrder = false
            }
        }
    }
    @Published var checked: [Int64] = []
    @Published var reversedOrder = false
    @Published var separator = "\n"
    private var anchor: Int64?
    @Published var version = 0
    @Published var focus = 0
    @Published var editing = false
    @Published var keyboardSelection = 0
    @Published var scrollTopToken = 0
    var didLoadFirstPage: (() -> Void)?
    var more = false
    private var loading = false
    private var generation = 0
    private var pending: DispatchWorkItem?
    private let reader = DispatchQueue(label: "clipboard.timeline", qos: .userInitiated)
    init(_ db: DatabaseManager, mini: Bool = false) {
        self.db = db
        self.mini = mini
    }
    var current: ClipboardItem? { items.first { $0.id == selected } }
    func refresh(delay: Double = 0, selectFirst: Bool = false) {
        guard active || !mini else { return }
        generation += 1
        pending?.cancel()
        loading = true
        let gen = generation
        let selectionAtRequest = selected
        let query = query
        let category = category
        let source = sourceFilter
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            do {
                let items = try self.db.fetch(query: query, category: category, source: source)
                let count = try self.db.count()
                let groups = try self.db.groups()
                DispatchQueue.main.async {
                    guard self.generation == gen, self.active || !self.mini else { return }
                    self.count = count
                    self.groups = groups
                    if case .group(let board) = self.category, !groups.contains(where: { $0.id == board }) {
                        self.category = .all
                        return
                    }
                    if self.items != items { self.items = items }
                    self.more = items.count == 300
                    self.loading = false
                    if self.active
                        && ((selectFirst && self.selected == selectionAtRequest)
                            || !items.contains(where: { $0.id == self.selected }))
                    {
                        self.selected = items.first?.id
                    }
                    if self.active && selectFirst {
                        self.scrollTopToken += 1
                    }
                    self.version += 1
                    if let ready = self.didLoadFirstPage {
                        self.didLoadFirstPage = nil
                        DispatchQueue.main.async(execute: ready)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    if self.generation == gen {
                        self.loading = false
                        HUD.shared.show(error.localizedDescription)
                    }
                }
            }
        }
        pending = work
        reader.asyncAfter(deadline: .now() + delay, execute: work)
    }
    func loadMore() {
        guard active, more, !loading else { return }
        loading = true
        let gen = generation
        let count = items.count
        let query = query
        let category = category
        let source = sourceFilter
        reader.async {
            do {
                let next = try self.db.fetch(query: query, category: category, source: source, offset: count)
                DispatchQueue.main.async {
                    guard self.active, self.generation == gen else { return }
                    let existing = Set(self.items.map(\.id))
                    self.items.append(contentsOf: next.filter { !existing.contains($0.id) })
                    self.loading = false
                    self.more = next.count == 300
                }
            } catch {
                DispatchQueue.main.async {
                    if self.generation == gen {
                        self.loading = false
                        HUD.shared.show(error.localizedDescription)
                    }
                }
            }
        }
    }
    func close() {
        active = false
        generation += 1
        pending?.cancel()
        pending = nil
        sheet = nil
        if mini { items = [] } else if items.count > 300 { items = Array(items.prefix(300)) }
        selected = nil
        checked = []
        anchor = nil
        reversedOrder = false
        multi = false
        editing = false
        loading = false
        more = !mini && items.count == 300
        if !query.isEmpty { query = "" }
    }
    func switchCategory(_ delta: Int, savedOrder: [String]) {
        let list = Category.orderedTabs(groups: groups, savedOrder: savedOrder)
        guard !list.isEmpty else { return }
        let idx = list.firstIndex(of: category) ?? 0
        let next = (idx + delta + list.count) % list.count
        category = list[next]
    }
    var checkedAreAllText: Bool {
        guard !checked.isEmpty else { return true }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return checked.allSatisfy { id in
            if let item = byID[id] { return item.kind == .text }
            return (try? db.payload(id).kind) == .text
        }
    }
    private func orderedByCopyTime(_ ids: Set<Int64>) -> [Int64] {
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let sorted = ids.sorted { a, b in
            let ta = byID[a]?.time.timeIntervalSince1970 ?? (try? db.payload(a).time.timeIntervalSince1970) ?? 0
            let tb = byID[b]?.time.timeIntervalSince1970 ?? (try? db.payload(b).time.timeIntervalSince1970) ?? 0
            if ta != tb { return ta < tb }
            return a < b
        }
        return reversedOrder ? sorted.reversed() : sorted
    }
    func toggleCheck(_ item: ClipboardItem) {
        selected = item.id
        var set = Set(checked)
        if set.contains(item.id) {
            set.remove(item.id)
            if anchor == item.id { anchor = nil }
        } else {
            set.insert(item.id)
            anchor = item.id
        }
        if set.isEmpty {
            multi = false
        } else {
            if !multi { multi = true }
            checked = orderedByCopyTime(set)
        }
    }
    func selectRange(to item: ClipboardItem) {
        guard let endIdx = items.firstIndex(where: { $0.id == item.id }) else {
            toggleCheck(item)
            return
        }
        guard multi, let anchorID = anchor,
            let startIdx = items.firstIndex(where: { $0.id == anchorID })
        else {
            anchor = item.id
            selected = item.id
            if !multi { multi = true }
            checked = [item.id]
            return
        }
        let low = min(startIdx, endIdx)
        let high = max(startIdx, endIdx)
        let rangeSet = Set(items[low...high].map(\.id))
        checked = orderedByCopyTime(rangeSet)
        selected = item.id
    }
    func extendSelection(_ delta: Int) {
        guard !items.isEmpty else { return }
        let currentIdx = items.firstIndex(where: { $0.id == selected }) ?? 0
        if anchor == nil || !multi {
            anchor = items[currentIdx].id
        }
        let nextIdx = min(items.count - 1, max(0, currentIdx + delta))
        let startIdx = anchor.flatMap { id in items.firstIndex(where: { $0.id == id }) } ?? currentIdx
        let low = min(startIdx, nextIdx)
        let high = max(startIdx, nextIdx)
        if !multi { multi = true }
        checked = orderedByCopyTime(Set(items[low...high].map(\.id)))
        selected = items[nextIdx].id
        keyboardSelection += 1
        if nextIdx >= items.count - 4 { loadMore() }
    }
    func reverseCheckedOrder() {
        reversedOrder.toggle()
        checked.reverse()
    }
    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex(where: { $0.id == selected }) ?? 0
        let next = min(items.count - 1, max(0, index + delta))
        selected = items[next].id
        keyboardSelection += 1
        if next >= items.count - 4 { loadMore() }
    }
    func handleClick(_ item: ClipboardItem, modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift) {
            selectRange(to: item)
        } else if modifiers.contains(.command) {
            toggleCheck(item)
        } else if multi {
            toggleCheck(item)
        } else {
            choose(item, plain: modifiers.contains(.option))
        }
    }
    func choose(_ item: ClipboardItem, plain: Bool) {
        selected = item.id
        if multi {
            toggleCheck(item)
        } else {
            AppDelegate.shared.paste(item, plain: plain, mini: mini)
        }
    }
    func menu(_ item: ClipboardItem, at event: NSEvent? = nil, view: NSView? = nil, atMouse: Bool = false) {
        selected = item.id
        do {
            let p = try db.payload(item.id)
            let menu = NSMenu()
            func action(_ title: String, _ body: @escaping () throws -> Void) {
                menu.addItem(
                    ActionItem(title) { do { try body() } catch { HUD.shared.show(error.localizedDescription) } })
            }
            let rich = PasteEngine.richPasteSteps(for: p, imagesOnly: false)
            if rich.hasMedia {
                let primaryTitle: String
                if rich.videoCount > 0 {
                    primaryTitle = rich.hasText
                        ? "粘贴文字与视频（\(rich.videoCount) 个）"
                        : "粘贴视频（\(rich.videoCount) 个）"
                } else {
                    primaryTitle = rich.hasText
                        ? "粘贴图文（文字 + \(rich.imageCount) 张图）"
                        : "粘贴全部图片（\(rich.imageCount) 张）"
                }
                action(primaryTitle) { AppDelegate.shared.paste(item, plain: false, mini: self.mini) }
                if rich.videoCount > 0 {
                    action("抽关键帧贴图（文字 + 4 帧）") {
                        AppDelegate.shared.pasteRichVideoKeyframes(item, frameCount: 4, mini: self.mini)
                    }
                    action("仅粘贴视频（\(rich.videoCount) 个）") {
                        AppDelegate.shared.pasteRichImagesOnly(item, mini: self.mini)
                    }
                } else {
                    action("仅粘贴图片（\(rich.imageCount) 张）") {
                        AppDelegate.shared.pasteRichImagesOnly(item, mini: self.mini)
                    }
                }
                action("仅粘贴纯文本") { AppDelegate.shared.paste(item, plain: true, mini: self.mini) }
                if p.html != nil {
                    action("粘贴原始富文本（飞书等）") {
                        AppDelegate.shared.paste(item, plain: false, mini: self.mini, forceRawHTML: true)
                    }
                }
            } else {
                action("粘贴原格式") { AppDelegate.shared.paste(item, plain: false, mini: self.mini) }
                action("粘贴为纯文本") { AppDelegate.shared.paste(item, plain: true, mini: self.mini) }
            }
            action("放大预览（空格）") { AppDelegate.shared.toggleQuickPreview(item) }
            menu.addItem(.separator())
            action(item.favorite ? "取消收藏" : "收藏") {
                try self.db.toggle(item.id, pin: false)
                AppDelegate.shared.changed()
            }
            action(item.pinned ? "取消置顶" : "置顶") {
                try self.db.toggle(item.id, pin: true)
                AppDelegate.shared.changed()
            }
            let groupMenu = NSMenu()
            for g in groups {
                let includes = p.groups.contains(g.id)
                let entry = ActionItem(g.name) {
                    do {
                        try self.db.assign(item.id, group: g.id, include: !includes)
                        AppDelegate.shared.changed()
                    } catch { HUD.shared.show(error.localizedDescription) }
                }
                entry.state = includes ? .on : .off
                groupMenu.addItem(entry)
            }
            groupMenu.addItem(ActionItem("管理分组…") { self.sheet = .groups })
            let group = NSMenuItem(title: "加入分组", action: nil, keyEquivalent: "")
            group.submenu = groupMenu
            menu.addItem(group)
            action(p.note.isEmpty ? "添加备注…" : "编辑备注…") { self.sheet = .note(p) }
            menu.addItem(.separator())
            if p.kind == .image {
                action("提取图片文字") {
                    AppDelegate.shared.extractOCR(forImageHash: p.hash, existingOCR: p.ocr, existingQR: p.qr) {}
                }
                action("屏幕贴图") { try AppDelegate.shared.pin(p.hash) }
                if !p.qr.isEmpty {
                    action("复制二维码内容") { PasteEngine.copyText(p.qr) }
                    if let url = p.qr.webURL { action("打开二维码链接") { NSWorkspace.shared.open(url) } }
                }
            }
            if p.kind == .text {
                if let url = p.body.webURL {
                    action("在浏览器中打开") {
                        AppDelegate.shared.openURL(url, fromMini: self.mini)
                    }
                }
                action("编辑文本…") { self.sheet = .edit(p) }
                action("生成二维码") { self.sheet = .qr(p) }
            }
            if p.kind == .file {
                action("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting(p.files.map { URL(fileURLWithPath: $0) })
                }
            }
            menu.addItem(.separator())
            action("删除记录") {
                try self.db.delete([item.id])
                AppDelegate.shared.changed()
            }
            if let event, let view {
                NSMenu.popUpContextMenu(menu, with: event, for: view)
            } else if atMouse {
                menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            } else if let win = NSApp.keyWindow, let v = win.contentView {
                menu.popUp(positioning: nil, at: NSPoint(x: v.bounds.width - 140, y: 40), in: v)
            } else {
                menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            }
        } catch { HUD.shared.show(error.localizedDescription) }
    }
    func merge(plain: Bool = false) {
        guard !checked.isEmpty else { return }
        do {
            let ids = checked
            let payloads = try ids.map { try db.payload($0) }
            if payloads.count == 1, let onlyID = ids.first, let onlyItem = items.first(where: { $0.id == onlyID }) {
                AppDelegate.shared.paste(onlyItem, plain: plain, mini: mini)
                return
            }
            if payloads.count == 1, let only = payloads.first {
                let contents = try PasteEngine.contents(only, plain: plain, store: db)
                AppDelegate.shared.deliver(contents, mini: mini, ids: ids)
                return
            }
            let hasRichMixed = !plain && payloads.contains {
                $0.kind == .text && PasteEngine.richPasteSteps(for: $0, imagesOnly: false).hasMedia
            }
            if payloads.allSatisfy({ $0.kind == .text }) && !hasRichMixed {
                let text = payloads.map(\.plain).joined(separator: separator)
                let item = NSPasteboardItem()
                item.setString(text, forType: .string)
                AppDelegate.shared.deliver([item], mini: mini, ids: ids)
            } else {
                AppDelegate.shared.deliverSequence(payloads, plain: plain, mini: mini, ids: ids)
            }
        } catch { HUD.shared.show(error.localizedDescription) }
    }
}

/// One backing surface for the whole panel keeps the wallpaper blur continuous across both panes.
final class GlassPanelSurface: NSView {
    init<Content: View>(size: CGSize, content: Content) {
        super.init(frame: NSRect(origin: .zero, size: size))
        let radius: CGFloat = 22
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        let frost = NSVisualEffectView(frame: bounds)
        frost.autoresizingMask = [.width, .height]
        frost.material = .popover
        frost.blendingMode = .behindWindow
        frost.state = .active
        addSubview(frost)

        let host = NSHostingView(rootView: content)
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .regular
            glass.cornerRadius = radius
            glass.autoresizingMask = [.width, .height]
            frost.alphaValue = 0.82
            glass.contentView = host
            addSubview(glass)
        } else {
            addSubview(host)
        }
        updateBorder()
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorder()
    }
    private func updateBorder() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(dark ? 0.22 : 0.64).cgColor
    }
}

final class MainPanelController: NSObject, NSWindowDelegate {
    let panel: KeyPanel
    let model: HistoryState
    let settings: AppSettings
    private var monitor: Any?
    private var presentation = 0
    init(db: DatabaseManager, settings: AppSettings) {
        self.settings = settings
        model = HistoryState(db)
        panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: true
        )
        super.init()
        panel.animationBehavior = .none
        panel.becomesKeyOnlyIfNeeded = false
        panel.title = "超级剪贴板"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.minSize = NSSize(width: 640, height: 370)
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.setFrameAutosaveName("SuperClipboard.Main")
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isKeyWindow, self.panel.attachedSheet == nil, self.model.sheet == nil else {
                return event
            }
            if self.model.editing {
                if event.keyCode == 53 {
                    self.model.editing = false
                    return nil
                }
                return event
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if (self.panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
            if flags.contains(.command), !flags.contains(.option), !flags.contains(.control) {
                if event.charactersIgnoringModifiers?.lowercased() == "k" {
                    if let item = self.model.current { self.model.menu(item) }
                    return nil
                }
                let codes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
                if let n = codes.firstIndex(of: event.keyCode), n < self.model.items.count {
                    AppDelegate.shared.paste(self.model.items[n], plain: flags.contains(.shift), mini: false)
                    return nil
                }
            } else if event.keyCode == 49, !flags.contains(.command), !flags.contains(.control),
                (flags.isEmpty && self.model.query.isEmpty) || flags == .option
            {
                if let item = self.model.current {
                    AppDelegate.shared.toggleQuickPreview(item)
                    return nil
                }
            } else if !flags.contains(.option), !flags.contains(.control), !flags.contains(.command) {
                switch event.keyCode {
                case 48:
                    self.model.switchCategory(flags.contains(.shift) ? -1 : 1, savedOrder: self.settings.value.tabOrder)
                    return nil
                case 53:
                    if self.model.multi {
                        self.model.multi = false
                    } else {
                        self.hide()
                    }
                    return nil
                case 123:
                    if case .group = self.model.category, self.model.query.isEmpty {
                        if flags.contains(.shift) {
                            self.model.extendSelection(-1)
                        } else {
                            self.model.move(-1)
                        }
                        return nil
                    }
                case 124:
                    if case .group = self.model.category, self.model.query.isEmpty {
                        if flags.contains(.shift) {
                            self.model.extendSelection(1)
                        } else {
                            self.model.move(1)
                        }
                        return nil
                    }
                case 125:
                    if flags.contains(.shift) {
                        self.model.extendSelection(1)
                    } else {
                        self.model.move(1)
                    }
                    return nil
                case 126:
                    if flags.contains(.shift) {
                        self.model.extendSelection(-1)
                    } else {
                        self.model.move(-1)
                    }
                    return nil
                case 36, 76:
                    if self.model.multi && !self.model.checked.isEmpty {
                        self.model.merge(plain: flags.contains(.shift))
                    } else if let item = self.model.current {
                        self.model.choose(item, plain: flags.contains(.shift))
                    }
                    return nil
                default: break
                }
            }
            return event
        }
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    private func position() {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
            let f = screen.visibleFrame
            let size = panel.frame.size
            let x = settings.value.nearCursor ? mouse.x - 32 : f.midX - size.width / 2
            let y = settings.value.nearCursor ? mouse.y - size.height + 24 : f.midY - size.height / 2
            panel.setFrameOrigin(
                NSPoint(x: max(f.minX, min(x, f.maxX - size.width)), y: max(f.minY, min(y, f.maxY - size.height))))
        }
    }

    func prepare() {
        guard !(panel.contentView is GlassPanelSurface) else { return }
        position()
        panel.contentView = GlassPanelSurface(
            size: panel.frame.size, content: MainClipboardView(model: model, settings: settings))
        // Build the first page at the target display scale before the shortcut. The
        // transparent, non-key ordering primes WindowServer without opening a preview.
        model.didLoadFirstPage = { [weak self] in
            guard let self, !self.model.active, !self.panel.isVisible else { return }
            self.panel.alphaValue = 0
            self.panel.orderBack(nil)
            self.panel.contentView?.layoutSubtreeIfNeeded()
            self.panel.display()
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
        }
        model.refresh()
        panel.contentView?.layoutSubtreeIfNeeded()
    }
    func show(query: String = "") {
        prepare()
        presentation += 1
        AppDelegate.shared.rememberMainTarget()
        position()
        panel.orderFrontRegardless()
        model.query = query
        model.active = true
        model.selected = model.items.first?.id
        model.scrollTopToken += 1
        model.refresh(selectFirst: true)
        panel.makeKey()
        DispatchQueue.main.async {
            self.model.focus += 1
            self.model.scrollTopToken += 1
        }
    }
    func hide() {
        presentation += 1
        PointerCursorTracker.shared.reset()
        AppDelegate.shared.closeQuickPreview()
        model.close()
        panel.orderOut(nil)
        AppDelegate.shared.releaseIdleResources()
    }
    func windowDidResignKey(_ note: Notification) {
        let generation = presentation
        DispatchQueue.main.async {
            guard self.presentation == generation, self.panel.isVisible, !self.panel.isKeyWindow,
                self.model.sheet == nil, self.panel.attachedSheet == nil,
                !AppDelegate.shared.isQuickPreviewOpen,
                !self.settings.value.stayOpen, NSApp.modalWindow == nil
            else { return }
            self.hide()
        }
    }
}
