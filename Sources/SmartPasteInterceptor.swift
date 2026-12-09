import AppKit
import ApplicationServices
import Carbon

final class SmartPasteInterceptor {
    private struct ClipboardSnapshot {
        let typesAndData: [(NSPasteboard.PasteboardType, Data)]
    }

    private struct CacheEntry {
        let changeCount: Int
        let hasRichImages: Bool
        let payload: ClipPayload?
        let snapshot: ClipboardSnapshot?
    }

    private let settings: AppSettings
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var cache: CacheEntry?
    private var attachedMediaPaths: (changeCount: Int, paths: [String])?
    private var downloadingChangeCount: Int?
    private var isPasting = false

    init(settings: AppSettings) {
        self.settings = settings
    }

    func setVideoDownloading(_ downloading: Bool) {
        downloadingChangeCount = downloading ? NSPasteboard.general.changeCount : nil
    }

    func attachDownloadedVideo(path: String) {
        let currentVersion = NSPasteboard.general.changeCount
        if var existing = attachedMediaPaths, existing.changeCount == currentVersion {
            if !existing.paths.contains(path) { existing.paths.append(path) }
            attachedMediaPaths = existing
        } else {
            attachedMediaPaths = (currentVersion, [path])
        }
        cache = nil
    }

    deinit {
        stop()
    }

    var isActive: Bool { eventTap != nil }

    func syncWithSettings() {
        if settings.value.smartRichPasteOnCmdV {
            startIfPossible()
        } else {
            stop()
        }
    }

    func startIfPossible() {
        guard settings.value.smartRichPasteOnCmdV else { return }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }
        guard AXIsProcessTrusted() else { return }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let interceptor = Unmanaged<SmartPasteInterceptor>.fromOpaque(userInfo).takeUnretainedValue()
                return interceptor.handleEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        cache = nil
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap, settings.value.smartRichPasteOnCmdV {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }
        // Only intercept bare Cmd+V (keyCode 9 == kVK_ANSI_V). Pass everything else through in nanoseconds.
        guard event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_ANSI_V) else {
            return Unmanaged.passUnretained(event)
        }
        let mods = event.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        guard mods == .maskCommand else {
            return Unmanaged.passUnretained(event)
        }
        // Never intercept our own synthetic Cmd+V events.
        if event.getIntegerValueField(.eventSourceUserData) == PasteEngine.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }
        guard settings.value.smartRichPasteOnCmdV, !isPasting else {
            return Unmanaged.passUnretained(event)
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
            front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            !RichMediaExtractor.isNativeHTMLRichPasteTarget(bundleID: front.bundleIdentifier),
            !settings.value.excludes(settings.value.excludedMonitor, app: front)
        else {
            return Unmanaged.passUnretained(event)
        }

        let pb = NSPasteboard.general
        if downloadingChangeCount == pb.changeCount {
            DispatchQueue.main.async {
                HUD.shared.showProgress(title: "视频正在复制中…", detail: "请稍候完成后再 ⌘V", fraction: nil)
            }
            return nil
        }
        let entry = inspectPasteboard(pb)
        guard entry.hasRichImages, let payload = entry.payload else {
            return Unmanaged.passUnretained(event)
        }

        let rich = PasteEngine.richPasteSteps(for: payload, imagesOnly: false)
        guard !rich.steps.isEmpty else {
            return Unmanaged.passUnretained(event)
        }

        // Swallow original Cmd+V and run sequential rich paste asynchronously.
        isPasting = true
        let snapshot = entry.snapshot
        let hud = rich.completionHUD
        let steps = rich.steps
        let fallbacks = rich.fileFallbacks.isEmpty ? nil : rich.fileFallbacks
        let isSingleStep = steps.count == 1

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            PasteEngine.pasteSequence(
                steps,
                fallbackFiles: fallbacks,
                completionMessage: hud,
                into: front,
                afterStart: {},
                didPaste: {
                    let restoreDelay: TimeInterval = isSingleStep ? 0.25 : 0.12
                    let versionAfterPaste = NSPasteboard.general.changeCount
                    DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                        defer { self.isPasting = false }
                        guard NSPasteboard.general.changeCount == versionAfterPaste,
                            let snapshot
                        else { return }
                        self.restoreSnapshot(snapshot, payload: payload)
                    }
                },
                onAbort: {
                    self.isPasting = false
                }
            )
        }
        return nil
    }

    private func inspectPasteboard(_ pb: NSPasteboard) -> CacheEntry {
        let version = pb.changeCount
        if let cache, cache.changeCount == version {
            return cache
        }

        let types = pb.types ?? []
        let typeNames = Set(types.map(\.rawValue))
        // Skip concealed content, files, or pure images (they already paste natively).
        if typeNames.contains("org.nspasteboard.ConcealedType")
            || typeNames.contains(NSPasteboard.PasteboardType.fileURL.rawValue)
            || typeNames.contains(NSPasteboard.PasteboardType.png.rawValue)
            || typeNames.contains(NSPasteboard.PasteboardType.tiff.rawValue)
            || !typeNames.contains(NSPasteboard.PasteboardType.html.rawValue)
        {
            let negative = CacheEntry(changeCount: version, hasRichImages: false, payload: nil, snapshot: nil)
            cache = negative
            return negative
        }

        guard let htmlData = pb.data(forType: .html),
            htmlData.count <= 12 * 1024 * 1024,
            let htmlStr = String(data: htmlData, encoding: .utf8),
            htmlStr.range(of: "<img", options: .caseInsensitive) != nil
                || htmlStr.range(of: "<video", options: .caseInsensitive) != nil
        else {
            let negative = CacheEntry(changeCount: version, hasRichImages: false, payload: nil, snapshot: nil)
            cache = negative
            return negative
        }

        let plain = pb.string(forType: .string) ?? ""
        let extraPaths = (attachedMediaPaths?.changeCount == version) ? (attachedMediaPaths?.paths ?? []) : []
        let blocks = RichMediaExtractor.extractBlocks(
            html: htmlData, plainText: plain, fallbackImagePaths: extraPaths
        )
        let hasResolvableMedia = blocks.contains {
            switch $0 {
            case .image: return true
            case .video(let v): return v.localPath != nil || v.coverPath != nil
            case .text: return false
            }
        }
        guard hasResolvableMedia else {
            let negative = CacheEntry(changeCount: version, hasRichImages: false, payload: nil, snapshot: nil)
            cache = negative
            return negative
        }

        let rtfData = pb.data(forType: .rtf)
        let payload = ClipPayload.text(plain, rtf: rtfData, html: htmlData, files: extraPaths, app: "", bundle: "")
        var saved: [(NSPasteboard.PasteboardType, Data)] = []
        if let item = pb.pasteboardItems?.first {
            for t in item.types {
                if t == ClipboardMonitor.ownType { continue }
                if let d = item.data(forType: t) {
                    saved.append((t, d))
                }
            }
        }
        let positive = CacheEntry(
            changeCount: version,
            hasRichImages: true,
            payload: payload,
            snapshot: saved.isEmpty ? nil : ClipboardSnapshot(typesAndData: saved)
        )
        cache = positive
        return positive
    }

    private func restoreSnapshot(_ snapshot: ClipboardSnapshot, payload: ClipPayload) {
        let item = NSPasteboardItem()
        for (type, data) in snapshot.typesAndData {
            item.setData(data, forType: type)
        }
        // Mark with ownType so ClipboardMonitor does not record a duplicate history item.
        if PasteEngine.write([item]) {
            let newVersion = NSPasteboard.general.changeCount
            if let existing = attachedMediaPaths {
                attachedMediaPaths = (newVersion, existing.paths)
            }
            cache = CacheEntry(
                changeCount: newVersion,
                hasRichImages: true,
                payload: payload,
                snapshot: snapshot
            )
        }
    }
}
