import SwiftUI

/// 换源页：全部启用书源按书名搜索同一本书，边搜边出；可筛选 / 排序，点一下切换。
///
/// - 搜索在后台有界并发进行（SourceSwitchService.scan，滑动窗口 8 路），顶部显示进度；
/// - 作者一致的结果排在前面并标注「作者一致」，书名只是近似（全本 / 第一卷等装饰）的标注「书名近似」；
/// - 点选后先拉该书源目录并按章节名对齐进度，成功才回调 onSwitched（由调用方落盘 + 刷新）；
///   失败只在该行标红，不影响当前阅读。
struct SourceSwitchView: View {
    let book: Book
    /// 当前章的页内偏移（分页模式；换源后按标题确认到同一章时沿用）
    var pageOffset: Int? = nil
    let onSwitched: (PreparedSourceSwitch) -> Void

    @EnvironmentObject private var sourceStore: BookSourceStore
    @Environment(\.dismiss) private var dismiss

    @State private var state = SourceSwitchScanState()
    @State private var scanTask: Task<Void, Never>? = nil
    @State private var filterText = ""
    @State private var authorOnly = false
    @State private var sortKey: SortKey = .smart
    @State private var preparingID: String? = nil
    @State private var prepareTask: Task<Void, Never>? = nil
    @State private var rowErrors: [String: String] = [:]

    init(book: Book, pageOffset: Int? = nil, onSwitched: @escaping (PreparedSourceSwitch) -> Void) {
        self.book = book
        self.pageOffset = pageOffset
        self.onSwitched = onSwitched
    }

    enum SortKey: String, CaseIterable, Identifiable {
        case smart = "推荐"
        case latency = "响应最快"
        case latest = "最新章节"
        case name = "书源名称"
        var id: String { rawValue }
    }

    private var currentSource: BookSource? {
        guard let sid = book.sourceId, !sid.isEmpty else { return nil }
        let key = BookSource.normalizedURL(sid)
        return sourceStore.sources.first { BookSource.normalizedURL($0.bookSourceUrl) == key }
    }

    private var visible: [SourceSwitchCandidate] {
        let keyword = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = state.candidates.filter { c in
            if authorOnly && !c.authorMatched { return false }
            guard !keyword.isEmpty else { return true }
            return c.sourceName.lowercased().contains(keyword)
                || c.latestChapter.lowercased().contains(keyword)
                || c.author.lowercased().contains(keyword)
        }
        switch sortKey {
        case .smart:
            break   // 扫描结果已按推荐顺序排好
        case .latency:
            list.sort { $0.latencyMs < $1.latencyMs }
        case .latest:
            list.sort { a, b in
                let x = ChapterTitleMatcher.chapterNumber(a.latestChapter) ?? -1
                let y = ChapterTitleMatcher.chapterNumber(b.latestChapter) ?? -1
                if x != y { return x > y }
                return SourceSwitchService.defaultOrder(a, b)
            }
        case .name:
            list.sort { $0.sourceName.localizedStandardCompare($1.sourceName) == .orderedAscending }
        }
        return list
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    progressHeader
                }
                Section {
                    if visible.isEmpty {
                        Text(emptyText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(visible) { candidate in
                            row(candidate)
                        }
                    }
                } header: {
                    if !state.candidates.isEmpty {
                        Text("找到 \(state.candidates.count) 个结果\(authorOnly ? "（仅作者一致：\(visible.count)）" : "")")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $filterText, placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: "筛选书源 / 作者 / 最新章节")
            .navigationTitle("换源 · \(book.displayTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("排序", selection: $sortKey) {
                            ForEach(SortKey.allCases) { key in
                                Text(key.rawValue).tag(key)
                            }
                        }
                        Toggle("仅看作者一致", isOn: $authorOnly)
                        Button {
                            startScan()
                        } label: {
                            Label("重新搜索", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                }
            }
        }
        .onAppear {
            if scanTask == nil { startScan() }
        }
        .onDisappear {
            scanTask?.cancel()
            prepareTask?.cancel()
        }
    }

    // MARK: - 子视图

    private var progressHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("当前书源")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(book.originName ?? currentSource?.bookSourceName ?? "未知")
                    .lineLimit(1)
            }
            .font(.subheadline)
            if !book.author.isEmpty {
                HStack {
                    Text("作者").foregroundStyle(.secondary)
                    Spacer()
                    Text(book.author).lineLimit(1)
                }
                .font(.subheadline)
            }
            if state.total > 0 {
                ProgressView(value: Double(state.completed), total: Double(max(state.total, 1)))
                Text(progressText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if state.finished {
                Text("没有可用于换源的书源：需要已启用、填写了搜索地址、且与当前书同类（小说 / 漫画）的书源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .padding(.vertical, 4)
    }

    private var progressText: String {
        var text = state.finished
            ? "已搜索全部 \(state.total) 个书源"
            : "正在搜索 \(state.completed)/\(state.total) 个书源…"
        if state.failed > 0 { text += " · \(state.failed) 个书源搜索失败" }
        return text
    }

    private var emptyText: String {
        if !state.finished { return "正在搜索同名书籍…" }
        if !state.candidates.isEmpty { return "没有符合筛选条件的结果" }
        return "其它书源都没有搜到《\(book.displayTitle)》"
    }

    private func row(_ c: SourceSwitchCandidate) -> some View {
        Button {
            choose(c)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(c.sourceName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if c.authorMatched {
                        LGTag(text: "作者一致", tint: .green)
                    }
                    if !c.nameExact {
                        LGTag(text: "书名近似", tint: .orange)
                    }
                    Spacer(minLength: 4)
                    if preparingID == c.id {
                        ProgressView()
                    } else {
                        Text(latencyText(c.latencyMs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(latencyColor(c.latencyMs))
                    }
                }
                Text("《\(c.name)》\(c.author.isEmpty ? "" : " · \(c.author)")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !c.latestChapter.isEmpty {
                    Text("最新：\(c.latestChapter)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if preparingID == c.id {
                    Text("正在加载目录并对齐阅读进度…")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
                if let err = rowErrors[c.id] {
                    Text("切换失败：\(err)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(preparingID != nil)
    }

    private func latencyText(_ ms: Int) -> String {
        ms >= 1000 ? String(format: "%.1fs", Double(ms) / 1000) : "\(ms)ms"
    }

    private func latencyColor(_ ms: Int) -> Color {
        ms < 1500 ? .green : (ms < 5000 ? .orange : .red)
    }

    // MARK: - 动作

    private func startScan() {
        scanTask?.cancel()
        state = SourceSwitchScanState()
        rowErrors = [:]
        let target = book
        let sources = sourceStore.sources
        let current = currentSource
        scanTask = Task {
            await SourceSwitchService.scan(book: target, sources: sources, current: current) { snapshot in
                state = snapshot
            }
        }
    }

    private func choose(_ c: SourceSwitchCandidate) {
        guard preparingID == nil else { return }
        let key = BookSource.normalizedURL(c.sourceId)
        guard let source = sourceStore.sources.first(where: { BookSource.normalizedURL($0.bookSourceUrl) == key }) else {
            rowErrors[c.id] = "书源已不存在"
            return
        }
        preparingID = c.id
        rowErrors[c.id] = nil
        let target = book
        let offset = pageOffset
        prepareTask = Task { @MainActor in
            do {
                let prepared = try await SourceSwitchService.prepare(
                    book: target, candidate: c, source: source, automatic: false, pageOffset: offset)
                guard !Task.isCancelled else { return }
                preparingID = nil
                scanTask?.cancel()
                onSwitched(prepared)
                dismiss()
            } catch {
                preparingID = nil
                rowErrors[c.id] = error.localizedDescription
            }
        }
    }
}
