import AppKit
import Carbon
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

private enum SettingsGroup: String, CaseIterable {
    case core = "基础与交互"
    case capture = "采集与识别"
    case data = "数据与存储"
}

private enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "通用与快捷键"
    case appearance = "行为与外观"
    case groups = "分组管理"
    case monitor = "监控与排除"
    case search = "搜索与 OCR"
    case stats = "数据统计"
    case database = "存储与清理"
    case backup = "备份与恢复"
    var id: Self { self }
    var group: SettingsGroup {
        switch self {
        case .general, .appearance, .groups: return .core
        case .monitor, .search: return .capture
        case .stats, .database, .backup: return .data
        }
    }
    var icon: String {
        switch self {
        case .general: return "keyboard"
        case .appearance: return "macwindow"
        case .groups: return "folder"
        case .monitor: return "eye.slash"
        case .search: return "text.viewfinder"
        case .stats: return "chart.bar.xaxis"
        case .database: return "internaldrive"
        case .backup: return "externaldrive"
        }
    }
}
struct SettingsView: View {
    let db: DatabaseManager
    @ObservedObject var settings: AppSettings
    @State private var selection = SettingsSection.general
    @State private var login = false
    @State private var trusted = AXIsProcessTrusted()
    @State private var fullDiskAccess = SettingsView.checkFullDiskAccess()
    @State private var larkxStatus = RichVideoDownloader.checkEnvironment()
    @State private var showLarkxGuide = false
    @State private var notice = ""
    @State private var working = false
    @State private var count = 0
    @State private var usage = DatabaseManager.StorageUsage(
        totalBytes: 0, imagesBytes: 0, dbBytes: 0, imageCount: 0, textCount: 0, fileCount: 0, pngCount: 0,
        remoteCount: 0, remoteProtectedCount: 0, remoteBytes: 0)
    @State private var confirmClean = false
    @State private var confirmCleanRemote = false
    @State private var confirmCompress = false
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(SettingsGroup.allCases, id: \.self) { group in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(group.rawValue)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 2)
                        ForEach(SettingsSection.allCases.filter { $0.group == group }) { section in
                            Button {
                                selection = section
                                notice = ""
                            } label: {
                                Label(section.rawValue, systemImage: section.icon)
                                    .font(.system(size: 13))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6.5)
                                    .background(
                                        selection == section ? Color.accentColor.opacity(0.15) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).pointingHand()
                        }
                    }
                }
                Spacer()
            }.padding(.horizontal, 10).padding(.vertical, 12).frame(width: 168).background(.bar)
            Divider()
            if selection == .stats {
                StatisticsView(db: db) { selection = .groups }
            } else if selection == .groups {
                GroupManager(db: db, settings: settings)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                preferences
            }
        }.frame(minWidth: 680, minHeight: 480)
            .onAppear { refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
            .sheet(isPresented: $showLarkxGuide) {
                LarkxInstallGuideSheet(
                    status: $larkxStatus,
                    onVerified: {
                        settings.value.autoFetchLarkVideos = true
                        showLarkxGuide = false
                        HUD.shared.show("larkx 检测通过，已开启飞书视频自动拉取")
                    },
                    onClose: { showLarkxGuide = false }
                )
            }
            .alert("按当前规则立即清理？", isPresented: $confirmClean) {
                Button("取消", role: .cancel) {}.pointingHand()
                Button("清理", role: .destructive) { clean() }.pointingHand()
            } message: {
                Text("将清理过期及超出空间上限的普通记录，收藏、置顶与已加入分组的记录不会删除。")
            }
            .alert("压缩已有历史 PNG 图片？", isPresented: $confirmCompress) {
                Button("取消", role: .cancel) {}.pointingHand()
                Button("开始压缩") { compressHistory() }.pointingHand()
            } message: {
                Text("将大于 200 KB 且不含透明通道的历史 PNG 转为高质量 JPEG，透明图片与小图保持无损。")
            }
            .alert("清理远程手机同步内容？", isPresented: $confirmCleanRemote) {
                if usage.remoteProtectedCount > 0 {
                    Button("仅清理普通记录（保留收藏/置顶）", role: .destructive) {
                        cleanRemote(includeProtected: false)
                    }.pointingHand()
                    Button("全部彻底清理（含收藏与分组）", role: .destructive) {
                        cleanRemote(includeProtected: true)
                    }.pointingHand()
                } else {
                    Button("确认清理", role: .destructive) {
                        cleanRemote(includeProtected: true)
                    }.pointingHand()
                }
                Button("取消", role: .cancel) {}.pointingHand()
            } message: {
                if usage.remoteProtectedCount > 0 {
                    Text("共 \(usage.remoteCount) 条远程手机记录（约 \(formatBytes(usage.remoteBytes))），其中 \(usage.remoteProtectedCount) 条已收藏、置顶或加入分组。清理将同步删除对应的本地图片缓存与互传文件，不影响手机端原数据。")
                } else {
                    Text("将删除本机保存的全部 \(usage.remoteCount) 条远程手机记录（约 \(formatBytes(usage.remoteBytes))）及对应本地图片缓存与互传文件，不影响手机端原数据。")
                }
            }
    }

    private var preferences: some View {
            VStack(alignment: .leading, spacing: 0) {
                Text(selection.rawValue).font(.title2.bold()).padding([.horizontal, .top], 20)
                Form {
                    switch selection {
                    case .stats, .groups: EmptyView()
                    case .general:
                        Section("启动") {
                            Toggle("登录时启动", isOn: Binding(get: { login }, set: { setLogin($0) })).pointingHand()
                            if SMAppService.mainApp.status == .requiresApproval {
                                Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }.pointingHand()
                            }
                        }
                        Section("全局快捷键") { ShortcutRecorder(settings: settings) }
                        Section("权限与自动粘贴") {
                            Toggle("跨应用 ⌘V 自动粘贴图文", isOn: $settings.value.smartRichPasteOnCmdV).pointingHand()
                            Text("复制飞书等富文本图文消息后，切到其他应用直接按 ⌘V 自动依次粘贴文字与全部内嵌图片/动图（飞书内仍保留原生格式；⇧⌘V 纯文本粘贴不受影响）。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Toggle("自动拉取飞书消息视频", isOn: Binding(
                                get: { settings.value.autoFetchLarkVideos && larkxStatus.isReady },
                                set: { wantOn in
                                    if !wantOn {
                                        settings.value.autoFetchLarkVideos = false
                                        return
                                    }
                                    let status = RichVideoDownloader.checkEnvironment()
                                    larkxStatus = status
                                    if status.isReady {
                                        settings.value.autoFetchLarkVideos = true
                                        HUD.shared.show("larkx 环境检测通过，已开启视频自动拉取")
                                    } else {
                                        settings.value.autoFetchLarkVideos = false
                                        showLarkxGuide = true
                                    }
                                }
                            )).pointingHand()
                            LabeledContent("视频拉取依赖（larkx）") {
                                HStack(spacing: 8) {
                                    let dotColor: Color = {
                                        switch larkxStatus {
                                        case .ready: return .green
                                        case .notLoggedIn: return .orange
                                        case .notInstalled: return .secondary.opacity(0.45)
                                        }
                                    }()
                                    Circle().fill(dotColor).frame(width: 7, height: 7)
                                    Text(larkxStatus.shortLabel)
                                        .foregroundStyle(larkxStatus.isReady ? .primary : .secondary)
                                    Button("重新检测") {
                                        let status = RichVideoDownloader.checkEnvironment()
                                        larkxStatus = status
                                        if status.isReady {
                                            HUD.shared.show("检测通过：\(status.shortLabel)")
                                        } else {
                                            showLarkxGuide = true
                                        }
                                    }.pointingHand()
                                    if !larkxStatus.isReady {
                                        Button("安装引导…") { showLarkxGuide = true }.pointingHand()
                                    }
                                }
                            }
                            Text("复制带视频的飞书复合消息时自动并发拉取原视频；依赖本机开源工具 lark-twin（larkx）登录态。未安装不影响图片与 GIF 动图粘贴，仍支持在飞书点击下载后自动关联。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            LabeledContent("辅助功能权限", value: trusted ? "已授权" : "待授权")
                            Button("打开辅助功能设置") {
                                NSWorkspace.shared.open(
                                    URL(
                                        string:
                                            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                                    )!)
                            }.pointingHand()
                            LabeledContent("完全磁盘访问权限", value: fullDiskAccess ? "已授权" : "未授权")
                            Text("开启后可直接预览桌面、文稿、下载、微信缓存等全盘文件，不再反复弹出目录访问确认。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("打开完全磁盘访问设置") {
                                NSWorkspace.shared.open(
                                    URL(
                                        string:
                                            "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
                                    )!)
                            }.pointingHand()
                        }
                    case .database:
                        Section("存储概览") {
                            LabeledContent("历史记录") {
                                Text("\(count) 条（图 \(usage.imageCount) · 文 \(usage.textCount) · 文件 \(usage.fileCount)）")
                                    .foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("磁盘占用")
                                    Spacer()
                                    Text(storageHeadline)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                if settings.value.maxStorageMB > 0 {
                                    let ratio = min(
                                        1.0,
                                        Double(usage.totalBytes) / max(1.0, Double(settings.value.maxStorageMB) * 1024 * 1024)
                                    )
                                    ProgressView(value: ratio)
                                        .tint(ratio > 0.9 ? .red : (ratio > 0.75 ? .orange : .accentColor))
                                }
                                Text("图片 \(formatBytes(usage.imagesBytes)) · 数据库 \(formatBytes(usage.dbBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button("在 Finder 中显示数据目录") { NSWorkspace.shared.open(db.root) }.pointingHand()
                        }
                        Section("滚动存储与自动清理") {
                            Picker("最大空间上限", selection: $settings.value.maxStorageMB) {
                                Text("500 MB").tag(500)
                                Text("1 GB").tag(1024)
                                Text("2 GB").tag(2048)
                                Text("5 GB").tag(5120)
                                Text("10 GB（推荐）").tag(10240)
                                Text("20 GB").tag(20480)
                                Text("不限制").tag(0)
                            }.pointingHand()
                            Picker("保留时长", selection: $settings.value.retentionDays) {
                                Text("永久").tag(0)
                                Text("7 天").tag(7)
                                Text("30 天").tag(30)
                                Text("90 天").tag(90)
                                Text("180 天").tag(180)
                                Text("365 天").tag(365)
                            }.pointingHand()
                            Text("超限时优先按时间滚动清理最旧的普通图片；收藏、置顶和已加入分组的记录永久保留。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("立即清理") { confirmClean = true }
                                .pointingHand(!working)
                                .disabled(working)
                        }
                        Section("远程手机缓存清理") {
                            LabeledContent("远程手机记录") {
                                if usage.remoteCount > 0 {
                                    Text("\(usage.remoteCount) 条 · 约 \(formatBytes(usage.remoteBytes))")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("暂无记录").foregroundStyle(.secondary)
                                }
                            }
                            Text("一键删除从远程手机同步到本机的文本、图片缓存及互传目录文件，适合清理隐私内容或误同步记录。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("一键清理远程手机内容", role: .destructive) { confirmCleanRemote = true }
                                .pointingHand(!working && usage.remoteCount > 0)
                                .disabled(working || usage.remoteCount == 0)
                        }
                        Section("图片压缩存储") {
                            Toggle("大图自动压缩存储", isOn: $settings.value.compressImages).pointingHand()
                            if settings.value.compressImages {
                                Picker("压缩画质", selection: $settings.value.imageCompressionQuality) {
                                    Text("高画质 (92%)").tag(0.92)
                                    Text("均衡推荐 (88%)").tag(0.88)
                                    Text("更省空间 (78%)").tag(0.78)
                                }.pointingHand()
                            }
                            Text("大于 200 KB 且无透明通道的图片自动转为高质量 JPEG，同等空间可多存 3 倍以上。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button(usage.pngCount > 0 ? "压缩已有历史图片（\(usage.pngCount) 张 PNG）" : "压缩已有历史图片") {
                                confirmCompress = true
                            }
                            .pointingHand(!working && usage.pngCount > 0)
                            .disabled(working || usage.pngCount == 0)
                        }
                    case .monitor:
                        Section {
                            ExclusionEditor(
                                list: $settings.value.excludedMonitor,
                                emptyText: "暂未排除任何应用（密码管理器等隐私内容已自动忽略）"
                            )
                        } header: {
                            Text("不记录这些应用的剪贴板")
                        }
                        Section {
                            ExclusionEditor(
                                list: $settings.value.excludedHotkey,
                                emptyText: "暂未排除任何应用（全局快捷键在所有应用中生效）"
                            )
                        } header: {
                            Text("这些应用使用自己的快捷键")
                        }
                    case .search:
                        Section("图片搜索") {
                            Toggle("离线识别新图片中的文字", isOn: $settings.value.ocr).pointingHand()
                            Text("使用 Apple Vision 识别简体中文和英文，可通过检索找到截图。").font(.caption).foregroundStyle(.secondary)
                        }
                        Section("检索语法") {
                            Text("type:text   type:image   type:file\napp:Safari   is:fav   is:pin\nfrom:phone   from:local")
                                .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        }
                    case .appearance:
                        Toggle("在鼠标附近显示主窗口", isOn: $settings.value.nearCursor).pointingHand()
                        Toggle("悬停时预览记录", isOn: $settings.value.hover).pointingHand()
                        Toggle("粘贴后保留主窗口", isOn: $settings.value.stayOpen).pointingHand()
                        LabeledContent("悬浮窗不透明度") {
                            Slider(value: $settings.value.opacity, in: 0.1...1).pointingHand()
                            Text("\(Int((settings.value.opacity*100).rounded()))%").monospacedDigit()
                        }
                    case .backup:
                        Section("本地备份") {
                            Text("备份包含历史、富文本、图片、分组和设置。文件记录保留原路径。恢复时合并重复记录并应用备份中的设置。")
                            Button("导出 .scbackup…") { startBackup() }.pointingHand(!working).disabled(working)
                            Button("恢复并合并备份…") { startRestore() }.pointingHand(!working).disabled(working)
                        }
                    }
                }.formStyle(.grouped)
                if working { ProgressView().controlSize(.small).padding(.horizontal) }
                if !notice.isEmpty {
                    Text(notice).font(.caption).foregroundStyle(.secondary).padding([.horizontal, .bottom])
                }
            }
    }
    private static func checkFullDiskAccess() -> Bool {
        let probes = [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
        for path in probes {
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                close(fd)
                return true
            }
        }
        return false
    }
    private var storageHeadline: String {
        let used = formatBytes(usage.totalBytes)
        let capMB = settings.value.maxStorageMB
        guard capMB > 0 else { return "\(used)（不限制）" }
        let capText = capMB >= 1024 && capMB % 1024 == 0 ? "\(capMB / 1024) GB" : "\(capMB) MB"
        return "\(used) / \(capText)"
    }
    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
    private func refresh() {
        trusted = AXIsProcessTrusted()
        fullDiskAccess = Self.checkFullDiskAccess()
        larkxStatus = RichVideoDownloader.checkEnvironment()
        login = SMAppService.mainApp.status == .enabled
        count = (try? db.count()) ?? 0
        let store = db
        Task {
            let u = await Task.detached { store.storageUsage() }.value
            usage = u
        }
    }
    private func setLogin(_ enabled: Bool) {
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
            notice = error.localizedDescription
        }
        refresh()
        if SMAppService.mainApp.status == .requiresApproval { notice = "请在系统登录项设置中允许超级剪贴板。" }
    }
    private func clean() {
        working = true
        let days = settings.value.retentionDays
        let capMB = settings.value.maxStorageMB
        let store = db
        Task {
            do {
                let report = try await Task.detached { try store.clean(days: days, maxStorageMB: capMB) }.value
                AppDelegate.shared.changed()
                if report.deletedCount > 0 || report.freedBytes > 0 {
                    notice = "清理完成：移除 \(report.deletedCount) 条记录，释放 \(formatBytes(report.freedBytes))"
                } else {
                    notice = "当前无需清理，存储状态良好"
                }
            } catch { notice = error.localizedDescription }
            working = false
            refresh()
        }
    }
    private func cleanRemote(includeProtected: Bool) {
        working = true
        let store = db
        Task {
            do {
                let report = try await Task.detached {
                    try store.cleanRemoteItems(includeProtected: includeProtected)
                }.value
                AppDelegate.shared.changed()
                if report.deletedCount > 0 {
                    notice = "已清理远程手机记录 \(report.deletedCount) 条，释放 \(formatBytes(report.freedBytes))"
                } else {
                    notice = "没有可清理的普通远程手机记录（已保护收藏/置顶/分组）"
                }
            } catch { notice = error.localizedDescription }
            working = false
            refresh()
        }
    }
    private func compressHistory() {
        working = true
        let q = settings.value.imageCompressionQuality
        let store = db
        Task {
            do {
                let res = try await Task.detached { try store.compressExistingImages(quality: q) }.value
                AppDelegate.shared.changed()
                if res.converted > 0 {
                    notice = "已压缩 \(res.converted) 张历史图片，节省 \(formatBytes(res.savedBytes))"
                } else {
                    notice = "没有可进一步压缩的历史图片"
                }
            } catch { notice = error.localizedDescription }
            working = false
            refresh()
        }
    }
    private func startBackup() {
        let p = NSSavePanel()
        p.nameFieldStringValue = "超级剪贴板.scbackup"
        p.canCreateDirectories = true
        p.allowedContentTypes = [UTType(exportedAs: "com.qingda.superclipboard.backup", conformingTo: .package)]
        guard p.runModal() == .OK, let url = p.url else { return }
        let prefs = settings.value
        let store = db
        working = true
        Task {
            do {
                try await Task.detached { try store.backup(to: url, settings: prefs) }.value
                notice = "已导出 \(url.lastPathComponent)"
            } catch { notice = error.localizedDescription }
            working = false
        }
    }
    private func startRestore() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = false
        guard p.runModal() == .OK, let url = p.url else { return }
        let store = db
        working = true
        Task {
            do {
                settings.value = try await Task.detached { try store.restore(from: url) }.value
                AppDelegate.shared.changed()
                notice = "已合并备份并恢复设置"
            } catch { notice = error.localizedDescription }
            working = false
            refresh()
        }
    }
}
private struct ExclusionEditor: View {
    @Binding var list: String
    let emptyText: String

    private struct AppEntry: Identifiable {
        let raw: String
        let displayName: String
        let subtitle: String?
        let icon: NSImage
        var id: String { raw }
    }

    private var entries: [AppEntry] {
        let lines = list
            .components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var result: [AppEntry] = []
        for raw in lines {
            let key = raw.lowercased()
            if !seen.insert(key).inserted { continue }
            result.append(Self.resolve(raw))
        }
        return result
    }

    private var runningApps: [(name: String, bundleID: String, icon: NSImage)] {
        let existing = Set(entries.map { $0.raw.lowercased() })
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app -> (String, String, NSImage)? in
                guard let id = app.bundleIdentifier, !id.isEmpty,
                    !existing.contains(id.lowercased()),
                    seen.insert(id.lowercased()).inserted
                else { return nil }
                let name = app.localizedName ?? id
                let icon = app.icon ?? NSWorkspace.shared.icon(for: .applicationBundle)
                return (name, id, icon)
            }
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    private static func resolve(_ raw: String) -> AppEntry {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) {
            let name = FileManager.default.displayName(atPath: url.path)
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            return AppEntry(raw: raw, displayName: name, subtitle: raw, icon: icon)
        }
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier?.caseInsensitiveCompare(raw) == .orderedSame
                || $0.localizedName?.caseInsensitiveCompare(raw) == .orderedSame
        }) {
            let name = running.localizedName ?? raw
            let sub = running.bundleIdentifier != nil && running.bundleIdentifier != name ? running.bundleIdentifier : nil
            let icon = running.icon ?? NSWorkspace.shared.icon(for: .applicationBundle)
            return AppEntry(raw: raw, displayName: name, subtitle: sub, icon: icon)
        }
        return AppEntry(raw: raw, displayName: raw, subtitle: nil, icon: NSWorkspace.shared.icon(for: .applicationBundle))
    }

    private func addIdentifiers(_ ids: [String]) {
        var current = entries.map(\.raw)
        var seen = Set(current.map { $0.lowercased() })
        for id in ids {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            current.append(trimmed)
        }
        list = current.joined(separator: "\n")
    }

    private func removeIdentifier(_ raw: String) {
        let next = entries.map(\.raw).filter { $0.caseInsensitiveCompare(raw) != .orderedSame }
        list = next.joined(separator: "\n")
    }

    private func pickApplications() {
        let p = NSOpenPanel()
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.applicationBundle]
        p.allowsMultipleSelection = true
        p.prompt = "添加"
        guard p.runModal() == .OK else { return }
        let ids = p.urls.compactMap { url -> String? in
            Bundle(url: url)?.bundleIdentifier ?? FileManager.default.displayName(atPath: url.path)
        }
        addIdentifiers(ids)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if entries.isEmpty {
                Text(emptyText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        if idx > 0 { Divider() }
                        HStack(spacing: 9) {
                            Image(nsImage: entry.icon)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 22, height: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.displayName)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                if let sub = entry.subtitle {
                                    Text(sub)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Spacer(minLength: 8)
                            Button {
                                removeIdentifier(entry.raw)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                            .help("移除「\(entry.displayName)」")
                            .pointingHand()
                        }
                        .padding(.vertical, 6)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    pickApplications()
                } label: {
                    Label("选取应用…", systemImage: "plus")
                }
                .controlSize(.small)
                .pointingHand()

                if !runningApps.isEmpty {
                    Menu {
                        ForEach(runningApps, id: \.bundleID) { app in
                            Button {
                                addIdentifiers([app.bundleID])
                            } label: {
                                Label {
                                    Text(app.name)
                                } icon: {
                                    Image(nsImage: app.icon)
                                }
                            }
                        }
                    } label: {
                        Text("从运行中应用添加")
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                    .pointingHand()
                }

                Spacer()

                if !entries.isEmpty {
                    Button("清空") {
                        list = ""
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .pointingHand()
                }
            }
            .padding(.top, 2)
        }
    }
}
private struct ShortcutRecorder: View {
    @ObservedObject var settings: AppSettings
    @State private var monitor: Any?
    @State private var recording = false
    var body: some View {
        LabeledContent("显示或隐藏历史") {
            Button(recording ? "按下组合键…  Esc 取消" : settings.value.hotLabel) { if recording { stop() } else { start() } }
                .pointingHand()
        }.onDisappear { stop() }
    }
    private func start() {
        recording = true
        AppDelegate.shared.recordingShortcut = true
        AppDelegate.shared.applyHotkey()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                stop()
                return nil
            }
            let f = event.modifierFlags
            guard f.contains(.command) || f.contains(.control) || f.contains(.option),
                let c = event.charactersIgnoringModifiers?.uppercased(), !c.isEmpty
            else {
                NSSound.beep()
                return nil
            }
            var key: UInt32 = 0
            var label = ""
            if f.contains(.control) {
                key |= UInt32(controlKey)
                label += "⌃"
            }
            if f.contains(.option) {
                key |= UInt32(optionKey)
                label += "⌥"
            }
            if f.contains(.shift) {
                key |= UInt32(shiftKey)
                label += "⇧"
            }
            if f.contains(.command) {
                key |= UInt32(cmdKey)
                label += "⌘"
            }
            stop()
            AppDelegate.shared.setShortcut(code: UInt32(event.keyCode), mods: key, label: label + c)
            return nil
        }
    }
    private func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if recording {
            recording = false
            AppDelegate.shared.recordingShortcut = false
            AppDelegate.shared.applyHotkey()
        }
    }
}

private struct LarkxInstallGuideSheet: View {
    @Binding var status: RichVideoDownloader.EnvironmentStatus
    let onVerified: () -> Void
    let onClose: () -> Void
    @State private var feedback = ""

    private var installCommands: String {
        """
        git clone https://github.com/ray204/lark-twin.git
        cd lark-twin
        uv venv && uv pip install -e .
        .venv/bin/larkx auth qr
        """
    }

    private func loginCommand(cliPath: String) -> String {
        let escaped = cliPath.contains(" ") ? "\"\(cliPath)\"" : cliPath
        return "\(escaped) auth qr"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: status.isReady ? "checkmark.circle.fill" : "video.badge.checkmark")
                    .font(.system(size: 24))
                    .foregroundStyle(status.isReady ? Color.green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.headline)
                    Text("当前状态：\(status.shortLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            switch status {
            case .notInstalled:
                Text("飞书客户端对视频正片采用本地加密流缓存，开启「自动拉取飞书消息视频」需要先在本机安装开源工具 lark-twin（提供 larkx 命令）并扫码登录飞书。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text("在终端依次执行：")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(installCommands)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
                Text("如果不安装，纯图片、GIF 动图和文字仍可跨应用 ⌘V 直接粘贴；遇到视频时在飞书手动点一下「下载」也会自动关联。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)

            case .notLoggedIn(let cliPath):
                Text("已检测到本机安装了 larkx（\(cliPath)），但尚未找到有效的飞书登录凭证（~/.larkx/credentials.json）。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text("在终端执行以下命令并用飞书扫码登录：")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(loginCommand(cliPath: cliPath))
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }

            case .ready:
                Text("已检测到有效的飞书登录凭证，现在可以自动并发拉取飞书复合消息里的视频。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !feedback.isEmpty {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                switch status {
                case .notInstalled:
                    Button("复制安装命令") {
                        PasteEngine.copyText(installCommands)
                        HUD.shared.show("已复制安装命令")
                    }.pointingHand()
                    Button("打开 GitHub") {
                        NSWorkspace.shared.open(RichVideoDownloader.repoURL)
                    }.pointingHand()
                case .notLoggedIn(let cliPath):
                    Button("复制登录命令") {
                        PasteEngine.copyText(loginCommand(cliPath: cliPath))
                        HUD.shared.show("已复制登录命令")
                    }.pointingHand()
                case .ready:
                    EmptyView()
                }
                Button("打开终端") {
                    if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                        NSWorkspace.shared.openApplication(at: terminalURL, configuration: .init())
                    }
                }.pointingHand()
                Spacer()
                Button("取消") { onClose() }.pointingHand()
                Button("重新检测") {
                    let next = RichVideoDownloader.checkEnvironment()
                    status = next
                    if next.isReady {
                        onVerified()
                    } else {
                        feedback = "仍未就绪：\(next.shortLabel)，请先完成上述步骤后再试。"
                    }
                }
                .buttonStyle(.borderedProminent)
                .pointingHand()
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private var headerTitle: String {
        switch status {
        case .notInstalled: return "需要安装 lark-twin（larkx）以自动拉取飞书视频"
        case .notLoggedIn: return "需要登录 larkx 飞书账号"
        case .ready: return "larkx 环境已就绪"
        }
    }
}
