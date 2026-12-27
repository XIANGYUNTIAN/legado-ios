import SwiftUI

/// 书籍详情：书架长按「书籍详情」、搜索结果行、发现书单行的共同落点。
///
/// - 书架上的书：显示进度 / 最新章节 / 当前书源，可换源、切回原书源、导出 TXT。
/// - 搜索 / 发现来的候选书（尚未入架）：显示简介与最新章节，底部「加入书架」；
///   未入架也可直接「开始阅读」或先换源（换源结果只作用于本页草稿，加入书架时一并保存）。
/// - 底部固定：未入架时「加入书架 + 开始阅读」，已入架时「开始阅读」。
struct BookDetailView: View {
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var sourceStore: BookSourceStore

    /// 本页草稿（未入架的候选书在此换源；已入架时以书架上的最新值为准）
    @State private var draft: Book
    /// 来自搜索 / 发现列表的简介（书架书没有存简介）
    private let intro: String?

    @State private var showReader = false
    @State private var exportURL: URL? = nil
    @State private var showExport = false
    @State private var message: String? = nil
    @State private var showSourceSwitch = false
    @State private var showRemoveConfirm = false
    @State private var showChangeCover = false
    @State private var showEditInfo = false
    @Environment(\.dismiss) private var dismiss

    /// 从阅读器顶栏打开（sheet）：只看信息，不放换源 / 开始阅读 / 移出书架（这些都在阅读器里），右上「完成」关闭
    private let fromReader: Bool

    init(book: Book, intro: String? = nil, fromReader: Bool = false) {
        self.fromReader = fromReader
        _draft = State(initialValue: book)
        let trimmed = intro?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.intro = trimmed.isEmpty ? nil : trimmed
    }

    /// 书架上对应的书：先按 id，再按「同书源 + 同 bookUrl」（搜索结果已在架时也能认出来）
    private var shelfBook: Book? {
        if let b = bookStore.book(id: draft.id) { return b }
        guard let sid = draft.sourceId, !sid.isEmpty,
              let url = draft.bookUrl, !url.isEmpty else { return nil }
        return bookStore.books.first { $0.sourceId == sid && $0.bookUrl == url }
    }

    private var isOnShelf: Bool { shelfBook != nil }

    /// 当前展示 / 阅读用的书
    private var current: Book { shelfBook ?? draft }

    private var canExport: Bool {
        bookStore.fileURL(for: current) != nil && current.format.isTextExportable
    }

    /// 可阅读条件：有本地文件（且非 .doc），或已关联书源与书籍 URL
    private var canRead: Bool {
        (bookStore.fileURL(for: current) != nil && current.format != .doc) || current.supportsRuleReading
    }

    var body: some View {
        let book = current
        List {
            Section {
                HStack(alignment: .top, spacing: 16) {
                    BookCoverView(book: book, size: CGSize(width: 96, height: 134))
                        .onTapGesture { if isOnShelf && !fromReader { showChangeCover = true } }
                        .accessibilityHint(isOnShelf && !fromReader ? "点按换封面" : "")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(book.displayTitle)
                            .font(.title3.weight(.bold))
                            .lineLimit(3)
                        Text(book.author)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if book.supportsRuleReading, let name = book.originName, !name.isEmpty {
                            Label(name, systemImage: "server.rack")
                                .font(.caption)
                                .foregroundStyle(.tint)
                                .lineLimit(1)
                        } else {
                            LGTag(text: book.format.rawValue.uppercased())
                        }
                        if isOnShelf {
                            Text("已在书架")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
            }

            Section("阅读") {
                if let progress = ShelfProgressText.progress(book), isOnShelf {
                    LabeledContent("进度", value: progress)
                }
                if let latest = book.latestChapterTitle, !latest.isEmpty {
                    LabeledContent("最新章节", value: latest)
                }
                if book.supportsRuleReading {
                    LabeledContent("当前书源", value: book.originName ?? "未知")
                }
                if book.supportsRuleReading, !fromReader {
                    Button {
                        showSourceSwitch = true
                    } label: {
                        Label("换源", systemImage: "arrow.triangle.2.circlepath")
                    }
                    if let rec = book.sourceSwitch, rec.sourceId?.isEmpty == false {
                        Button {
                            if let reverted = bookStore.revertSourceSwitch(book) {
                                draft = reverted
                            }
                        } label: {
                            Label("切回原书源「\(rec.originName ?? "上一个书源")」", systemImage: "arrow.uturn.backward")
                        }
                    }
                }
            }

            if let intro {
                Section("简介") {
                    Text(intro)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Section("信息") {
                LabeledContent("格式", value: book.format.rawValue.uppercased())
                if let size = book.fileSize {
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                if let original = book.originalFileName, !original.isEmpty {
                    LabeledContent("原始文件名") {
                        Text(original)
                            .font(.caption)
                            .textSelection(.enabled)
                            .lineLimit(3)
                    }
                }
                if let p = book.fileRelativePath {
                    LabeledContent("本地文件", value: p)
                }
                if let u = book.remoteURL {
                    LabeledContent("来源链接") {
                        Text(u)
                            .font(.caption)
                            .textSelection(.enabled)
                            .lineLimit(3)
                    }
                }
                if isOnShelf, !fromReader {
                    Button {
                        showChangeCover = true
                    } label: {
                        Label("换封面", systemImage: "photo")
                    }
                }
                if isOnShelf, !fromReader, book.isLocalFile {
                    Button {
                        showEditInfo = true
                    } label: {
                        Label("编辑书籍信息", systemImage: "pencil")
                    }
                }
                if canExport {
                    Button {
                        exportBook()
                    } label: {
                        Label("导出 TXT", systemImage: "square.and.arrow.up")
                    }
                }
            }

            if isOnShelf, !fromReader {
                Section {
                    Button(role: .destructive) {
                        showRemoveConfirm = true
                    } label: {
                        Label("移出书架", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle(book.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if !fromReader { bottomBar }
        }
        .toolbar {
            if fromReader {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .sheet(isPresented: $showChangeCover) {
            ChangeCoverView(book: current)
        }
        .sheet(isPresented: $showEditInfo) {
            EditBookInfoView(book: current)
        }
        .sheet(isPresented: $showSourceSwitch) {
            SourceSwitchView(book: current) { prepared in
                // 在架：落盘并刷新；未入架：只更新本页草稿（applySourceSwitch 对不在架的书只返回新 Book）
                draft = bookStore.applySourceSwitch(prepared)
            }
        }
        .navigationDestination(isPresented: $showReader) {
            BookReaderView(book: current)
        }
        .sheet(isPresented: $showExport) {
            if let url = exportURL {
                ShareSheet(items: [url])
            }
        }
        .confirmationDialog("移出书架", isPresented: $showRemoveConfirm) {
            Button("移出《\(book.displayTitle)》", role: .destructive) {
                bookStore.delete(ids: [book.id])
                dismiss()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将从书架删除这本书（本地书会一并删除文件），且不可恢复。")
        }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    // MARK: - 底部固定操作条

    private var bottomBar: some View {
        VStack(spacing: 6) {
            if !canRead {
                Text(current.format == .doc
                     ? "该书籍格式（.doc）暂不支持，请另存为 .docx 或 .txt 后导入"
                     : "该书籍暂不支持阅读")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if !isOnShelf {
                    Button {
                        addToShelf()
                    } label: {
                        Label("加入书架", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(!current.supportsRuleReading)
                }
                Button {
                    showReader = true
                } label: {
                    Label(readButtonTitle, systemImage: isAudioSource ? "headphones" : "book.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!canRead)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    /// 有声书源：按钮写「开始播放」
    private var isAudioSource: Bool {
        guard let sid = current.sourceId, !sid.isEmpty else { return false }
        let key = BookSource.normalizedURL(sid)
        return sourceStore.sources.first {
            BookSource.normalizedURL($0.bookSourceUrl) == key && $0.bookSourceType == .audio
        } != nil
    }

    private var readButtonTitle: String {
        if isAudioSource {
            return isOnShelf && current.lastChapterIndex > 0 ? "继续播放" : "开始播放"
        }
        return isOnShelf && current.lastChapterIndex > 0 ? "继续阅读" : "开始阅读"
    }

    private func addToShelf() {
        guard current.supportsRuleReading else {
            message = "该书目缺少书源或链接，无法加入书架"
            return
        }
        guard !isOnShelf else { return }
        var book = draft
        book.addedAt = Date()
        if book.originalSourceId == nil { book.originalSourceId = book.sourceId }
        bookStore.addBook(book)
        draft = book
    }

    private func exportBook() {
        let book = current
        guard let url = bookStore.fileURL(for: book) else {
            message = "该书没有本地文件，无法导出"
            return
        }
        Task {
            do {
                let text = try await BookExporter.exportText(book: book, fileURL: url)
                let tmp = BookExporter.writeTxtFile(named: book.title, text: text)
                await MainActor.run {
                    exportURL = tmp
                    showExport = true
                }
            } catch {
                await MainActor.run { message = "导出失败：\(error.localizedDescription)" }
            }
        }
    }
}

// MARK: - 候选书（搜索 / 发现结果 → 未入架的 Book）

extension Book {
    /// 由搜索 / 发现列表的一条结果构造候选书（不入架）。sourceId 为空时用 fallback（发现页的当前书源）。
    static func candidate(from item: ExploredBook,
                          fallbackSourceId: String? = nil,
                          fallbackSourceName: String? = nil) -> Book {
        let sid = item.sourceId.isEmpty ? (fallbackSourceId ?? "") : item.sourceId
        let sname = item.sourceName.isEmpty ? fallbackSourceName : item.sourceName
        var book = Book(
            title: item.name.isEmpty ? "未命名" : item.name,
            author: item.author.isEmpty ? "未知" : item.author,
            format: .txt,
            remoteURL: item.bookUrl.isEmpty ? nil : item.bookUrl,
            sourceId: sid.isEmpty ? nil : sid,
            bookUrl: item.bookUrl.isEmpty ? nil : item.bookUrl,
            originName: sname,
            coverRemoteURL: item.coverUrl.isEmpty ? nil : item.coverUrl
        )
        book.originalSourceId = book.sourceId
        let latest = item.lastChapter.trimmingCharacters(in: .whitespacesAndNewlines)
        book.latestChapterTitle = latest.isEmpty ? nil : latest
        return book
    }
}

// MARK: - 书架进度文案

enum ShelfProgressText {
    /// 「读到 第 X/Y 章 · 章名」；从未打开过返回 nil
    static func progress(_ book: Book) -> String? {
        guard book.lastReadAt != nil || book.lastChapterIndex > 0 else { return nil }
        let n = book.lastChapterIndex + 1
        var text: String
        if let total = book.totalChapterCount, total > 0 {
            let pct = Int((Double(min(n, total)) / Double(total) * 100).rounded())
            text = "第 \(n)/\(total) 章（\(pct)%）"
        } else {
            text = "第 \(n) 章"
        }
        if let t = book.lastChapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            text += " · \(t)"
        }
        return text
    }
}
