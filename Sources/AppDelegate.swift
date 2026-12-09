import AppKit
import Combine
import SwiftUI

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let shared = AppDelegate()
    static func main() {
        let args = CommandLine.arguments
        if args.count == 4 && args[1] == "--recognition-worker" {
            do { try ImageRecognition.run(url: URL(fileURLWithPath: args[2]), withOCR: args[3] == "ocr") } catch {
                exit(1)
            }
            return
        }
        if args.count == 2 && args[1] == "--qr-worker" {
            do {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                let qr = try QRCodeHelper.generate(String(decoding: data, as: UTF8.self))
                FileHandle.standardOutput.write(try QRCodeHelper.png(qr))
            } catch { exit(1) }
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = shared
        app.run()
    }
    private(set) var db: DatabaseManager!
    private(set) var settings: AppSettings!
    private(set) var lanSync: LanSyncManager!
    private var clipboard: ClipboardMonitor?
    private var hotkey: HotKeyManager?
    private var status: NSStatusItem?
    private var main: MainPanelController?
    private var mini: FloatingWindowController?
    private var quickPreview: QuickPreviewWindowController?
    private var prefsWindow: NSWindow?
    private var pins: [UUID: PinImageWindowController] = [:]
    private var target: NSRunningApplication?
    private var mainTarget: NSRunningApplication?
    private var lockFD: Int32 = -1
    private var activation: Any?
    private var preferences: AnyCancellable?
    private var timer: Timer?
    var recordingShortcut = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let root = DatabaseManager.standardRoot
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lockFD = open(root.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR, 0o600)
            guard lockFD >= 0 else { throw ClipError("无法创建实例锁") }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                NSApp.terminate(nil)
                return
            }
            db = try DatabaseManager(root: root)
            settings = AppSettings(root: root)
            lanSync = LanSyncManager(db: db, settings: settings)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        installMenus()
        rememberTarget()
        let keys = HotKeyManager()
        hotkey = keys
        keys.toggle = { [weak self] in
            guard let self else { return }
            if self.main?.panel.isVisible == true
                || !self.settings.value.excludes(
                    self.settings.value.excludedHotkey, app: NSWorkspace.shared.frontmostApplication)
            {
                self.toggleMain()
            }
        }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.rememberTarget()
            self?.applyHotkey()
        }
        preferences = settings.$value.dropFirst().sink { [weak self] prefs in
            DispatchQueue.main.async {
                self?.mini?.panel.alphaValue = prefs.opacity
                self?.applyHotkey()
            }
        }
        applyHotkey()
        clipboard = ClipboardMonitor(
            db, settings, changed: { [weak self] in self?.changed() },
            error: { HUD.shared.show($0.localizedDescription) })
        clipboard?.start()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, let db = self.db else { return }
            let prefs = self.settings.value
            let updated = db.backfillRecentRichImages(
                limit: 40, compress: prefs.compressImages, quality: prefs.imageCompressionQuality)
            if updated > 0 {
                DispatchQueue.main.async { self.changed() }
            }
        }
        scheduledClean()
        DispatchQueue.main.async {
            if self.main == nil { self.main = MainPanelController(db: self.db, settings: self.settings) }
            self.main?.prepare()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 86400, repeats: true) { [weak self] _ in self?.scheduledClean() }
    }
    func applicationWillTerminate(_ note: Notification) {
        lanSync?.stop()
        clipboard?.stop()
        timer?.invalidate()
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        if lockFD >= 0 { close(lockFD) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if db != nil && main?.panel.isVisible != true { toggleMain() }
        return true
    }
    func rememberTarget() {
        if let front = NSWorkspace.shared.frontmostApplication,
            front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            front.activationPolicy != .prohibited
        {
            target = front
        }
    }
    func rememberMainTarget() {
        rememberTarget()
        mainTarget = target
    }
    func applyHotkey() {
        guard let prefs = settings?.value else { return }
        do {
            try hotkey?.update(
                code: prefs.hotCode, mods: prefs.hotMods,
                excluded: recordingShortcut
                    || prefs.excludes(prefs.excludedHotkey, app: NSWorkspace.shared.frontmostApplication))
        } catch { HUD.shared.show(error.localizedDescription) }
    }
    func setShortcut(code: UInt32, mods: UInt32, label: String) {
        do {
            try hotkey?.update(code: code, mods: mods, excluded: false)
            var p = settings.value
            p.hotCode = code
            p.hotMods = mods
            p.hotLabel = label
            settings.value = p
        } catch {
            applyHotkey()
            HUD.shared.show(error.localizedDescription)
        }
    }
    private func scheduledClean() {
        let days = settings.value.retentionDays
        let capMB = settings.value.maxStorageMB
        guard (days > 0 || capMB > 0), let db else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let report = try db.clean(days: days, maxStorageMB: capMB)
                if report.deletedCount > 0 {
                    DispatchQueue.main.async { self.changed() }
                }
            } catch { DispatchQueue.main.async { HUD.shared.show(error.localizedDescription) } }
        }
    }
    static let historyChanged = Notification.Name("SuperClipboard.historyChanged")
    func changed() {
        main?.model.refresh()
        mini?.model.refresh()
        NotificationCenter.default.post(name: Self.historyChanged, object: nil)
    }
    func enqueueImageRecognition(hash: String, withOCR: Bool) {
        clipboard?.enqueueRecognition(hash: hash, withOCR: withOCR)
    }
    func toggleMain() {
        if main == nil { main = MainPanelController(db: db, settings: settings) }
        if main?.panel.isVisible == true { main?.hide() } else { main?.show() }
    }
    func openMainWithQuery(_ query: String) {
        if main == nil { main = MainPanelController(db: db, settings: settings) }
        main?.model.category = .all
        main?.show(query: query)
    }
    func toggleMini() {
        if mini == nil { mini = FloatingWindowController(db: db, settings: settings) }
        if mini?.panel.isVisible == true { mini?.hide() } else { mini?.show() }
    }
    func openURL(_ url: URL, fromMini: Bool = false) {
        NSWorkspace.shared.open(url)
        if !fromMini && !settings.value.stayOpen {
            main?.hide()
        }
    }
    func openSettings() {
        rememberTarget()
        if prefsWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 740, height: 560), styleMask: [.titled, .closable, .resizable],
                backing: .buffered, defer: false)
            win.delegate = self
            win.level = .floating
            win.title = "超级剪贴板设置"
            win.isReleasedWhenClosed = false
            win.contentMinSize = NSSize(width: 680, height: 480)
            let host = NSHostingView(rootView: SettingsView(db: db, settings: settings))
            host.sizingOptions = []
            win.contentView = host
            win.setContentSize(NSSize(width: 740, height: 560))
            win.center()
            win.setFrameAutosaveName("SuperClipboard.Settings")
            prefsWindow = win
        }
        NSApp.activate(ignoringOtherApps: true)
        prefsWindow?.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === prefsWindow else { return }
        window.contentView = nil
        prefsWindow = nil
        releaseIdleResources()
    }

    func releaseIdleResources() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.main?.panel.isVisible != true, self.mini?.panel.isVisible != true,
                self.quickPreview?.panel.isVisible != true,
                self.prefsWindow?.isVisible != true, self.pins.isEmpty
            else { return }
            self.mini = nil
            self.quickPreview = nil
            self.db.releaseThumbnails()
            FileRowVisualCache.shared.clear()
            DispatchQueue.global(qos: .utility).async { _ = malloc_zone_pressure_relief(nil, 0) }
        }
    }

    var isQuickPreviewOpen: Bool { quickPreview?.panel.isVisible == true }

    func toggleQuickPreview(_ item: ClipboardItem) {
        if quickPreview?.panel.isVisible == true, quickPreview?.state.item?.id == item.id {
            closeQuickPreview()
            return
        }
        if quickPreview == nil {
            let controller = QuickPreviewWindowController(db: db)
            controller.onStep = { [weak self] delta in
                guard let self, let main = self.main else { return nil }
                main.model.move(delta)
                return main.model.current
            }
            controller.onClose = { [weak self] in
                guard let self else { return }
                if self.main?.panel.isVisible == true {
                    self.main?.panel.makeKey()
                }
                self.releaseIdleResources()
            }
            quickPreview = controller
        }
        quickPreview?.show(item: item)
    }

    func closeQuickPreview() {
        quickPreview?.hide()
    }

    func extractOCR(forImageHash hash: String, existingOCR: String, existingQR: String, completion: @escaping () -> Void) {
        let trimmed = existingOCR.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            PasteEngine.copyText(trimmed)
            HUD.shared.show("已提取并复制 \(trimmed.count) 字")
            completion()
            return
        }
        let url = db.imageURL(hash)
        let db = self.db!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let result = try ImageRecognition.recognizeSubprocess(url: url, withOCR: true)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                try? db.indexImage(hash, ocr: text, qr: existingQR.isEmpty ? result.qr : existingQR)
                DispatchQueue.main.async {
                    if !text.isEmpty {
                        PasteEngine.copyText(text)
                        HUD.shared.show("已提取并复制 \(text.count) 字")
                    } else {
                        HUD.shared.show("未识别到文字")
                    }
                    self?.changed()
                    completion()
                }
            } catch {
                DispatchQueue.main.async {
                    HUD.shared.show(error.localizedDescription)
                    completion()
                }
            }
        }
    }

    func extractOCR(forFileURL url: URL, completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try ImageRecognition.recognizeSubprocess(url: url, withOCR: true)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    if !text.isEmpty {
                        PasteEngine.copyText(text)
                        HUD.shared.show("已提取并复制 \(text.count) 字")
                    } else {
                        HUD.shared.show("未识别到文字")
                    }
                    completion()
                }
            } catch {
                DispatchQueue.main.async {
                    HUD.shared.show(error.localizedDescription)
                    completion()
                }
            }
        }
    }

    func pin(_ hash: String) throws {
        let id = UUID()
        let controller = try PinImageWindowController(url: db.imageURL(hash))
        pins[id] = controller
        controller.didClose = { [weak self] in
            self?.pins[id] = nil
            self?.releaseIdleResources()
        }
    }
    func paste(_ item: ClipboardItem, plain: Bool, mini: Bool, forceRawHTML: Bool = false) {
        do {
            let payload = try db.payload(item.id)
            let dest = mini ? target : mainTarget
            if !plain && !forceRawHTML && payload.kind == .text
                && !RichMediaExtractor.isNativeHTMLRichPasteTarget(bundleID: dest?.bundleIdentifier)
            {
                let rich = PasteEngine.richPasteSteps(for: payload, imagesOnly: false)
                if !rich.steps.isEmpty {
                    let hud = rich.hasText
                        ? "已粘贴图文（文字 + \(rich.imageCount) 张图）"
                        : "已粘贴 \(rich.imageCount) 张图片"
                    deliverRichSteps(
                        rich.steps,
                        fallbackFiles: rich.fileFallbacks.isEmpty ? nil : rich.fileFallbacks,
                        completionMessage: hud,
                        mini: mini,
                        ids: [item.id]
                    )
                    return
                }
            }
            let contents = try PasteEngine.contents(payload, plain: plain, store: db)
            deliver(contents, mini: mini, ids: [item.id])
        } catch {
            HUD.shared.show(error.localizedDescription)
        }
    }
    func pasteRichImagesOnly(_ item: ClipboardItem, mini: Bool) {
        do {
            let payload = try db.payload(item.id)
            let rich = PasteEngine.richPasteSteps(for: payload, imagesOnly: true)
            guard !rich.steps.isEmpty else {
                HUD.shared.show("未找到可粘贴的内嵌图片")
                return
            }
            deliverRichSteps(
                rich.steps,
                fallbackFiles: rich.fileFallbacks.isEmpty ? nil : rich.fileFallbacks,
                completionMessage: "已粘贴 \(rich.imageCount) 张图片",
                mini: mini,
                ids: [item.id]
            )
        } catch {
            HUD.shared.show(error.localizedDescription)
        }
    }
    func pasteRichSingleImage(_ source: RichImageSource, itemID: Int64, mini: Bool) {
        guard let raw = source.loadData(),
            let item = PasteEngine.imagePasteboardItem(fromData: raw, ext: source.fileExtension)
        else {
            HUD.shared.show("图片读取失败")
            return
        }
        deliver([item], mini: mini, ids: [itemID])
    }
    private func deliverRichSteps(
        _ steps: [PasteEngine.SequenceStep],
        fallbackFiles: [NSPasteboardItem]?,
        completionMessage: String,
        mini: Bool,
        ids: [Int64]
    ) {
        PasteEngine.pasteSequence(
            steps,
            fallbackFiles: fallbackFiles,
            completionMessage: completionMessage,
            into: mini ? target : mainTarget
        ) {
            if mini {
                self.mini?.panel.resignKey()
            } else if !settings.value.stayOpen {
                main?.hide()
            } else {
                main?.panel.resignKey()
            }
        } didPaste: {
            do {
                try self.db.incrementPasteCounts(ids)
                self.changed()
            } catch { HUD.shared.show(error.localizedDescription) }
        }
    }
    func deliver(_ contents: [NSPasteboardItem], mini: Bool, ids: [Int64]) {
        PasteEngine.paste(contents, into: mini ? target : mainTarget) {
            if mini {
                self.mini?.panel.resignKey()
            } else if !settings.value.stayOpen {
                main?.hide()
            } else {
                main?.panel.resignKey()
            }
        } didPaste: {
            do {
                try self.db.incrementPasteCounts(ids)
                self.changed()
            } catch { HUD.shared.show(error.localizedDescription) }
        }
    }
    func deliverSequence(_ payloads: [ClipPayload], plain: Bool, mini: Bool, ids: [Int64]) {
        do {
            let dest = mini ? target : mainTarget
            let expandRich = !plain && !RichMediaExtractor.isNativeHTMLRichPasteTarget(bundleID: dest?.bundleIdentifier)
            var steps: [PasteEngine.SequenceStep] = []
            for p in payloads {
                if expandRich && p.kind == .text {
                    let rich = PasteEngine.richPasteSteps(for: p, imagesOnly: false)
                    if !rich.steps.isEmpty {
                        steps.append(contentsOf: rich.steps)
                        continue
                    }
                }
                let items = try PasteEngine.contents(p, plain: plain, store: db)
                let delay: TimeInterval = (p.kind == .image || p.kind == .file) ? 0.26 : 0.15
                steps.append(PasteEngine.SequenceStep(items: items, delayAfter: delay))
            }
            var fallbackFiles: [NSPasteboardItem]? = nil
            if !plain && payloads.allSatisfy({ $0.kind == .image || $0.kind == .file }) {
                var urls: [URL] = []
                for p in payloads {
                    if p.kind == .image {
                        urls.append(db.imageURL(p.hash))
                    } else {
                        urls.append(contentsOf: p.files.map { URL(fileURLWithPath: $0) })
                    }
                }
                fallbackFiles = urls.map { url in
                    let f = NSPasteboardItem()
                    f.setString(url.absoluteString, forType: .fileURL)
                    return f
                }
            }
            PasteEngine.pasteSequence(steps, fallbackFiles: fallbackFiles, into: dest) {
                if mini {
                    self.mini?.panel.resignKey()
                } else if !settings.value.stayOpen {
                    main?.hide()
                } else {
                    main?.panel.resignKey()
                }
            } didPaste: {
                do {
                    try self.db.incrementPasteCounts(ids)
                    self.changed()
                } catch { HUD.shared.show(error.localizedDescription) }
            }
        } catch {
            HUD.shared.show(error.localizedDescription)
        }
    }
    private func installMenus() {
        let bar = NSMenu()
        let app = NSMenu()
        let edit = NSMenu(title: "编辑")
        let root = NSMenuItem()
        root.submenu = app
        bar.addItem(root)
        app.addItem(withTitle: "退出超级剪贴板", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editor = NSMenuItem()
        editor.submenu = edit
        bar.addItem(editor)
        for (title, selector, key) in [
            ("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"),
            ("全选", "selectAll:", "a"),
        ] {
            edit.addItem(withTitle: title, action: Selector(selector), keyEquivalent: key)
        }
        NSApp.mainMenu = bar
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "超级剪贴板")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = "超级剪贴板"
        item.button?.target = self
        item.button?.action = #selector(statusClick)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        status = item
    }
    func openLanSync() {
        if main == nil { main = MainPanelController(db: db, settings: settings) }
        if main?.panel.isVisible != true {
            main?.show()
        } else {
            main?.panel.makeKey()
        }
        main?.model.sheet = .lanSync
    }
    func updateStatusIndicator() {
        let on = lanSync?.isRunning == true
        let symbol = on ? "doc.on.clipboard.fill" : "doc.on.clipboard"
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "超级剪贴板")
        img?.isTemplate = true
        status?.button?.image = img
        status?.button?.toolTip = on ? "超级剪贴板 · 跨端剪贴板已开启" : "超级剪贴板"
    }
    @objc private func statusClick() {
        if NSApp.currentEvent?.type == .rightMouseUp || NSEvent.modifierFlags.contains(.control) {
            let m = NSMenu()
            m.addItem(ActionItem("剪贴板历史  \(settings.value.hotLabel)") { self.toggleMain() })
            m.addItem(ActionItem("悬浮剪贴板") { self.toggleMini() })
            m.addItem(.separator())
            let syncOn = lanSync?.isRunning == true
            m.addItem(ActionItem(syncOn ? "跨端剪贴板：已开启（点击关闭）" : "开启跨端剪贴板") {
                self.lanSync.toggle()
                HUD.shared.show(self.lanSync.isRunning ? "跨端剪贴板已开启" : "跨端剪贴板已关闭")
            })
            let p2m = ActionItem("手机 → 电脑") {
                self.lanSync.setPhoneToMac(!self.lanSync.phoneToMac)
                HUD.shared.show(self.lanSync.phoneToMac ? "已开启：手机 → 电脑" : "已关闭：手机 → 电脑")
            }
            p2m.state = lanSync.phoneToMac ? .on : .off
            m.addItem(p2m)
            let m2p = ActionItem("电脑 → 手机") {
                self.lanSync.setMacToPhone(!self.lanSync.macToPhone)
                HUD.shared.show(self.lanSync.macToPhone ? "已开启：电脑 → 手机" : "已关闭：电脑 → 手机")
            }
            m2p.state = lanSync.macToPhone ? .on : .off
            m.addItem(m2p)
            m.addItem(ActionItem("跨端剪贴板配置与二维码…") { self.openLanSync() })
            m.addItem(.separator())
            m.addItem(ActionItem("设置…") { self.openSettings() })
            m.addItem(.separator())
            m.addItem(ActionItem("退出超级剪贴板") { NSApp.terminate(nil) })
            if let b = status?.button { m.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.minY), in: b) }
        } else {
            toggleMain()
        }
    }
}
