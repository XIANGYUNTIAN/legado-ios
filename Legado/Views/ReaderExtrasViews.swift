import SwiftUI

// MARK: - 阅读器扩展（Phase 3：书签 / 书内全文搜索 / 点段朗读）
//
// 这里只放与 BookReaderView 状态解耦的子视图与模型：阅读器通过闭包把「取某章正文」「跳到某处」交进来，
// 避免把更多分支塞进 BookReaderView 的 body（类型检查已接近上限）。

/// 长按段落后的操作对象（滚动模式段落 / 分页模式长按位置）
struct ReaderParagraphTarget: Identifiable {
    let id = UUID()
    let chapter: Int
    /// 段首在正文中的偏移（UTF-16，不含标题头）
    let bodyOffset: Int
    /// 段落原文（复制用）
    let text: String
}

// MARK: - 目录 sheet 的分页

enum ReaderTocTab: String, CaseIterable, Identifiable {
    case toc = "目录"
    case bookmarks = "书签"
    var id: String { rawValue }
}

// MARK: - 书签列表

struct BookmarkListView: View {
    let bookId: String
    let chapterTitles: [String]
    let onJump: (Bookmark) -> Void

    @ObservedObject private var store = BookmarkStore.shared

    var body: some View {
        let marks = store.bookmarks(for: bookId)
        if marks.isEmpty {
            ContentUnavailableView {
                Label("暂无书签", systemImage: "bookmark")
            } description: {
                Text("阅读时点顶栏 ⋯ ›「添加书签」，或长按段落选「在此添加书签」。")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(marks) { mark in
                    Button {
                        onJump(mark)
                    } label: {
                        row(mark)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            store.remove(mark)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private func row(_ mark: Bookmark) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "bookmark.fill")
                    .font(.caption)
                    .foregroundStyle(.tint)
                Text(mark.chapterTitle.isEmpty ? "第 \(mark.chapterIndex + 1) 章" : mark.chapterTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(mark.createdAt, format: .dateTime.month().day().hour().minute())
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !mark.excerpt.isEmpty {
                Text(mark.excerpt)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - 书内全文搜索

/// 搜索状态（由阅读器持有：关掉搜索面板再打开，上次的关键词与结果还在）
@MainActor
final class BookTextSearchModel: ObservableObject {
    @Published var query = ""
    /// 未缓存的网络章节是否联网获取（默认只搜已加载 / 已缓存的章节）
    @Published var fetchMissing = false
    @Published private(set) var hits: [BookTextSearchHit] = []
    @Published private(set) var isSearching = false
    @Published private(set) var scanned = 0
    @Published private(set) var total = 0
    /// 跳过的章节数（未缓存且没勾选联网，或联网失败 / 图片页）
    @Published private(set) var skipped = 0
    @Published private(set) var searchedQuery: String? = nil
    @Published private(set) var truncated = false

    /// 全书结果上限
    static let totalLimit = 1000

    private var task: Task<Void, Never>?

    /// 逐章搜索。textFor(章, 是否联网) 返回显示用正文（已应用替换规则）；nil = 该章没有可搜文本
    func start(count: Int, textFor: @escaping @MainActor (Int, Bool) async -> String?) {
        cancel()
        guard let q = BookTextSearch.normalizedQuery(query), count > 0 else { return }
        let fetch = fetchMissing
        hits = []
        scanned = 0
        skipped = 0
        total = count
        truncated = false
        searchedQuery = q
        isSearching = true
        task = Task { @MainActor [weak self] in
            for index in 0..<count {
                guard let self, !Task.isCancelled else { break }
                guard let text = await textFor(index, fetch), !text.isEmpty else {
                    self.skipped += 1
                    self.scanned = index + 1
                    continue
                }
                let remaining = Self.totalLimit - self.hits.count
                let found = await Task.detached(priority: .userInitiated) {
                    BookTextSearch.find(q, in: text, chapter: index, limit: min(remaining, 200))
                }.value
                guard !Task.isCancelled else { break }
                if !found.isEmpty { self.hits.append(contentsOf: found) }
                self.scanned = index + 1
                if self.hits.count >= Self.totalLimit {
                    self.truncated = true
                    break
                }
            }
            self?.isSearching = false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        isSearching = false
    }
}

struct BookTextSearchView: View {
    @ObservedObject var model: BookTextSearchModel
    let chapterTitles: [String]
    /// 网络书：可勾选「联网获取未缓存章节」；本地书全部正文都在手边
    let canFetch: Bool
    let textFor: @MainActor (Int, Bool) async -> String?
    let onJump: (BookTextSearchHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchHeader
                Divider()
                resultList
            }
            .navigationTitle("搜索全文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear { if model.hits.isEmpty { focused = true } }
            // 关掉面板即停止（尤其是联网获取）
            .onDisappear { model.cancel() }
        }
    }

    private var searchHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("在本书中搜索", text: $model.query)
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { run() }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                .padding(8)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                if model.isSearching {
                    Button("停止") { model.cancel() }
                } else {
                    Button("搜索") { run() }
                        .disabled(BookTextSearch.normalizedQuery(model.query) == nil)
                }
            }
            if canFetch {
                Toggle("联网获取未缓存的章节（较慢）", isOn: $model.fetchMissing)
                    .font(.footnote)
                    .disabled(model.isSearching)
            }
            statusLine
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var statusLine: some View {
        if model.searchedQuery != nil {
            HStack(spacing: 6) {
                if model.isSearching { ProgressView().controlSize(.small) }
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var statusText: String {
        var parts: [String] = []
        if model.isSearching {
            parts.append("已搜 \(model.scanned)/\(model.total) 章")
        } else {
            parts.append("共 \(model.hits.count) 处")
        }
        if model.skipped > 0 {
            parts.append(canFetch && !model.fetchMissing
                         ? "\(model.skipped) 章未缓存已跳过"
                         : "\(model.skipped) 章无可搜文本")
        }
        if model.truncated { parts.append("结果过多，仅显示前 \(BookTextSearchModel.totalLimit) 处") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var resultList: some View {
        if model.hits.isEmpty {
            if model.searchedQuery != nil, !model.isSearching {
                ContentUnavailableView.search(text: model.searchedQuery ?? "")
            } else {
                Spacer()
            }
        } else {
            List(model.hits) { hit in
                Button {
                    onJump(hit)
                    dismiss()
                } label: {
                    hitRow(hit)
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
    }

    private func hitRow(_ hit: BookTextSearchHit) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(chapterTitles[safe: hit.chapter] ?? "第 \(hit.chapter + 1) 章")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(Self.highlighted(hit))
                .font(.subheadline)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    static func highlighted(_ hit: BookTextSearchHit) -> AttributedString {
        var match = AttributedString(hit.match)
        match.foregroundColor = .accentColor
        match.font = .subheadline.weight(.semibold)
        return AttributedString(hit.before) + match + AttributedString(hit.after)
    }

    private func run() {
        focused = false
        model.start(count: chapterTitles.count, textFor: textFor)
    }
}

// MARK: - 滚动模式逐段正文（长按段落：从这里朗读 / 加书签 / 复制）

enum ReaderParagraphAction {
    case listen
    case bookmark
    case copy
}

/// 一章正文按段渲染。Equatable + .equatable()：滚动时阅读器 body 每帧重算，
/// 输入（正文与排版）不变就跳过本视图的重算，避免逐段渲染拖慢滚动。
/// 每段带 id `p-<章>-<段起点>`，供书签 / 搜索结果精确滚动定位。
struct ReaderParagraphsText: View, Equatable {
    let chapter: Int
    let text: String
    let font: Font
    let tracking: CGFloat
    let lineSpacing: CGFloat
    let color: Color
    let onAction: (ReaderParagraphAction, Int, String) -> Void

    static func == (a: ReaderParagraphsText, b: ReaderParagraphsText) -> Bool {
        a.chapter == b.chapter && a.text == b.text && a.font == b.font
            && a.tracking == b.tracking && a.lineSpacing == b.lineSpacing && a.color == b.color
    }

    static func anchorID(chapter: Int, offset: Int) -> String { "p-\(chapter)-\(offset)" }

    var body: some View {
        VStack(alignment: .leading, spacing: lineSpacing) {
            ForEach(BookTextSearch.lines(text), id: \.offset) { line in
                paragraph(line.text, offset: line.offset)
            }
        }
    }

    private func paragraph(_ line: String, offset: Int) -> some View {
        Text(line.isEmpty ? " " : line)
            .font(font)
            .tracking(tracking)
            .lineSpacing(lineSpacing)
            .multilineTextAlignment(.leading)
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button { onAction(.listen, offset, line) } label: {
                        Label("从这里朗读", systemImage: "headphones")
                    }
                    Button { onAction(.bookmark, offset, line) } label: {
                        Label("在此添加书签", systemImage: "bookmark")
                    }
                    Button { onAction(.copy, offset, line) } label: {
                        Label("复制本段", systemImage: "doc.on.doc")
                    }
                }
            }
            .id(Self.anchorID(chapter: chapter, offset: offset))
    }
}

/// 阅读页轻提示（加书签等），2 秒后自动消失
struct ReaderToast: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 90)
            .transition(.opacity)
    }
}

/// 滚动模式「跳到某处」：令牌变化时滚到目标 id（顶部对齐）
struct ReaderScrollJumpModifier: ViewModifier {
    let token: Int
    let target: String?
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        content.onChange(of: token) { _, _ in
            guard let target else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(target, anchor: .top)
            }
        }
    }
}
