import AppKit
import SwiftUI

final class FloatingWindowController: NSObject, NSWindowDelegate {
    let model: HistoryState
    let panel: KeyPanel
    let settings: AppSettings
    init(db: DatabaseManager, settings: AppSettings) {
        self.settings = settings
        model = HistoryState(db, mini: true)
        panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: 310, height: 520),
            styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.animationBehavior = .none
        panel.title = "悬浮剪贴板"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 240, height: 240)
        panel.delegate = self
        panel.center()
        panel.setFrameAutosaveName("SuperClipboard.Mini")
    }
    func show() {
        AppDelegate.shared.rememberTarget()
        model.active = true
        model.scrollTopToken += 1
        model.refresh(selectFirst: true)
        panel.alphaValue = settings.value.opacity
        panel.contentView = GlassPanelSurface(
            size: panel.frame.size, content: MiniView(model: model, settings: settings))
        panel.orderFrontRegardless()
    }
    func windowWillClose(_ notification: Notification) {
        PointerCursorTracker.shared.reset()
        model.close()
        panel.contentView = nil
        AppDelegate.shared.releaseIdleResources()
    }
    func hide() { panel.close() }
}
private struct MiniView: View {
    @ObservedObject var model: HistoryState
    @ObservedObject var settings: AppSettings
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(
                    .secondary)
                TextField("检索历史", text: $model.query).textFieldStyle(.plain).font(.system(size: 15))
                PanelTool(icon: "xmark", label: "关闭悬浮剪贴板") { AppDelegate.shared.toggleMini() }
            }.padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9)
            PanelHairline()
            Timeline(model: model, settings: settings)
            PanelHairline()
            HStack {
                Image(systemName: "circle.lefthalf.filled").help("窗口不透明度")
                Slider(value: $settings.value.opacity, in: 0.1...1).pointingHand().accessibilityLabel("窗口不透明度")
                Text("\(Int((settings.value.opacity*100).rounded()))%").monospacedDigit().font(.caption)
            }.padding(.horizontal, 16).padding(.vertical, 11).background(Color.primary.opacity(0.025))
        }.ignoresSafeArea()
            .sheet(item: $model.sheet) { sheet in ClipSheetView(sheet: sheet, model: model, settings: settings) }
    }
}
