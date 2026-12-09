import AppKit
import SwiftUI
import UniformTypeIdentifiers

final class PointerCursorTracker {
    static let shared = PointerCursorTracker()
    private var depth = 0
    func enter() {
        depth += 1
        NSCursor.pointingHand.set()
    }
    func leave() {
        depth = max(0, depth - 1)
        if depth == 0 { NSCursor.arrow.set() }
    }
    func keep() {
        if depth > 0 { NSCursor.pointingHand.set() }
    }
    func reset() {
        depth = 0
        NSCursor.arrow.set()
    }
}

struct PointerCursorArea: NSViewRepresentable {
    var enabled = true
    final class View: NSView {
        var enabled = true {
            didSet {
                if !enabled, inside {
                    inside = false
                    PointerCursorTracker.shared.leave()
                }
            }
        }
        private var tracking: NSTrackingArea?
        private var inside = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
            guard enabled, !inside else { return }
            inside = true
            PointerCursorTracker.shared.enter()
        }
        override func mouseExited(with event: NSEvent) {
            guard inside else { return }
            inside = false
            PointerCursorTracker.shared.leave()
        }
        override func cursorUpdate(with event: NSEvent) {
            if enabled, inside { NSCursor.pointingHand.set() }
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil, inside {
                inside = false
                PointerCursorTracker.shared.leave()
            }
            super.viewWillMove(toWindow: newWindow)
        }
        deinit {
            if inside {
                DispatchQueue.main.async { PointerCursorTracker.shared.leave() }
            }
        }
    }
    func makeNSView(context: Context) -> View {
        let v = View()
        v.enabled = enabled
        return v
    }
    func updateNSView(_ v: View, context: Context) { v.enabled = enabled }
}

extension View {
    func pointingHand(_ enabled: Bool = true) -> some View {
        overlay(PointerCursorArea(enabled: enabled))
    }
}

struct PanelHairline: View {
    var vertical = false
    @Environment(\.displayScale) private var scale
    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.10))
            .frame(width: vertical ? 1 / scale : nil, height: vertical ? nil : 1 / scale)
            .accessibilityHidden(true)
    }
}
struct PanelTool: View {
    let icon: String
    let label: String
    var selected = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
                .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(hovered ? 0.95 : 0.65))
                .frame(width: 30, height: 29)
                .background(
                    selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(hovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .contentShape(Rectangle())
        }.buttonStyle(.plain).pointingHand().onHover { hovered = $0 }.help(label).accessibilityLabel(label)
    }
}
private struct Keycap: View {
    let text: String
    var body: some View {
        Text(verbatim: text).font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary).padding(.horizontal, 4).frame(minWidth: 18, minHeight: 16)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5) }
            .accessibilityHidden(true)
    }
}
private struct PanelPill: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.78)).padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.primary.opacity(configuration.isPressed ? 0.11 : 0.045), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5) }
            .contentShape(Capsule())
            .pointingHand()
    }
}

struct NoteBadge: View {
    let text: String
    var showsIcon = false

    var body: some View {
        HStack(spacing: 4) {
            if showsIcon { Image(systemName: "tag").imageScale(.small).accessibilityHidden(true) }
            Text(verbatim: text).lineLimit(1).truncationMode(.tail)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .frame(maxWidth: 110).fixedSize(horizontal: true, vertical: false)
        .background(Color.accentColor.opacity(0.11), in: Capsule())
        .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.20), lineWidth: 0.5) }
    }
}

private struct CategoryTab: View {
    let label: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Text(label).lineLimit(1).font(.system(size: 12, weight: selected ? .semibold : .medium))
                .padding(.horizontal, 12).frame(height: 25)
                .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(hovered ? 0.88 : 0.59))
                .background(
                    selected
                        ? Color.accentColor.opacity(0.12)
                        : (hovered ? Color.primary.opacity(0.06) : Color.clear),
                    in: Capsule()
                )
                .overlay { if selected { Capsule().strokeBorder(Color.accentColor.opacity(0.17), lineWidth: 0.5) } }
                .contentShape(Capsule())
        }.buttonStyle(.plain).pointingHand().onHover { hovered = $0 }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(selected ? "已选中" : "")
    }
}

private struct SourceFilterChip: View {
    let icon: String
    let label: String
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                Text(label)
                    .lineLimit(1)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
            }
            .padding(.horizontal, 9)
            .frame(height: 25)
            .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(hovered ? 0.88 : 0.56))
            .background(
                selected
                    ? Color.accentColor.opacity(0.12)
                    : (hovered ? Color.primary.opacity(0.06) : Color.clear),
                in: Capsule()
            )
            .overlay {
                Capsule().strokeBorder(
                    selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.08),
                    lineWidth: 0.5
                )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointingHand()
        .onHover { hovered = $0 }
        .help(selected ? "再次点击恢复显示全部来源" : "仅查看来自\(label)的记录")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HeaderWindowDrag: NSViewRepresentable {
    final class Surface: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {}
}

struct MainClipboardView: View {
    @ObservedObject var model: HistoryState
    @ObservedObject var settings: AppSettings
    @ObservedObject private var lanSync = AppDelegate.shared.lanSync
    @FocusState private var searchFocused: Bool
    private var orderedCategories: [Category] {
        Category.orderedTabs(groups: model.groups, savedOrder: settings.value.tabOrder)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.63))
                    .overlay { HeaderWindowDrag().accessibilityHidden(true) }
                TextField("检索 \(model.count) 条剪贴板历史", text: $model.query)
                    .textFieldStyle(.plain).font(.system(size: 18)).focused($searchFocused)
                if !model.query.isEmpty {
                    tool("xmark.circle.fill", "清空检索") {
                        model.query = ""
                        searchFocused = true
                    }
                }
                PanelHairline(vertical: true).frame(height: 18).padding(.horizontal, 2)
                HStack(spacing: 3) {
                    tool("rectangle.3.group", "管理分组") { model.sheet = .groups }
                    tool(settings.value.stayOpen ? "pin.fill" : "pin", "粘贴后保留主窗口", settings.value.stayOpen) {
                        settings.value.stayOpen.toggle()
                    }
                    tool("macwindow.on.rectangle", "悬浮剪贴板") { AppDelegate.shared.toggleMini() }
                    tool(
                        "iphone.radiowaves.left.and.right",
                        lanSync.isRunning
                            ? (lanSync.onlinePeerCount > 0 ? "跨端剪贴板（已连接 \(lanSync.onlinePeerCount) 台手机）" : "跨端剪贴板（已开启）")
                            : "跨端剪贴板",
                        lanSync.isRunning
                    ) { model.sheet = .lanSync }
                        .overlay(alignment: .topTrailing) {
                            if lanSync.isRunning && lanSync.onlinePeerCount > 0 {
                                Text("\(lanSync.onlinePeerCount)")
                                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 3.5)
                                    .frame(minWidth: 13.5, minHeight: 13.5)
                                    .background(Color.green, in: Capsule())
                                    .overlay {
                                        Capsule().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1)
                                    }
                                    .offset(x: 2, y: -2)
                                    .allowsHitTesting(false)
                            }
                        }
                    tool("gearshape", "设置") { AppDelegate.shared.openSettings() }
                }
            }.padding(.leading, 19).padding(.trailing, 14).padding(.top, 11).padding(.bottom, 7)
                .background { HeaderWindowDrag().accessibilityHidden(true) }
            HStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(orderedCategories, id: \.self) { category in
                                CategoryTab(label: category.label(in: model.groups), selected: model.category == category) {
                                    model.category = category
                                }.id(category)
                            }
                        }.padding(.leading, 16).padding(.trailing, 8).padding(.bottom, 10)
                    }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
                        .onChange(of: model.category) { _, target in
                            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(target, anchor: .center) }
                        }
                }
                PanelHairline(vertical: true)
                    .frame(height: 15)
                    .padding(.bottom, 10)
                    .padding(.trailing, 8)
                HStack(spacing: 4) {
                    SourceFilterChip(icon: "laptopcomputer", label: "本机", selected: model.sourceFilter == .local) {
                        model.sourceFilter = (model.sourceFilter == .local) ? .all : .local
                    }
                    SourceFilterChip(icon: "iphone", label: "手机", selected: model.sourceFilter == .phone) {
                        model.sourceFilter = (model.sourceFilter == .phone) ? .all : .phone
                    }
                }
                .padding(.trailing, 14)
                .padding(.bottom, 10)
            }
            PanelHairline()
            GeometryReader { geometry in
                if case .group = model.category {
                    ZStack {
                        DotPaper()
                        if model.items.isEmpty {
                            VStack(spacing: 10) {
                                ContentUnavailableView(
                                    model.query.isEmpty && model.sourceFilter == .all ? "该分组暂无记录" : "没有匹配的记录",
                                    systemImage: model.query.isEmpty && model.sourceFilter == .all ? "rectangle.3.group" : "magnifyingglass",
                                    description: Text(
                                        model.sourceFilter != .all
                                            ? "当前筛选仅显示「\(model.sourceFilter.label)」来源"
                                            : (model.query.isEmpty ? "右键任意历史记录即可加入该分组" : "试试其他关键词")
                                    ))
                                if model.sourceFilter != .all {
                                    Button("查看全部来源") { model.sourceFilter = .all }
                                        .buttonStyle(PanelPill())
                                }
                            }
                        } else {
                            PinboardCardGrid(model: model, settings: settings)
                        }
                    }
                } else {
                    HStack(spacing: 0) {
                        Timeline(model: model, settings: settings)
                            .frame(width: max(230, min(geometry.size.width * 0.39, 370)))
                        PanelHairline(vertical: true)
                        ZStack {
                            DotPaper()
                            if model.active, let item = model.current {
                                PreviewPane(model: model, item: item).id(item.id)
                            } else if model.items.isEmpty {
                                VStack(spacing: 10) {
                                    ContentUnavailableView(
                                        model.query.isEmpty && model.sourceFilter == .all ? "暂无记录" : "没有匹配的记录",
                                        systemImage: model.sourceFilter == .phone
                                            ? "iphone"
                                            : (model.query.isEmpty && model.sourceFilter == .all ? "doc.on.clipboard" : "magnifyingglass"),
                                        description: Text(
                                            model.sourceFilter != .all
                                                ? "当前筛选仅显示「\(model.sourceFilter.label)」来源"
                                                : (model.query.isEmpty ? "复制的内容会出现在这里" : "试试其他关键词或分类")
                                        ))
                                    if model.sourceFilter != .all {
                                        Button("查看全部来源") { model.sourceFilter = .all }
                                            .buttonStyle(PanelPill())
                                    }
                                }
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                        .clipped()
                    }
                }
            }
            if model.multi { MultiBar(model: model) }
        }
        .ignoresSafeArea()
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
        .onChange(of: model.focus) { searchFocused = true }
        .sheet(item: $model.sheet) { sheet in ClipSheetView(sheet: sheet, model: model, settings: settings) }
    }
    private func tool(_ icon: String, _ label: String, _ on: Bool = false, _ action: @escaping () -> Void) -> some View
    {
        PanelTool(icon: icon, label: label, selected: on, action: action)
    }

}

struct Timeline: View {
    private static let topID = "__timeline_top__"
    @ObservedObject var model: HistoryState
    @ObservedObject var settings: AppSettings
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1).id(Self.topID)
                    LazyVStack(spacing: 3) {
                        ForEach(model.items) { item in
                            HistoryRow(item: item, model: model)
                                .onHover { inside in
                                    if inside && model.active && settings.value.hover && !model.multi && !model.mini
                                        && !model.editing
                                        && model.sheet == nil
                                    {
                                        model.selected = item.id
                                    }
                                }
                                .onAppear { if item.id == model.items.last?.id { model.loadMore() } }
                                .id(item.id)
                        }
                    }.padding(.horizontal, 8).padding(.top, 7).padding(.bottom, 8)
                }
            }
            .onAppear {
                proxy.scrollTo(Self.topID, anchor: .top)
            }
            .onChange(of: model.scrollTopToken) {
                proxy.scrollTo(Self.topID, anchor: .top)
            }
            .onChange(of: model.keyboardSelection) { if let id = model.selected { proxy.scrollTo(id) } }
        }
    }
}

private struct PinboardCardGrid: View {
    private static let topID = "__pinboard_grid_top__"
    private static let columns = [GridItem(.adaptive(minimum: 225, maximum: 320), spacing: 10)]
    @ObservedObject var model: HistoryState
    @ObservedObject var settings: AppSettings

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 1).id(Self.topID)
                    LazyVGrid(columns: Self.columns, spacing: 10) {
                        ForEach(model.items) { item in
                            PinboardCard(item: item, model: model)
                                .onHover { inside in
                                    if inside && model.active && !model.editing && model.sheet == nil {
                                        model.selected = item.id
                                    }
                                }
                                .onAppear { if item.id == model.items.last?.id { model.loadMore() } }
                                .id(item.id)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 13)
                    .padding(.bottom, 14)
                }
            }
            .onAppear {
                proxy.scrollTo(Self.topID, anchor: .top)
            }
            .onChange(of: model.scrollTopToken) {
                proxy.scrollTo(Self.topID, anchor: .top)
            }
            .onChange(of: model.keyboardSelection) { if let id = model.selected { proxy.scrollTo(id) } }
        }
    }
}

private struct PinboardCard: View {
    let item: ClipboardItem
    @ObservedObject var model: HistoryState
    @State private var thumbnail: NSImage?
    @State private var fileThumbnail: NSImage?
    @State private var hovered = false

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dayFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()
    private var relativeTime: String {
        let cal = Calendar.current
        if cal.isDateInToday(item.time) { return Self.timeFmt.string(from: item.time) }
        if cal.isDateInYesterday(item.time) { return "昨天" }
        let days =
            cal.dateComponents([.day], from: cal.startOfDay(for: item.time), to: cal.startOfDay(for: Date())).day ?? 0
        return (2...6).contains(days) ? "\(days) 天前" : Self.dayFmt.string(from: item.time)
    }
    private var isSelected: Bool { model.selected == item.id }
    private var isChecked: Bool { model.multi && model.checked.contains(item.id) }
    private var hasURL: Bool { item.kind == .text && item.preview.webURL != nil }
    private var isShortSingleLineText: Bool {
        item.kind == .text && !hasURL && item.preview.count <= 32 && !item.preview.contains("\n")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if model.multi {
                    if let order = model.checked.firstIndex(of: item.id) {
                        Text("\(order + 1)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .frame(width: 17, height: 17)
                            .background(Color.accentColor, in: Circle())
                    } else {
                        Image(systemName: "circle")
                            .font(.system(size: 14))
                            .foregroundStyle(Color.secondary.opacity(0.6))
                            .frame(width: 17, height: 17)
                    }
                }
                if !item.note.isEmpty {
                    NoteBadge(text: item.note)
                } else if let host = item.preview.webURL?.host {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.system(size: 10))
                        Text(host)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: item.kind.symbol)
                            .font(.system(size: 10))
                        Text(item.kind == .text ? "文本" : item.kind == .image ? "图片" : "文件")
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                }
                Spacer(minLength: 4)
                if item.favorite { Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(.orange) }
                if item.pinned { Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Color.accentColor) }
                if !model.multi {
                    Color.clear.frame(width: hasURL ? 50 : 24, height: 22)
                }
            }

            Group {
                switch item.kind {
                case .image:
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else {
                        Image(systemName: "photo")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .file:
                    HStack(spacing: 8) {
                        if let fileThumbnail {
                            Image(nsImage: fileThumbnail)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 38, height: 38)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else if let path = item.firstFilePath {
                            Image(nsImage: FileRowVisualCache.shared.icon(path: path))
                                .resizable()
                                .frame(width: 32, height: 32)
                        } else {
                            Image(systemName: "doc.fill").font(.title3).foregroundStyle(.secondary)
                        }
                        Text(item.preview)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                case .text:
                    if hasURL {
                        Text(item.preview)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.blue)
                            .underline(hovered)
                            .lineLimit(3)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        Text(item.preview)
                            .font(
                                isShortSingleLineText
                                    ? .system(size: 14, weight: .semibold, design: .monospaced)
                                    : .system(size: 12.5)
                            )
                            .foregroundStyle(Color.primary)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
            .frame(height: 54)

            HStack(spacing: 6) {
                Text(item.app.isEmpty ? relativeTime : "\(relativeTime) · \(item.app)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if hovered && !model.multi {
                    Text("单击粘贴")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isChecked {
                shape
                    .fill(Color.accentColor.opacity(isSelected ? 0.14 : 0.09))
                    .overlay { shape.strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 1) }
            } else {
                shape
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(hovered || isSelected ? 0.92 : 0.72))
                    .overlay {
                        shape.strokeBorder(
                            hovered || isSelected
                                ? Color.accentColor.opacity(0.38)
                                : Color.primary.opacity(0.09),
                            lineWidth: hovered || isSelected ? 1 : 0.6
                        )
                    }
            }
        }
        .shadow(color: .black.opacity(hovered || isSelected ? 0.08 : 0.03), radius: hovered || isSelected ? 6 : 2, y: 1.5)
        .overlay(
            RowMouse(
                click: { model.handleClick(item, modifiers: $0) },
                menu: { model.menu(item, at: $0, view: $1) },
                drag: { HistoryRow.makeDragItems(for: item, db: model.db, thumb: thumbnail ?? fileThumbnail) }
            )
        )
        .overlay(alignment: .topTrailing) {
            if !model.multi {
                HStack(spacing: 4) {
                    if hasURL {
                        Button {
                            let fullURL = (try? model.db.payload(item.id).body.webURL) ?? item.preview.webURL
                            if let url = fullURL {
                                AppDelegate.shared.openURL(url, fromMini: model.mini)
                            }
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 24, height: 24)
                                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointingHand()
                        .help("在浏览器中打开")
                    }
                    Button {
                        model.menu(item, atMouse: true)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(Color.primary.opacity(hovered || isSelected ? 0.07 : 0.03), in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointingHand()
                    .help("操作 (⌘K)")
                }
                .padding(.top, 9)
                .padding(.trailing, 9)
            }
        }
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAction { model.choose(item, plain: false) }
        .task(id: model.active) {
            if model.active && item.kind == .image {
                let db = model.db
                let hash = item.hash
                let dimension = max(item.width, item.height)
                let img = await Task.detached(priority: .utility) { db.thumbnail(hash, originalDimension: dimension) }.value
                if !Task.isCancelled { thumbnail = img }
            } else if model.active && item.kind == .file, let path = item.firstFilePath {
                if let cached = FileRowVisualCache.shared.cachedThumbnail(path: path) {
                    fileThumbnail = cached
                } else {
                    let thumb = await Task.detached(priority: .utility) {
                        FileRowVisualCache.shared.thumbnailIfImage(path: path)
                    }.value
                    if !Task.isCancelled { fileThumbnail = thumb }
                }
            } else if model.active && item.kind == .text, let path = item.firstRichImagePath {
                if let cached = FileRowVisualCache.shared.cachedThumbnail(path: path) {
                    fileThumbnail = cached
                } else {
                    let thumb = await Task.detached(priority: .utility) {
                        FileRowVisualCache.shared.thumbnailIfImage(path: path)
                    }.value
                    if !Task.isCancelled { fileThumbnail = thumb }
                }
            } else {
                thumbnail = nil
                fileThumbnail = nil
            }
        }
    }
}

private struct HistoryRow: View {
    let item: ClipboardItem
    @ObservedObject var model: HistoryState
    @State private var thumbnail: NSImage?
    @State private var fileThumbnail: NSImage?
    private var thumbSize: CGSize {
        let ratio = CGFloat(max(1, item.width)) / CGFloat(max(1, item.height))
        let width = min(model.mini ? 175.0 : 220.0, ratio * 76)
        return CGSize(width: width < 36 ? 44 : width, height: max(24, min(76, width / ratio)))
    }
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f
    }()
    private var time: String {
        let cal = Calendar.current
        if cal.isDateInToday(item.time) { return Self.time.string(from: item.time) }
        if cal.isDateInYesterday(item.time) { return "昨天" }
        let days =
            cal.dateComponents([.day], from: cal.startOfDay(for: item.time), to: cal.startOfDay(for: Date())).day ?? 0
        return (2...6).contains(days) ? "\(days) 天前" : Self.day.string(from: item.time)
    }
    var body: some View {
        HStack(spacing: 7) {
            if model.multi {
                if let order = model.checked.firstIndex(of: item.id) {
                    Text("\(order + 1)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(width: 17, height: 17)
                        .background(Color.accentColor, in: Circle())
                } else {
                    Image(systemName: "circle")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .frame(width: 17, height: 17)
                }
            }
            Text(time).font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(.secondary).frame(
                width: 38, alignment: .leading)
            if item.kind == .file {
                if let fileThumbnail {
                    Image(nsImage: fileThumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 24, height: 24)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        }
                } else if let path = item.firstFilePath {
                    Image(nsImage: FileRowVisualCache.shared.icon(path: path))
                        .resizable()
                        .frame(width: 19, height: 19)
                } else {
                    Image(systemName: "doc.fill").foregroundStyle(.secondary)
                }
            } else if item.kind == .text && item.richImageCount > 0 {
                if let fileThumbnail {
                    Image(nsImage: fileThumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                        }
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                }
            }
            if !item.note.isEmpty { NoteBadge(text: item.note) }
            if item.kind == .image {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                GeometryReader { area in
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: item.note.isEmpty ? .fill : .fit)
                            .frame(width: area.size.width, height: area.size.height, alignment: .top)
                    } else {
                        Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(idealWidth: thumbSize.width, maxWidth: thumbSize.width)
                .frame(height: thumbSize.height)
                .background(.background).clipShape(shape)
                .overlay { shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.08), radius: 1.5, y: 1)
                .accessibilityLabel("图片")
            } else {
                Text(item.preview).lineLimit(1)
                    .truncationMode(item.kind == .file ? .middle : .tail)
                    .foregroundStyle(item.preview.webURL == nil ? Color.primary : Color.blue)
                    .underline(item.preview.webURL != nil).font(.system(size: 13))
            }
            Spacer(minLength: 1)
            if item.kind == .text && item.richImageCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("\(item.richImageCount)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.11), in: Capsule())
            }
            if item.favorite { Image(systemName: "star.fill").font(.system(size: 10)).foregroundStyle(.orange) }
            if item.pinned { Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Color.accentColor) }
            if item.kind == .text && item.preview.webURL != nil && model.selected == item.id && !model.mini
                && !model.multi
            {
                Color.clear.frame(width: 24, height: 24)
            }
        }
        .padding(.horizontal, 10).frame(height: item.kind == .image ? thumbSize.height + 14 : 35)
        .background {
            let isChecked = model.multi && model.checked.contains(item.id)
            if isChecked {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.opacity(model.selected == item.id ? 0.14 : 0.09))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11).strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.6)
                    }
            } else if model.selected == item.id {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
                    .overlay { RoundedRectangle(cornerRadius: 11).fill(Color.accentColor.opacity(0.045)) }
                    .overlay {
                        RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    }
            }
        }
        .overlay(
            RowMouse(
                click: { model.handleClick(item, modifiers: $0) },
                menu: { model.menu(item, at: $0, view: $1) },
                drag: { Self.makeDragItems(for: item, db: model.db, thumb: thumbnail ?? fileThumbnail) }
            )
        )
        .overlay(alignment: .trailing) {
            if item.kind == .text && item.preview.webURL != nil && model.selected == item.id && !model.mini
                && !model.multi
            {
                Button {
                    let fullURL = (try? model.db.payload(item.id).body.webURL) ?? item.preview.webURL
                    if let url = fullURL {
                        AppDelegate.shared.openURL(url, fromMini: model.mini)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24, height: 24)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHand()
                .help("在浏览器中打开")
                .padding(.trailing, 8)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction { model.choose(item, plain: false) }
        .task(id: model.active) {
            if model.active && item.kind == .image {
                let db = model.db
                let hash = item.hash
                let dimension = max(item.width, item.height)
                let image = await Task.detached(priority: .utility) { db.thumbnail(hash, originalDimension: dimension) }.value
                if !Task.isCancelled { thumbnail = image }
            } else if model.active && item.kind == .file, let path = item.firstFilePath {
                if let cached = FileRowVisualCache.shared.cachedThumbnail(path: path) {
                    fileThumbnail = cached
                } else {
                    let thumb = await Task.detached(priority: .utility) {
                        FileRowVisualCache.shared.thumbnailIfImage(path: path)
                    }.value
                    if !Task.isCancelled { fileThumbnail = thumb }
                }
            } else if model.active && item.kind == .text, let path = item.firstRichImagePath {
                if let cached = FileRowVisualCache.shared.cachedThumbnail(path: path) {
                    fileThumbnail = cached
                } else {
                    let thumb = await Task.detached(priority: .utility) {
                        FileRowVisualCache.shared.thumbnailIfImage(path: path)
                    }.value
                    if !Task.isCancelled { fileThumbnail = thumb }
                }
            } else {
                thumbnail = nil
                fileThumbnail = nil
            }
        }
    }

    static func makeDragItems(for item: ClipboardItem, db: DatabaseManager, thumb: NSImage?) -> [NSDraggingItem] {
        switch item.kind {
        case .image:
            let url = db.imageURL(item.hash)
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let dragItem = NSDraggingItem(pasteboardWriter: url as NSURL)
            let preview = thumb ?? NSImage(contentsOf: url)
            let size = NSSize(width: 64, height: 64)
            dragItem.setDraggingFrame(NSRect(origin: .zero, size: size), contents: preview)
            return [dragItem]
        case .file:
            let paths = (try? db.payload(item.id).files) ?? (item.firstFilePath.map { [$0] } ?? [])
            let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
            guard !existing.isEmpty else { return [] }
            return existing.enumerated().map { idx, path in
                let dragItem = NSDraggingItem(pasteboardWriter: URL(fileURLWithPath: path) as NSURL)
                let img = (idx == 0 ? thumb : nil) ?? FileRowVisualCache.shared.icon(path: path)
                let size = NSSize(width: 48, height: 48)
                dragItem.setDraggingFrame(NSRect(x: CGFloat(idx * 4), y: CGFloat(idx * -4), width: size.width, height: size.height), contents: img)
                return dragItem
            }
        case .text:
            let text = (try? db.payload(item.id).body) ?? item.preview
            guard !text.isEmpty else { return [] }
            let dragItem = NSDraggingItem(pasteboardWriter: text as NSString)
            let icon = NSWorkspace.shared.icon(for: .plainText)
            dragItem.setDraggingFrame(NSRect(origin: .zero, size: NSSize(width: 36, height: 36)), contents: icon)
            return [dragItem]
        }
    }
}

private struct RowMouse: NSViewRepresentable {
    var click: (NSEvent.ModifierFlags) -> Void
    var menu: (NSEvent, NSView) -> Void
    var drag: () -> [NSDraggingItem]
    class Surface: NSView, NSDraggingSource {
        var click: ((NSEvent.ModifierFlags) -> Void)?
        var showMenu: ((NSEvent, NSView) -> Void)?
        var dragItems: (() -> [NSDraggingItem])?
        private var tracking: NSTrackingArea?
        private var inside = false
        private var downPoint: NSPoint?
        private var downEvent: NSEvent?
        private var downFlags: NSEvent.ModifierFlags = []
        private var didStartDrag = false
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
        deinit {
            if inside {
                DispatchQueue.main.async { PointerCursorTracker.shared.leave() }
            }
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
            -> NSDragOperation
        {
            .copy
        }
        override func mouseDown(with event: NSEvent) {
            let flags = event.modifierFlags.union(NSEvent.modifierFlags).intersection(.deviceIndependentFlagsMask)
            if flags.contains(.control) {
                downPoint = nil
                downEvent = nil
                showMenu?(event, self)
                return
            }
            downPoint = convert(event.locationInWindow, from: nil)
            downEvent = event
            downFlags = flags
            didStartDrag = false
        }
        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let start = downPoint, let originEvent = downEvent else { return }
            let current = convert(event.locationInWindow, from: nil)
            let dist = hypot(current.x - start.x, current.y - start.y)
            guard dist >= 5 else { return }
            didStartDrag = true
            guard let items = dragItems?(), !items.isEmpty else { return }
            for item in items {
                var frame = item.draggingFrame
                frame.origin = NSPoint(
                    x: current.x - frame.width / 2 + frame.origin.x,
                    y: current.y - frame.height / 2 + frame.origin.y
                )
                item.draggingFrame = frame
            }
            beginDraggingSession(with: items, event: originEvent, source: self)
        }
        override func mouseUp(with event: NSEvent) {
            defer {
                downPoint = nil
                downEvent = nil
                didStartDrag = false
            }
            guard !didStartDrag, downPoint != nil else { return }
            let flags = event.modifierFlags.union(NSEvent.modifierFlags).union(downFlags)
                .intersection(.deviceIndependentFlagsMask)
            click?(flags)
        }
        override func rightMouseDown(with event: NSEvent) { showMenu?(event, self) }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ v: Surface, context: Context) {
        v.click = click
        v.showMenu = menu
        v.dragItems = drag
    }
}

private struct DotPaper: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        Canvas { ctx, size in
            var p = Path()
            for y in stride(from: 5.0, to: size.height, by: 14) {
                for x in stride(from: 5.0, to: size.width, by: 14) {
                    p.addEllipse(in: CGRect(x: x, y: y, width: 1.35, height: 1.35))
                }
            }
            ctx.fill(p, with: .color(Color.primary.opacity(scheme == .dark ? 0.18 : 0.16)))
        }.background(Color.white.opacity(scheme == .dark ? 0.018 : 0.12)).allowsHitTesting(false)
    }
}

private struct PreviewPane: View {
    @ObservedObject var model: HistoryState
    let item: ClipboardItem
    @State private var detail: ClipPayload?
    @State private var image: NSImage?
    @State private var richImages: [(source: RichImageSource, preview: NSImage?)] = []
    @State private var richVideos: [(source: RichVideoSource, cover: NSImage?)] = []
    @State private var activeFileIndex = 0
    @State private var draft = ""
    @State private var lineCopy = false
    @State private var extractingOCR = false
    @State private var failure: String?
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()
    private func activeFilePath(in p: ClipPayload) -> String? {
        guard !p.files.isEmpty else { return nil }
        let idx = min(max(0, activeFileIndex), p.files.count - 1)
        return p.files[idx]
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let p = detail {
                HStack(spacing: 6) {
                    if p.note.isEmpty {
                        Button { model.sheet = .note(p) } label: { Label("备注", systemImage: "tag") }
                            .buttonStyle(PanelPill()).pointingHand().help("添加备注")
                    } else {
                        Button { model.sheet = .note(p) } label: { NoteBadge(text: p.note, showsIcon: true) }
                            .buttonStyle(.plain).pointingHand().help("编辑备注").accessibilityLabel("编辑备注，" + p.note)
                    }
                    Spacer(minLength: 0)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { actions(p) }.fixedSize()
                        HStack(spacing: 6) { actions(p) }.labelStyle(.iconOnly)
                    }
                }
                .buttonStyle(PanelPill()).controlSize(.small).padding([.top, .horizontal], 12)
                Group {
                    switch p.kind {
                    case .text:
                        if model.editing {
                            TextEditor(text: $draft).font(.body).padding(10)
                        } else if !richImages.isEmpty || !richVideos.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 12) {
                                    let trimmedBody = p.body.trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !trimmedBody.isEmpty {
                                        Text(trimmedBody)
                                            .font(.system(size: 13.5))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 10)
                                            .background(
                                                Color.primary.opacity(0.035),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            )
                                    }
                                    if !richVideos.isEmpty {
                                        HStack(spacing: 6) {
                                            Label("内嵌视频（\(richVideos.count) 个）", systemImage: "video")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                            Spacer(minLength: 0)
                                            Text(richVideos.contains(where: { $0.source.localPath != nil })
                                                ? "回车粘贴文字+视频，或抽关键帧贴图"
                                                : "在飞书点击下载后自动关联原视频")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.tertiary)
                                        }
                                        ForEach(Array(richVideos.enumerated()), id: \.offset) { idx, entry in
                                            let v = entry.source
                                            VStack(alignment: .leading, spacing: 7) {
                                                if let path = v.localPath, FileManager.default.fileExists(atPath: path) {
                                                    SilentVideoPreview(url: URL(fileURLWithPath: path))
                                                        .frame(maxWidth: .infinity)
                                                        .frame(height: 220)
                                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                        .overlay {
                                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                                        }
                                                        .onDrag {
                                                            NSItemProvider(contentsOf: URL(fileURLWithPath: path))
                                                                ?? NSItemProvider()
                                                        }
                                                } else if let cover = entry.cover {
                                                    ZStack {
                                                        Image(nsImage: cover)
                                                            .resizable()
                                                            .interpolation(.high)
                                                            .scaledToFit()
                                                            .frame(maxWidth: .infinity, maxHeight: 220)
                                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                        Image(systemName: "play.circle.fill")
                                                            .font(.system(size: 38))
                                                            .foregroundStyle(.white.opacity(0.9))
                                                            .shadow(radius: 4)
                                                    }
                                                }
                                                HStack(spacing: 6) {
                                                    Text("视频 \(idx + 1)")
                                                        .font(.system(size: 10.5, weight: .medium))
                                                        .foregroundStyle(.secondary)
                                                    if !v.formattedDuration.isEmpty {
                                                        Text(v.formattedDuration)
                                                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                                            .monospacedDigit()
                                                            .foregroundStyle(Color.accentColor)
                                                            .padding(.horizontal, 5)
                                                            .padding(.vertical, 1)
                                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                                    }
                                                    if v.localPath != nil {
                                                        Text("已关联本地视频")
                                                            .font(.system(size: 10))
                                                            .foregroundStyle(.green)
                                                    } else if RichVideoDownloader.isAvailable && !v.mediaKey.isEmpty {
                                                        Text("待拉取原视频")
                                                            .font(.system(size: 10))
                                                            .foregroundStyle(.orange)
                                                    } else {
                                                        Text("未下载（点飞书下载可自动关联）")
                                                            .font(.system(size: 10))
                                                            .foregroundStyle(.orange)
                                                    }
                                                    Spacer(minLength: 0)
                                                    if let path = v.localPath, FileManager.default.fileExists(atPath: path) {
                                                        Button("抽 4 帧贴图") {
                                                            AppDelegate.shared.pasteRichVideoKeyframes(
                                                                item, frameCount: 4, mini: model.mini)
                                                        }
                                                        .buttonStyle(PanelPill())
                                                        .controlSize(.mini)
                                                        .pointingHand()
                                                        Button("复制视频") {
                                                            PasteEngine.copyFile(path: path)
                                                        }
                                                        .buttonStyle(PanelPill())
                                                        .controlSize(.mini)
                                                        .pointingHand()
                                                        Button("粘贴视频") {
                                                            AppDelegate.shared.pasteRichVideoFile(
                                                                path, itemID: item.id, mini: model.mini)
                                                        }
                                                        .buttonStyle(PanelPill())
                                                        .controlSize(.mini)
                                                        .pointingHand()
                                                    } else if RichVideoDownloader.isAvailable && !v.mediaKey.isEmpty {
                                                        Button("拉取原视频") {
                                                            AppDelegate.shared.fetchRichVideo(v, forItemHash: p.hash) { _ in }
                                                        }
                                                        .buttonStyle(PanelPill())
                                                        .controlSize(.mini)
                                                        .pointingHand()
                                                    }
                                                }
                                            }
                                            .padding(8)
                                            .background(
                                                Color.primary.opacity(0.025),
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            )
                                            .overlay {
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                                            }
                                        }
                                    }
                                    if !richImages.isEmpty {
                                        HStack(spacing: 6) {
                                            Label("内嵌图片（\(richImages.count) 张）", systemImage: "photo.on.rectangle.angled")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                            Spacer(minLength: 0)
                                            Text("回车自动按顺序粘贴图文")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    ForEach(Array(richImages.enumerated()), id: \.offset) { idx, entry in
                                        let isGIF = entry.source.fileExtension.lowercased() == "gif"
                                        VStack(alignment: .leading, spacing: 6) {
                                            if isGIF, let path = entry.source.localPath,
                                                FileManager.default.fileExists(atPath: path)
                                            {
                                                AnimatedImagePreview(url: URL(fileURLWithPath: path))
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 220)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                    .overlay {
                                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                                    }
                                                    .onDrag {
                                                        NSItemProvider(contentsOf: URL(fileURLWithPath: path))
                                                            ?? NSItemProvider()
                                                    }
                                            } else if let img = entry.preview {
                                                Image(nsImage: img)
                                                    .resizable()
                                                    .interpolation(.high)
                                                    .scaledToFit()
                                                    .frame(maxWidth: .infinity, maxHeight: 240, alignment: .center)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                    .overlay {
                                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                                                    }
                                                    .onDrag {
                                                        if let path = entry.source.localPath {
                                                            return NSItemProvider(contentsOf: URL(fileURLWithPath: path))
                                                                ?? NSItemProvider()
                                                        }
                                                        return NSItemProvider()
                                                    }
                                            }
                                            HStack(spacing: 6) {
                                                Text("图 \(idx + 1)")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                                if isGIF {
                                                    Text("GIF")
                                                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                                        .foregroundStyle(Color.accentColor)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                                }
                                                if let img = entry.preview {
                                                    Text("\(Int(img.size.width)) × \(Int(img.size.height))")
                                                        .font(.system(size: 10))
                                                        .foregroundStyle(.tertiary)
                                                        .monospacedDigit()
                                                }
                                                Spacer(minLength: 0)
                                                Button("复制此图") {
                                                    PasteEngine.copyImage(from: entry.source)
                                                }
                                                .buttonStyle(PanelPill())
                                                .controlSize(.mini)
                                                .pointingHand()
                                                Button("粘贴此图") {
                                                    AppDelegate.shared.pasteRichSingleImage(
                                                        entry.source, itemID: item.id, mini: model.mini)
                                                }
                                                .buttonStyle(PanelPill())
                                                .controlSize(.mini)
                                                .pointingHand()
                                            }
                                        }
                                        .padding(8)
                                        .background(
                                            Color.primary.opacity(0.025),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        )
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                                        }
                                    }
                                }
                                .padding(14)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            SelectableText(text: p.body, copyParagraph: lineCopy).padding(14)
                        }
                    case .image:
                        if let image {
                            Image(nsImage: image).resizable().interpolation(.high).scaledToFit().padding(12).frame(
                                maxWidth: .infinity, maxHeight: .infinity)
                                .onDrag {
                                    NSItemProvider(contentsOf: model.db.imageURL(p.hash)) ?? NSItemProvider()
                                }
                        } else {
                            Spacer()
                        }
                        if !p.qr.isEmpty {
                            HStack {
                                Image(systemName: "qrcode")
                                Text(p.qr).lineLimit(2).textSelection(.enabled)
                                Spacer()
                                Button("复制") { PasteEngine.copyText(p.qr) }.pointingHand()
                                if let url = p.qr.webURL { Link("打开", destination: url).pointingHand() }
                            }.padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9)).padding(
                                10)
                        }
                    case .file:
                        VStack(alignment: .leading, spacing: 0) {
                            if let path = activeFilePath(in: p) {
                                FilePreviewCanvas(url: URL(fileURLWithPath: path))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                PanelHairline()
                                VStack(alignment: .leading, spacing: 6) {
                                    if p.files.count > 1 {
                                        ScrollView(.horizontal) {
                                            HStack(spacing: 5) {
                                                ForEach(Array(p.files.enumerated()), id: \.offset) { idx, filePath in
                                                    let selected = idx == min(max(0, activeFileIndex), p.files.count - 1)
                                                    Button {
                                                        activeFileIndex = idx
                                                    } label: {
                                                        HStack(spacing: 4) {
                                                            Image(nsImage: NSWorkspace.shared.icon(forFile: filePath))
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
                                        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                                            .resizable()
                                            .frame(width: 18, height: 18)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                                .font(.system(size: 11.5, weight: .medium))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(path)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .textSelection(.enabled)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .help(path)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.primary.opacity(0.018))
                            } else {
                                ContentUnavailableView("无文件路径", systemImage: "doc")
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else if let failure {
                Text(failure).padding()
            } else {
                Spacer()
            }
            if detail?.kind != .file && richImages.isEmpty && richVideos.isEmpty {
                Spacer(minLength: 0)
            }
            PanelHairline()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(status).lineLimit(1)
                    Text("\(Self.stamp.string(from:item.time))  来自 \(item.app.isEmpty ? "未知应用" : item.app)").lineLimit(
                        1)
                }.font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.menu(item)
                } label: {
                    HStack(spacing: 6) {
                        Text("操作")
                        Keycap(text: "⌘K")
                    }
                }.buttonStyle(PanelPill()).accessibilityLabel("操作 ⌘K")
            }.padding(.horizontal, 14).padding(.vertical, 9).background(Color.primary.opacity(0.022))
        }.task(id: model.version) { await load() }
            .onDisappear { model.editing = false }
    }
    @ViewBuilder private func actions(_ p: ClipPayload) -> some View {
        switch p.kind {
        case .text:
            if model.editing {
                Button("取消") { model.editing = false }
                Button("保存") { save() }.buttonStyle(.borderedProminent).pointingHand()
            } else {
                if richVideos.contains(where: { $0.source.localPath != nil }) {
                    Button {
                        AppDelegate.shared.paste(item, plain: false, mini: model.mini)
                    } label: {
                        Label("贴文字+视频", systemImage: "video.badge.plus")
                    }.help("依次粘贴文字与视频文件")
                    Button {
                        AppDelegate.shared.pasteRichVideoKeyframes(item, frameCount: 4, mini: model.mini)
                    } label: {
                        Label("抽帧贴图", systemImage: "rectangle.grid.2x2")
                    }.help("抽取 4 张视频关键帧并与文字一起粘贴")
                } else if !richImages.isEmpty {
                    Button {
                        AppDelegate.shared.paste(item, plain: false, mini: model.mini)
                    } label: {
                        Label("粘贴图文", systemImage: "doc.on.clipboard")
                    }.help("依次粘贴文字和全部 \(richImages.count) 张图片")
                    Button {
                        AppDelegate.shared.pasteRichImagesOnly(item, mini: model.mini)
                    } label: {
                        Label("仅贴图", systemImage: "photo.on.rectangle")
                    }.help("仅粘贴全部 \(richImages.count) 张图片")
                }
                if let url = p.body.webURL {
                    Button { AppDelegate.shared.openURL(url, fromMini: model.mini) } label: {
                        Label("浏览器打开", systemImage: "safari")
                    }.help("在浏览器中打开")
                }
                Button { lineCopy.toggle() } label: {
                    Label("点按复制段落", systemImage: lineCopy ? "checkmark" : "text.line.first.and.arrowtriangle.forward")
                }.tint(lineCopy ? .accentColor : .secondary).help("点按复制段落")
                Button {
                    draft = p.body
                    model.editing = true
                } label: { Label("编辑", systemImage: "pencil") }.help("编辑文本")
                Button {
                    AppDelegate.shared.toggleQuickPreview(item)
                } label: { Label("放大", systemImage: "arrow.up.left.and.arrow.down.right") }.help("大窗快览（空格 / ⌥Space）")
            }
        case .image:
            Button {
                extractingOCR = true
                AppDelegate.shared.extractOCR(forImageHash: p.hash, existingOCR: p.ocr, existingQR: p.qr) {
                    extractingOCR = false
                }
            } label: { Label(extractingOCR ? "识别中…" : "提取文字", systemImage: "text.viewfinder") }
                .disabled(extractingOCR)
                .help("提取图片中的文字并复制")
            Button {
                do { try AppDelegate.shared.pin(p.hash) } catch { HUD.shared.show(error.localizedDescription) }
            } label: { Label("屏幕贴图", systemImage: "pin") }.help("屏幕贴图")
            Button {
                AppDelegate.shared.toggleQuickPreview(item)
            } label: { Label("放大", systemImage: "arrow.up.left.and.arrow.down.right") }.help("大窗快览（空格 / ⌥Space）")
        case .file:
            if let path = activeFilePath(in: p), FilePreviewKind.isImageFile(path: path),
                FileManager.default.fileExists(atPath: path)
            {
                Button {
                    extractingOCR = true
                    AppDelegate.shared.extractOCR(forFileURL: URL(fileURLWithPath: path)) {
                        extractingOCR = false
                    }
                } label: { Label(extractingOCR ? "识别中…" : "提取文字", systemImage: "text.viewfinder") }
                    .disabled(extractingOCR)
                    .help("提取图片中的文字并复制")
            }
            if let path = activeFilePath(in: p), FileManager.default.fileExists(atPath: path) {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } label: {
                    Label("打开", systemImage: "arrow.up.right.square")
                }.help("使用默认应用打开")
            }
            if !p.files.isEmpty {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(p.files.map { URL(fileURLWithPath: $0) })
                } label: {
                    Label("在 Finder 中显示", systemImage: "folder")
                }.help("在 Finder 中显示")
            }
            Button {
                AppDelegate.shared.toggleQuickPreview(item)
            } label: { Label("放大", systemImage: "arrow.up.left.and.arrow.down.right") }.help("大窗快览（空格 / ⌥Space）")
        }
    }
    private var status: String {
        let bytes =
            item.bytes < 1024
            ? "\(item.bytes) B" : ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file)
        switch item.kind {
        case .text:
            if !richVideos.isEmpty {
                let resolved = richVideos.filter { $0.source.localPath != nil }.count
                let statusTag = resolved > 0 ? "已关联 \(resolved)/\(richVideos.count) 视频" : "待下载视频"
                return "图文视频 · \(detail?.body.count ?? 0) 字符 · \(statusTag)"
            }
            if !richImages.isEmpty {
                return "图文混合 · \(detail?.body.count ?? 0) 字符 · \(richImages.count) 张图"
            }
            return "\(detail?.body.count ?? 0) 字符 · \(bytes)"
        case .image: return "PNG \(item.width) × \(item.height) · \(bytes)"
        case .file: return "\(detail?.files.count ?? 0) 个文件 · \(bytes)"
        }
    }
    private func load() async {
        do {
            let db = model.db
            let id = item.id
            let job = Task.detached(priority: .userInitiated) {
                () throws -> (
                    ClipPayload, NSImage?, [(source: RichImageSource, preview: NSImage?)],
                    [(source: RichVideoSource, cover: NSImage?)]
                ) in
                try Task.checkCancellation()
                let p = try db.payload(id)
                try Task.checkCancellation()
                var image: NSImage?
                var rich: [(source: RichImageSource, preview: NSImage?)] = []
                var videos: [(source: RichVideoSource, cover: NSImage?)] = []
                if p.kind == .image {
                    image = NSImage(contentsOf: db.imageURL(p.hash))
                } else if p.kind == .text {
                    let blocks = PasteEngine.richBlocks(for: p)
                    let sources = blocks.compactMap { block -> RichImageSource? in
                        if case .image(let src) = block { return src }
                        return nil
                    }
                    rich = sources.map { src in
                        let preview: NSImage?
                        if let path = src.localPath,
                            let cg = DatabaseManager.scaled(URL(fileURLWithPath: path), limit: 960)
                        {
                            preview = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        } else if let data = src.loadData() {
                            preview = NSImage(data: data)
                        } else {
                            preview = nil
                        }
                        return (src, preview)
                    }
                    let vidSources = blocks.compactMap { block -> RichVideoSource? in
                        if case .video(let vid) = block { return vid }
                        return nil
                    }
                    videos = vidSources.map { vid in
                        let coverImg: NSImage?
                        if let cp = vid.coverPath,
                            let cg = DatabaseManager.scaled(URL(fileURLWithPath: cp), limit: 960)
                        {
                            coverImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        } else {
                            coverImg = nil
                        }
                        return (vid, coverImg)
                    }
                }
                return (p, image, rich, videos)
            }
            let result = try await withTaskCancellationHandler(
                operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled else { return }
            detail = result.0
            image = result.1
            richImages = result.2
            richVideos = result.3
            activeFileIndex = 0
            failure = nil
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
    private func save() {
        do {
            let targetID = try model.db.edit(item.id, text: draft)
            model.editing = false
            if targetID != item.id {
                model.selected = targetID
                HUD.shared.show("已合并到已有相同内容")
            }
            AppDelegate.shared.changed()
        } catch { HUD.shared.show(error.localizedDescription) }
    }
}

private struct SelectableText: NSViewRepresentable {
    let text: String
    let copyParagraph: Bool
    final class TextView: NSTextView {
        var copyParagraph = false { didSet { if oldValue != copyParagraph { window?.invalidateCursorRects(for: self) } } }
        var rendered: String?
        override func resetCursorRects() {
            if copyParagraph {
                addCursorRect(visibleRect, cursor: .pointingHand)
            } else {
                super.resetCursorRects()
            }
        }
        override func mouseDown(with event: NSEvent) {
            guard copyParagraph, !string.isEmpty else {
                super.mouseDown(with: event)
                return
            }
            let pos = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            let ns = string as NSString
            let range = ns.paragraphRange(for: NSRange(location: min(pos, ns.length - 1), length: 0))
            PasteEngine.copyText(ns.substring(with: range).trimmingCharacters(in: .newlines))
            HUD.shared.show("已复制段落")
        }
    }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let t = TextView(frame: .zero)
        t.isEditable = false
        t.isSelectable = true
        t.drawsBackground = false
        t.isVerticallyResizable = true
        t.isHorizontallyResizable = false
        t.autoresizingMask = [.width]
        t.textContainer?.widthTracksTextView = true
        t.textContainerInset = NSSize(width: 3, height: 3)
        scroll.documentView = t
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let t = scroll.documentView as? TextView else { return }
        t.copyParagraph = copyParagraph
        guard t.rendered != text else { return }
        t.rendered = text
        let styled = NSMutableAttributedString(
            string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            detector.enumerateMatches(in: text, range: NSRange(location: 0, length: styled.length)) { m, _, _ in
                if let m, let url = m.url, ["https", "http", "mailto"].contains(url.scheme ?? "") {
                    styled.addAttribute(.link, value: url, range: m.range)
                }
            }
        }
        t.textStorage?.setAttributedString(styled)
    }
}

private struct MultiBar: View {
    @ObservedObject var model: HistoryState
    @State private var confirm = false
    private var primaryTitle: String {
        let base = model.checkedAreAllText ? "合并粘贴" : "批量粘贴"
        return model.checked.isEmpty ? "\(base) ↵" : "\(base) (\(model.checked.count)) ↵"
    }
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Button {
                    model.merge()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.clipboard.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(primaryTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        Color.accentColor.opacity(model.checked.isEmpty ? 0.38 : 1),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .pointingHand(!model.checked.isEmpty)
                .disabled(model.checked.isEmpty)

                Group {
                    if model.checked.isEmpty {
                        Text("单击勾选，或 Shift+单击 选起终点")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if model.checked.count == 1 {
                        Text("已定起点，再 Shift+单击 选终点")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if model.checkedAreAllText {
                        Picker("分隔符", selection: $model.separator) {
                            Text("换行").tag("\n")
                            Text("空格").tag(" ")
                            Text("逗号").tag(",")
                        }.fixedSize().pointingHand()
                    } else {
                        Text(model.reversedOrder ? "倒序逐条录入" : "按复制顺序逐条录入")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }.controlSize(.small)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Button("顺序反转") { model.reverseCheckedOrder() }
                        .pointingHand(model.checked.count >= 2)
                        .disabled(model.checked.count < 2)
                    Button("批量删除", role: .destructive) { confirm = true }
                        .pointingHand(!model.checked.isEmpty)
                        .disabled(model.checked.isEmpty)
                    Button("取消") { model.multi = false }.pointingHand()
                }.controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }.confirmationDialog("删除选中的 \(model.checked.count) 条记录？", isPresented: $confirm) {
            Button("删除", role: .destructive) {
                do {
                    try model.db.delete(model.checked)
                    model.multi = false
                    AppDelegate.shared.changed()
                } catch { HUD.shared.show(error.localizedDescription) }
            }
        }
    }
}

struct ClipSheetView: View {
    let sheet: ClipSheet
    @ObservedObject var model: HistoryState
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).pointingHand().foregroundStyle(.secondary).keyboardShortcut(.cancelAction).accessibilityLabel(
                    "关闭")
            }.padding(16)
            Divider()
            switch sheet {
            case .groups: GroupManager(db: model.db, settings: settings)
            case .lanSync: LanSyncSheet(sync: AppDelegate.shared.lanSync)
            case .qr(let p): QRCodeSheet(text: p.body)
            case .edit(let p): EditSheet(item: p, model: model, onDone: { dismiss() })
            case .note(let p): NoteSheet(item: p, db: model.db, onDone: { dismiss() })
            }
        }.frame(width: model.mini ? 340 : (sheet.id == "lanSync" ? 420 : 440))
    }
    private var title: String {
        switch sheet {
        case .groups: return "剪贴板分组"
        case .lanSync: return "跨端剪贴板"
        case .qr: return "二维码"
        case .edit: return "编辑文本"
        case .note: return "备注标签"
        }
    }
}

private struct LanSyncSheet: View {
    @ObservedObject var sync: LanSyncManager
    @State private var qrImage: NSImage?
    @State private var confirmReset = false
    @State private var renamingPeerId: String?
    @State private var renameDraft = ""

    private static let timeFmtToday: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let timeFmtOther: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private func formatPeerTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? Self.timeFmtToday.string(from: date) : Self.timeFmtOther.string(from: date)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(sync.isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text("跨端剪贴板")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { sync.isRunning },
                        set: { sync.setEnabled($0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .pointingHand()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            if sync.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    Text("已连接手机（\(sync.peers.count)）")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    if !sync.phoneToMac || (!sync.macToPhone && sync.peers.contains(where: { $0.macToPhone })) {
                        HStack(spacing: 6) {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.orange)
                            let pausedLabels = [
                                !sync.phoneToMac ? "手机→电脑" : nil,
                                (!sync.macToPhone && sync.peers.contains(where: { $0.macToPhone })) ? "电脑→手机" : nil,
                            ].compactMap { $0 }.joined(separator: "、")
                            Text("菜单栏已全局暂停：\(pausedLabels)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button("恢复") {
                                if !sync.phoneToMac { sync.setPhoneToMac(true) }
                                if !sync.macToPhone && sync.peers.contains(where: { $0.macToPhone }) {
                                    sync.setMacToPhone(true)
                                }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange)
                            .pointingHand()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if sync.peers.isEmpty {
                        Text("暂未连接手机，扫码后自动显示")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 10)
                    } else {
                        let listContent = VStack(spacing: 0) {
                            ForEach(Array(sync.peers.enumerated()), id: \.element.id) { index, peer in
                                let online = sync.isPeerOnline(peer.id)
                                if index > 0 {
                                    Divider().padding(.vertical, 8)
                                }
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack(spacing: 6) {
                                        Text("\(index + 1).")
                                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Circle()
                                            .fill(online ? Color.green : Color.secondary.opacity(0.35))
                                            .frame(width: 7, height: 7)
                                        if renamingPeerId == peer.id {
                                            TextField("设备名称", text: $renameDraft)
                                                .textFieldStyle(.roundedBorder)
                                                .font(.system(size: 12))
                                                .onSubmit {
                                                    sync.renamePeer(peer.id, name: renameDraft)
                                                    renamingPeerId = nil
                                                }
                                                .onExitCommand { renamingPeerId = nil }
                                        } else {
                                            Text(peer.name)
                                                .font(.system(size: 13, weight: .semibold))
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(online ? "已连接" : "离线")
                                                .font(.system(size: 10.5, weight: .medium))
                                                .foregroundStyle(online ? Color.green : Color.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(
                                                    (online ? Color.green : Color.secondary).opacity(0.12),
                                                    in: Capsule()
                                                )
                                                .fixedSize()
                                        }
                                        Spacer(minLength: 6)
                                        Text(formatPeerTime(peer.lastSeen))
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .fixedSize()
                                    }

                                    HStack(spacing: 12) {
                                        HStack(spacing: 5) {
                                            Text("手机→电脑")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.secondary)
                                                .fixedSize()
                                            Toggle(
                                                "",
                                                isOn: Binding(
                                                    get: { peer.phoneToMac },
                                                    set: { sync.setPeerPhoneToMac(peer.id, enabled: $0) }
                                                )
                                            )
                                            .labelsHidden()
                                            .toggleStyle(.switch)
                                            .controlSize(.mini)
                                            .pointingHand()
                                        }

                                        HStack(spacing: 5) {
                                            Text("电脑→手机")
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.secondary)
                                                .fixedSize()
                                            Toggle(
                                                "",
                                                isOn: Binding(
                                                    get: { peer.macToPhone },
                                                    set: { sync.setPeerMacToPhone(peer.id, enabled: $0) }
                                                )
                                            )
                                            .labelsHidden()
                                            .toggleStyle(.switch)
                                            .controlSize(.mini)
                                            .pointingHand()
                                        }

                                        Spacer(minLength: 4)

                                        Button("断开连接") {
                                            sync.disconnectPeer(peer.id)
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.red.opacity(0.85))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .fixedSize()
                                        .pointingHand()
                                    }
                                    .padding(.leading, 18)
                                }
                                .contextMenu {
                                    Button("重命名设备") {
                                        renameDraft = peer.name
                                        renamingPeerId = peer.id
                                    }
                                    Divider()
                                    Button("断开连接", role: .destructive) {
                                        sync.disconnectPeer(peer.id)
                                    }
                                }
                            }
                        }

                        if sync.peers.count > 4 {
                            ScrollView { listContent }.frame(maxHeight: 230)
                        } else {
                            listContent
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }

            if !sync.lastError.isEmpty {
                Text(sync.lastError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if sync.isRunning {
                VStack(spacing: 8) {
                    Group {
                        if let qrImage {
                            Image(nsImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 156, height: 156)
                                .padding(8)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.6)
                                }
                        } else {
                            ProgressView()
                                .frame(width: 172, height: 172)
                        }
                    }
                    .contextMenu {
                        if let url = sync.pairURL {
                            Button("复制网页地址") {
                                PasteEngine.copyText(url)
                                HUD.shared.show("已复制网页地址")
                            }
                        }
                        if let api = sync.pushAPIURL {
                            Button("复制自动推送接口") {
                                PasteEngine.copyText(api)
                                HUD.shared.show("已复制推送接口")
                            }
                        }
                        Button("刷新局域网 IP") {
                            sync.refreshNetworkIP()
                            regenerateQR()
                        }
                        Divider()
                        Button("重置配对密钥", role: .destructive) { confirmReset = true }
                    }

                    Text(
                        sync.lanIP.isEmpty
                            ? "正在获取局域网地址…"
                            : "同 Wi-Fi 扫码连接 · \(sync.lanIP):\(String(sync.activePort))"
                    )
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .onAppear {
            sync.refreshNetworkIP()
            regenerateQR()
        }
        .onChange(of: sync.pairURL) { regenerateQR() }
        .onChange(of: sync.isRunning) { regenerateQR() }
        .confirmationDialog("重置配对密钥？已配对的手机需要重新扫码一次。", isPresented: $confirmReset) {
            Button("重置密钥", role: .destructive) {
                sync.regenerateToken()
                regenerateQR()
            }
        }
    }

    private func regenerateQR() {
        guard sync.isRunning, let url = sync.pairURL else {
            qrImage = nil
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            if let cg = try? QRCodeHelper.generate(url) {
                let img = NSImage(cgImage: cg, size: NSSize(width: 240, height: 240))
                DispatchQueue.main.async { qrImage = img }
            }
        }
    }
}

private struct NoteSheet: View {
    let item: ClipPayload
    let db: DatabaseManager
    let onDone: () -> Void
    @State private var note: String
    @State private var error = ""
    @FocusState private var focused: Bool

    init(item: ClipPayload, db: DatabaseManager, onDone: @escaping () -> Void) {
        self.item = item
        self.db = db
        self.onDone = onDone
        _note = State(initialValue: item.note)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("输入备注或标签（如：路网母库文档）", text: $note)
                .focused($focused).pointingHand().onSubmit { save() }
            Text("备注会以标签形式显示在列表中，并支持直接检索。留空保存可移除备注。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                if !item.note.isEmpty {
                    Button("清除备注") { note = ""; save() }
                        .buttonStyle(.plain).foregroundStyle(.secondary).pointingHand()
                }
                Spacer()
                Button("取消", action: onDone).pointingHand()
                Button("保存") { save() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).pointingHand()
            }
        }.padding(16).onAppear { focused = true }
    }

    private func save() {
        do {
            try db.updateNote(hash: item.hash, note: note)
            AppDelegate.shared.changed()
            onDone()
        } catch { self.error = error.localizedDescription }
    }
}

private struct EditSheet: View {
    let item: ClipPayload
    @ObservedObject var model: HistoryState
    var onDone: () -> Void
    @State private var text = ""
    var body: some View {
        VStack(alignment: .trailing) {
            TextEditor(text: $text).frame(height: 185)
            Button("保存") {
                do {
                    let targetID = try model.db.edit(hash: item.hash, text: text)
                    if model.selected != targetID {
                        model.selected = targetID
                        HUD.shared.show("已合并到已有相同内容")
                    }
                    AppDelegate.shared.changed()
                    onDone()
                } catch { HUD.shared.show(error.localizedDescription) }
            }.buttonStyle(.borderedProminent).pointingHand()
        }.padding().onAppear { text = item.body }
    }
}
struct GroupManager: View {
    let db: DatabaseManager
    @ObservedObject var settings: AppSettings
    @State private var boards: [PinboardGroup] = []
    @State private var editing: String?
    @State private var name = ""
    @State private var removal: PinboardGroup?
    @State private var error = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("分类与分组排序").font(.headline)
                Spacer()
                Button("恢复默认顺序") { settings.value.tabOrder = [] }
                    .buttonStyle(.link).pointingHand()
            }
            HStack {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                Text("全部")
                Spacer()
                Text("固定在首位").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 10)
            List {
                ForEach(movable, id: \.self) { category in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        Text(category.label(in: boards)).lineLimit(1)
                        Spacer()
                        if case .group(let id) = category, let board = boards.first(where: { $0.id == id }) {
                            Button {
                                editing = id
                                name = board.name
                            } label: { Image(systemName: "pencil") }
                                .help("重命名分组").pointingHand()
                            Button { removal = board } label: { Image(systemName: "trash") }
                                .help("删除分组").pointingHand()
                        }
                        arrow(category, by: -1)
                        arrow(category, by: 1)
                    }.buttonStyle(.borderless).contentShape(Rectangle()).pointingHand()
                }.onMove(perform: move)
            }.listStyle(.inset(alternatesRowBackgrounds: false)).frame(minHeight: 138)
            HStack {
                TextField(editing == nil ? "分组名称（如：常见命令）" : "新的分组名称", text: $name).pointingHand().onSubmit { save() }
                if editing != nil {
                    Button("取消") {
                        editing = nil
                        name = ""
                    }.pointingHand()
                }
                let canSave = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(editing == nil ? "新建" : "保存") { save() }.pointingHand(canSave).disabled(!canSave)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
        }.padding(16).onAppear { load() }
            .alert(
                "删除分组？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                presenting: removal
            ) { b in
                Button("取消", role: .cancel) {}.pointingHand()
                Button("删除分组", role: .destructive) {
                    do {
                        try db.removeGroup(b.id)
                        load()
                        AppDelegate.shared.changed()
                    } catch { self.error = error.localizedDescription }
                }.pointingHand()
            } message: { b in
                Text("“\(b.name)”中的记录仍保留在历史中。")
            }
    }
    private var movable: [Category] {
        Array(Category.orderedTabs(groups: boards, savedOrder: settings.value.tabOrder).dropFirst())
    }
    private func move(_ offsets: IndexSet, to target: Int) {
        var tabs = movable
        tabs.move(fromOffsets: offsets, toOffset: target)
        settings.value.tabOrder = tabs.map(\.storageKey)
    }
    private func arrow(_ category: Category, by delta: Int) -> some View {
        let index = movable.firstIndex(of: category) ?? 0
        let enabled = movable.indices.contains(index + delta)
        let label = delta < 0 ? "上移" : "下移"
        return Button {
            move(IndexSet(integer: index), to: delta < 0 ? index - 1 : index + 2)
        } label: {
            Image(systemName: delta < 0 ? "arrow.up" : "arrow.down").frame(width: 18, height: 20)
        }.disabled(!enabled).pointingHand(enabled).help(label).accessibilityLabel(label + category.label(in: boards))
    }
    private func load() { do { boards = try db.groups() } catch { self.error = error.localizedDescription } }
    private func save() {
        do {
            try db.saveGroup(name, id: editing)
            editing = nil
            name = ""
            error = ""
            load()
            AppDelegate.shared.changed()
        } catch { self.error = error.localizedDescription }
    }
}

private struct QRCodeSheet: View {
    let text: String
    @State private var image: CGImage?
    @State private var message = ""
    var body: some View {
        VStack(spacing: 16) {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.none).scaledToFit()
                    .frame(width: 220, height: 220).background(.white)
                HStack {
                    Button("复制二维码图片") {
                        do {
                            let p = NSPasteboardItem()
                            p.setData(try QRCodeHelper.png(image), forType: .png)
                            if PasteEngine.write([p]) { HUD.shared.show("已复制二维码") }
                        } catch { message = error.localizedDescription }
                    }.pointingHand()
                    Button("保存 PNG…") {
                        let panel = NSSavePanel()
                        panel.allowedContentTypes = [.png]
                        panel.nameFieldStringValue = "二维码.png"
                        if panel.runModal() == .OK, let url = panel.url {
                            do { try QRCodeHelper.png(image).write(to: url, options: .atomic) } catch {
                                message = error.localizedDescription
                            }
                        }
                    }.pointingHand()
                }
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        }.padding(18).task {
            do { image = try await Task.detached { try QRCodeHelper.preview(text) }.value } catch {
                message = error.localizedDescription
            }
        }
    }
}
