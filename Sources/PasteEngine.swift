import AppKit
import ApplicationServices
import ImageIO
import SwiftUI

final class HUD {
    static let shared = HUD()
    private var panel: NSPanel?
    private var timer: Timer?
    func show(_ message: String, duration: TimeInterval = 1.1) {
        timer?.invalidate()
        panel?.orderOut(nil)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let padX: CGFloat = 14
        let padY: CGFloat = 7
        let maxTextWidth = min(frame.width - 48, 520) - padX * 2
        let singleProbe = NSTextField(labelWithString: message)
        singleProbe.font = font
        singleProbe.sizeToFit()
        let naturalWidth = ceil(singleProbe.frame.width) + 4
        let needsWrap = naturalWidth > maxTextWidth
        let label = needsWrap ? NSTextField(wrappingLabelWithString: message) : NSTextField(labelWithString: message)
        label.font = font
        label.textColor = .labelColor
        label.alignment = .center
        let textWidth = needsWrap ? maxTextWidth : naturalWidth
        let textHeight: CGFloat
        if needsWrap {
            let measured = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: textWidth, height: 300))
                ?? NSSize(width: textWidth, height: 17)
            textHeight = ceil(measured.height)
        } else {
            textHeight = ceil(singleProbe.frame.height)
        }
        let width = ceil(textWidth + padX * 2)
        let height = ceil(textHeight + padY * 2)
        let p = NSPanel(
            contentRect: NSRect(x: round(frame.midX - width / 2), y: frame.minY + 56, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .popUpMenu
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = min(height / 2, 12)
        label.frame = NSRect(x: padX, y: floor((height - textHeight) / 2), width: width - padX * 2, height: textHeight)
        effect.addSubview(label)
        p.contentView = effect
        p.orderFrontRegardless()
        panel = p
        timer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self, let current = self.panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                current.animator().alphaValue = 0
            }, completionHandler: {
                if self.panel === current {
                    current.orderOut(nil)
                    self.panel = nil
                }
            })
        }
    }
}
enum PasteEngine {
    @discardableResult static func write(_ items: [NSPasteboardItem], to board: NSPasteboard = .general) -> Bool {
        guard !items.isEmpty else { return false }
        for item in items { item.setData(Data(), forType: ClipboardMonitor.ownType) }
        board.clearContents()
        return board.writeObjects(items)
    }
    static func copyText(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if !write([item]) { HUD.shared.show("写入剪贴板失败") }
    }
    static func imagePasteboardItem(fromData raw: Data, ext: String) -> NSPasteboardItem? {
        let item = NSPasteboardItem()
        let lower = ext.lowercased()
        if lower == "png" {
            item.setData(raw, forType: .png)
            return item
        }
        if lower == "jpg" || lower == "jpeg" {
            item.setData(raw, forType: NSPasteboard.PasteboardType("public.jpeg"))
        }
        if let src = CGImageSourceCreateWithData(raw as CFData, nil),
            let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
            let pngBytes = try? QRCodeHelper.png(cg)
        {
            item.setData(pngBytes, forType: .png)
            return item
        }
        if let img = NSImage(data: raw), let tiff = img.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
            return item
        }
        return lower == "jpg" || lower == "jpeg" ? item : nil
    }

    static func imagePasteboardItem(from url: URL) throws -> NSPasteboardItem {
        let raw = try Data(contentsOf: url, options: .mappedIfSafe)
        if let item = imagePasteboardItem(fromData: raw, ext: url.pathExtension) {
            return item
        }
        throw ClipError("无法读取图片数据")
    }

    static func copyImage(from source: RichImageSource) {
        guard let raw = source.loadData(),
            let item = imagePasteboardItem(fromData: raw, ext: source.fileExtension)
        else {
            HUD.shared.show("图片读取失败")
            return
        }
        if write([item]) {
            HUD.shared.show("已复制图片")
        } else {
            HUD.shared.show("写入剪贴板失败")
        }
    }

    static func richBlocks(for p: ClipPayload) -> [RichBlock] {
        guard p.kind == .text else { return [] }
        return RichMediaExtractor.extractBlocks(
            html: p.html, plainText: p.body, fallbackImagePaths: p.files
        )
    }

    static func richPasteSteps(
        for p: ClipPayload, imagesOnly: Bool = false
    ) -> (steps: [SequenceStep], imageCount: Int, hasText: Bool, fileFallbacks: [NSPasteboardItem]) {
        let blocks = richBlocks(for: p)
        let hasImages = blocks.contains {
            if case .image = $0 { return true }
            return false
        }
        guard hasImages else { return ([], 0, false, []) }

        var steps: [SequenceStep] = []
        var imageCount = 0
        var hasText = false
        var fileFallbacks: [NSPasteboardItem] = []

        for (index, block) in blocks.enumerated() {
            switch block {
            case .text(let rawText):
                guard !imagesOnly else { continue }
                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let hasNextBlock = index < blocks.count - 1
                let textToPaste = hasNextBlock ? trimmed + "\n" : trimmed
                let item = NSPasteboardItem()
                item.setString(textToPaste, forType: .string)
                steps.append(SequenceStep(items: [item], delayAfter: 0.16))
                hasText = true
            case .image(let source):
                guard let raw = source.loadData(),
                    let imgItem = imagePasteboardItem(fromData: raw, ext: source.fileExtension)
                else { continue }
                steps.append(SequenceStep(items: [imgItem], delayAfter: 0.30))
                imageCount += 1
                if let path = source.localPath, FileManager.default.fileExists(atPath: path) {
                    let f = NSPasteboardItem()
                    f.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
                    fileFallbacks.append(f)
                }
            }
        }
        guard imageCount > 0 else { return ([], 0, false, []) }
        return (steps, imageCount, hasText, fileFallbacks)
    }

    static func contents(_ p: ClipPayload, plain: Bool, store: DatabaseManager) throws -> [NSPasteboardItem] {
        let item = NSPasteboardItem()
        if plain {
            item.setString(p.kind == .image ? store.imageURL(p.hash).path : p.plain, forType: .string)
        } else {
            switch p.kind {
            case .text:
                item.setString(p.body, forType: .string)
                if let rtf = p.rtf { item.setData(rtf, forType: .rtf) }
                if let html = p.html { item.setData(html, forType: .html) }
            case .image:
                return [try imagePasteboardItem(from: store.imageURL(p.hash))]
            case .file:
                return p.files.map { path in
                    let f = NSPasteboardItem()
                    f.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
                    return f
                }
            }
        }
        return [item]
    }
    struct SequenceStep {
        let items: [NSPasteboardItem]
        let delayAfter: TimeInterval
    }

    static func pasteSequence(
        _ steps: [SequenceStep],
        fallbackFiles: [NSPasteboardItem]? = nil,
        completionMessage: String? = nil,
        into target: NSRunningApplication?,
        afterStart: () -> Void,
        didPaste: @escaping () -> Void
    ) {
        guard !steps.isEmpty else { return }
        if steps.count == 1 {
            paste(steps[0].items, into: target, afterCopy: afterStart, didPaste: didPaste)
            return
        }
        guard AXIsProcessTrusted() else {
            if let fallbackFiles, !fallbackFiles.isEmpty, write(fallbackFiles) {
                afterStart()
                HUD.shared.show("已复制 \(fallbackFiles.count) 个文件（授权辅助功能后支持自动批量粘贴）")
            } else {
                _ = write(steps[0].items)
                afterStart()
                HUD.shared.show("请先在设置中授权辅助功能以启用多条自动粘贴")
            }
            return
        }
        guard let target, !target.isTerminated, target.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            if let fallbackFiles, !fallbackFiles.isEmpty { _ = write(fallbackFiles) }
            afterStart()
            HUD.shared.show("请先聚焦目标应用后再批量粘贴")
            return
        }

        afterStart()
        _ = target.activate(options: [])

        func postCmdV(to pid: pid_t) -> Bool {
            guard let source = CGEventSource(stateID: .privateState),
                let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
                let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
            else { return false }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(pid)
            up.postToPid(pid)
            return true
        }

        func runStep(_ index: Int) {
            guard index < steps.count else {
                didPaste()
                HUD.shared.show(completionMessage ?? "已按顺序粘贴 \(steps.count) 项")
                return
            }
            guard !target.isTerminated else { return }
            let step = steps[index]
            guard write(step.items) else {
                HUD.shared.show("第 \(index + 1) 项写入剪贴板失败")
                return
            }
            let version = NSPasteboard.general.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.055) {
                guard NSPasteboard.general.changeCount == version else { return }
                guard postCmdV(to: target.processIdentifier) else {
                    HUD.shared.show("自动粘贴事件发送失败")
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + step.delayAfter) {
                    runStep(index + 1)
                }
            }
        }

        func waitForFocus(_ attempts: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                    runStep(0)
                } else if attempts > 1 {
                    waitForFocus(attempts - 1)
                } else {
                    HUD.shared.show("目标应用未获得焦点，批量粘贴已取消")
                }
            }
        }
        waitForFocus(15)
    }

    static func paste(_ items: [NSPasteboardItem], into target: NSRunningApplication?, afterCopy: () -> Void,
                      didPaste: @escaping () -> Void) {
        guard write(items) else {
            HUD.shared.show("写入剪贴板失败")
            return
        }
        let version = NSPasteboard.general.changeCount
        afterCopy()
        if let target, !target.isTerminated { _ = target.activate(options: []) }
        guard AXIsProcessTrusted() else {
            HUD.shared.show("已复制（请在设置中授权辅助功能以启用自动粘贴）")
            return
        }
        guard let target, !target.isTerminated, target.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            HUD.shared.show("已复制，请切换到目标应用粘贴")
            return
        }
        func deliver(_ attempts: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) {
                guard NSPasteboard.general.changeCount == version else { return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                    if attempts > 1 { deliver(attempts - 1) } else { HUD.shared.show("已复制，目标应用未获得焦点") }
                    return
                }
                guard let source = CGEventSource(stateID: .privateState),
                    let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
                    let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
                else {
                    HUD.shared.show("已复制，请手动粘贴")
                    return
                }
                down.flags = .maskCommand
                up.flags = .maskCommand
                down.postToPid(target.processIdentifier)
                up.postToPid(target.processIdentifier)
                didPaste()
            }
        }
        deliver(12)
    }
}
