import Charts
import Combine
import SwiftUI

struct StatisticsView: View {
    let db: DatabaseManager
    var manageGroups: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var range = StatsRange.week
    @State private var snapshot: StatisticsSnapshot?
    @State private var revision = 0
    @State private var error = ""
    @State private var loadedRange: StatsRange?
    private struct Request: Equatable {
        let range: StatsRange
        let revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("数据统计").font(.system(size: 23, weight: .bold))
                Spacer()
                HStack(spacing: 2) {
                    ForEach(StatsRange.allCases, id: \.self) { option in
                        Button { range = option } label: {
                            Text(option.rawValue).font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 9).frame(height: 24)
                                .foregroundStyle(option == range ? Color.primary : .secondary)
                                .background { if option == range { Capsule().fill(.background).shadow(color: .black.opacity(0.12), radius: 1, y: 1) } }
                                .contentShape(Capsule())
                        }.buttonStyle(.plain).pointingHand()
                            .accessibilityAddTraits(option == range ? .isSelected : [])
                    }
                }.padding(3).background(.quaternary.opacity(0.6), in: Capsule())
            }.padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            if !error.isEmpty {
                HStack {
                    Text(error).foregroundStyle(.secondary)
                    Button("重试") { revision += 1 }.pointingHand()
                }.padding()
            }
            if let data = snapshot, loadedRange == range {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        overview(data)
                        wordCloud(data)
                        HStack(alignment: .top, spacing: 10) {
                            trend(data)
                            activity(data)
                        }
                        HStack(alignment: .top, spacing: 10) {
                            sources(data)
                            types(data)
                        }
                        reuseList(data)
                    }.padding(16)
                }
            } else if error.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Spacer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.historyChanged)
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in revision += 1 }
        .task(id: Request(range: range, revision: revision)) {
            let selected = range
            do {
                let value = try await db.statistics(selected)
                try Task.checkCancellation()
                snapshot = value
                loadedRange = selected
                error = ""
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func overview(_ s: StatisticsSnapshot) -> some View {
        let media = [StatsContent.image, .file].compactMap { s.volumes[$0] }
        let count = media.reduce(0) { $0 + $1.count }
        let bytes = media.reduce(Int64(0)) { $0 + $1.bytes }
        let chars = s.characters >= 100_000 ? (Double(s.characters) / 10_000).formatted(.number.precision(.fractionLength(1))) + " 万" : s.characters.formatted()
        return HStack(spacing: 7) {
            metric("总复制次数", "doc.on.doc", s.total.formatted(), "条历史记录", .teal)
            metric("累计复制字数", "textformat", chars, "字", .indigo)
            metric("图片与文件", "photo.on.rectangle", count.formatted(), Self.bytes(bytes), .orange)
            metric("收藏与置顶", "star", s.favorites.formatted() + " 收藏", "\(s.pinned) 条置顶", .pink)
        }
    }

    private func metric(_ name: String, _ icon: String, _ value: String, _ caption: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(name, systemImage: icon).font(.system(size: 11, weight: .medium))
                .foregroundStyle(color).lineLimit(1)
            Text(value).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
            Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(9)
            .background(color.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.15), lineWidth: 0.5) }
    }
    private static func bytes(_ size: Int64) -> String {
        size == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
    private func percent(_ count: Int, _ total: Int) -> String {
        (total == 0 ? 0 : Double(count) / Double(total)).formatted(.percent.precision(.fractionLength(0...1)))
    }
    private func card<C: View>(_ title: String, _ symbol: String, subtitle: String? = nil,
                               @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: symbol).font(.system(size: 13, weight: .semibold))
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            content()
        }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.09), lineWidth: 0.7) }
    }

    private func wordCloud(_ s: StatisticsSnapshot) -> some View {
        let palette: [Color] = scheme == .dark ? [.mint, .indigo.opacity(0.95), .cyan, .purple, .orange, .pink] : [
            Color(red: 0.12, green: 0.43, blue: 0.44), Color(red: 0.33, green: 0.35, blue: 0.59),
            Color(red: 0.23, green: 0.44, blue: 0.59), Color(red: 0.47, green: 0.34, blue: 0.52),
            Color(red: 0.61, green: 0.39, blue: 0.22), Color(red: 0.55, green: 0.33, blue: 0.37),
        ]
        let maxCount = s.words.first?.count ?? 1
        let minCount = s.words.last?.count ?? 1
        return card("高频词云", "text.word.spacing") {
            if s.words.isEmpty { empty("这段时间还没有可提取的关键词") }
            else {
                WordFlow {
                    ForEach(Array(s.words.enumerated()), id: \.element.id) { index, word in
                        let scale = maxCount == minCount ? 0.3 : sqrt(Double(word.count - minCount) / Double(maxCount - minCount))
                        WordButton(word: word, size: 12 + 14 * scale, color: palette[index % palette.count])
                    }
                }
            }
        }
    }
    private func trend(_ s: StatisticsSnapshot) -> some View {
        let hourly = range == .today
        let values = hourly ? s.hours : s.daily
        let stride = hourly ? 6 : (values.count > 7 ? 7 : 2)
        let labels = Array(Swift.stride(from: 0, to: values.count, by: stride))
        return card("复制趋势图", "chart.xyaxis.line", subtitle: hourly ? "今日 · 按小时" : "最近 \(values.count) 天 · 按日") {
            Chart(Array(values.indices), id: \.self) { i in
                BarMark(x: .value("时间", i), y: .value("记录", values[i])).foregroundStyle(Color.teal.gradient)
                    .cornerRadius(2)
            }
            .chartXScale(domain: -0.5...(Double(values.count) - 0.5))
            .chartXAxis {
                AxisMarks(values: labels) { mark in
                    if let i = mark.as(Int.self) {
                        AxisValueLabel(centered: false, anchor: .top) { Text(hourly ? "\(i)时" : s.dates[i].formatted(.dateTime.month(.defaultDigits).day())) }
                    }
                }
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 88)
        }
    }
    private func activity(_ s: StatisticsSnapshot) -> some View {
        let peak = s.hours.firstIndex(of: s.hours.max() ?? 0) ?? 0
        let subtitle = s.total == 0 ? "全天 24 小时" : String(format: "高峰时段　%02d:00 – %02d:00", peak, (peak + 1) % 24)
        return card("24 小时活跃分布", "clock", subtitle: subtitle) {
            Chart(Array(s.hours.indices), id: \.self) { h in
                BarMark(x: .value("小时", h), y: .value("记录", s.hours[h]))
                    .foregroundStyle(h == peak ? Color.indigo : Color.indigo.opacity(0.55)).cornerRadius(2)
            }.chartXScale(domain: -0.5...23.5)
            .chartXAxis { AxisMarks(values: [0, 6, 12, 18, 23]) { mark in
                if let hour = mark.as(Int.self) { AxisValueLabel(centered: false, anchor: hour == 23 ? .topTrailing : (hour == 0 ? .topLeading : .top)) { Text("\(hour)时").fixedSize() } }
            } }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
            .frame(height: 88)
        }
    }
    private func sources(_ s: StatisticsSnapshot) -> some View {
        card("来源 App 排行", "square.stack.3d.up") {
            if s.apps.isEmpty { empty("这段时间暂无来源记录") }
            ForEach(Array(s.apps.enumerated()), id: \.element.id) { i, app in
                Button {
                    let name = app.name.contains(where: \.isWhitespace) ? "\"\(app.name)\"" : app.name
                    AppDelegate.shared.openMainWithQuery("app:" + name)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("\(i + 1)").foregroundStyle(.secondary)
                            Text(app.name).lineLimit(1)
                            Spacer(minLength: 2)
                            Text("\(app.count) · \(percent(app.count, s.total))").foregroundStyle(.secondary).monospacedDigit()
                        }.font(.system(size: 10.5))
                        GeometryReader { geo in
                            Capsule().fill(.teal.opacity(0.14)).overlay(alignment: .leading) {
                                Capsule().fill(.teal).frame(width: geo.size.width * CGFloat(app.count) / CGFloat(s.total))
                            }
                        }.frame(height: 4)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).pointingHand().help("查看来自 \(app.name) 的记录")
            }
        }
    }

    private func types(_ s: StatisticsSnapshot) -> some View {
        let colors: [StatsContent: Color] = [.text: .teal, .link: .indigo, .image: .orange, .file: .pink]
        return card("内容类型分布", "chart.bar.fill") {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(StatsContent.allCases, id: \.self) { type in
                        Rectangle().fill(colors[type] ?? .gray)
                            .frame(width: geo.size.width * CGFloat(s.volumes[type]?.count ?? 0) / CGFloat(max(1, s.total)))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).background(.quaternary).clipShape(Capsule())
            }.frame(height: 7)
            ForEach(StatsContent.allCases, id: \.self) { type in
                let volume = s.volumes[type] ?? .init()
                HStack(spacing: 5) {
                    Circle().fill(colors[type] ?? .gray).frame(width: 6, height: 6)
                    Text(type.rawValue)
                    Spacer(minLength: 3)
                    Text("\(volume.count) · \(percent(volume.count, s.total))")
                    Text(Self.bytes(volume.bytes)).foregroundStyle(.secondary).frame(minWidth: 45, alignment: .trailing)
                }.font(.system(size: 10.5)).monospacedDigit()
            }
        }
    }

    private func reuseList(_ s: StatisticsSnapshot) -> some View {
        card("最高频复用 Top 10", "arrow.triangle.2.circlepath") {
            if s.reuse.isEmpty { empty("使用自动粘贴后，这里会统计你最常反复粘贴的内容") }
            ForEach(s.reuse) { item in
                HStack(spacing: 8) {
                    Image(systemName: item.kind.symbol).foregroundStyle(.secondary)
                    if !item.note.isEmpty { NoteBadge(text: item.note) }
                    Text(item.preview).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Text("复用 \(item.count) 次").font(.caption).foregroundStyle(.teal)
                        .padding(.horizontal, 6).padding(.vertical, 3).background(.teal.opacity(0.09), in: Capsule())
                    Button {
                        mutate { try db.toggle(item.id, pin: false) }
                    } label: {
                        Image(systemName: item.favorite ? "star.fill" : "star")
                            .foregroundStyle(item.favorite ? Color.orange : .secondary)
                    }.buttonStyle(.borderless).pointingHand().help(item.favorite ? "取消收藏" : "收藏")
                    Menu {
                        ForEach(s.boards) { board in
                            Button {
                                mutate { try db.assign(item.id, group: board.id, include: !item.boards.contains(board.id)) }
                            } label: {
                                if item.boards.contains(board.id) { Label(board.name, systemImage: "checkmark") }
                                else { Text(board.name) }
                            }.pointingHand()
                        }
                        if !s.boards.isEmpty { Divider() }
                        Button("管理分组…", action: manageGroups).pointingHand()
                    } label: { Image(systemName: "folder.badge.plus") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pointingHand().help("加入分组")
                }.font(.system(size: 12))
            }
        }
    }
    private func mutate(_ action: () throws -> Void) {
        do { try action(); AppDelegate.shared.changed() } catch { self.error = error.localizedDescription }
    }
    private func empty(_ message: String) -> some View {
        Text(message).font(.caption).foregroundStyle(.secondary).padding(.vertical, 5)
    }
}

private struct WordButton: View {
    let word: StatisticsSnapshot.Frequency
    let size: CGFloat
    let color: Color
    @State private var hovered = false
    var body: some View {
        Button { AppDelegate.shared.openMainWithQuery(word.name) } label: {
            Text(word.name).font(.system(size: size, weight: size > 19 ? .semibold : .medium))
                .lineLimit(1).foregroundStyle(color).padding(.horizontal, 4).padding(.vertical, 1)
                .background(color.opacity(hovered ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain).pointingHand().onHover { hovered = $0 }.help("\(word.count) 次 · 搜索 \(word.name)")
    }
}

private struct WordFlow: Layout {
    private func rows(_ width: CGFloat, _ subviews: Subviews) -> [[(Int, CGSize)]] {
        var rows: [[(Int, CGSize)]] = []
        var row: [(Int, CGSize)] = []
        var x: CGFloat = 0
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(ProposedViewSize(width: width, height: nil))
            if !row.isEmpty && x + size.width > width {
                rows.append(row)
                row = []
                x = 0
            }
            row.append((i, size))
            x += size.width + 2
        }
        if !row.isEmpty { rows.append(row) }
        return rows
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 480
        return CGSize(width: width, height: rows(width, subviews).reduce(0) { $0 + ($1.map { $0.1.height }.max() ?? 0) + 2 })
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(bounds.width, subviews) {
            let height = row.map { $0.1.height }.max() ?? 0
            let width = row.reduce(CGFloat(0)) { $0 + $1.1.width + 2 } - 2
            var x = bounds.midX - width / 2
            for (i, size) in row {
                subviews[i].place(at: CGPoint(x: x, y: y + (height - size.height) / 2), proposal: .init(size))
                x += size.width + 2
            }
            y += height + 2
        }
    }
}
