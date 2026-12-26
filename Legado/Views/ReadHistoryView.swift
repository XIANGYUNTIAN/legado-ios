import SwiftUI

/// 我的 › 阅读记录：按日期分组，最近在前；点书架上仍有的书直接继续阅读
struct ReadHistoryView: View {
    @EnvironmentObject private var bookStore: BookStore
    @ObservedObject private var history = ReadHistoryStore.shared

    @State private var query = ""
    @State private var openBook: Book?
    @State private var showReader = false

    private struct DaySection: Identifiable {
        let title: String
        let items: [ReadHistoryEntry]
        var id: String { title }
    }
    @State private var showClearConfirm = false

    private var filtered: [ReadHistoryEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return history.entries }
        return history.entries.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.author.localizedCaseInsensitiveContains(q) }
    }

    /// 按天分组（今天 / 昨天 / 具体日期）
    private var sections: [DaySection] {
        let cal = Calendar.current
        var order: [String] = []
        var map: [String: [ReadHistoryEntry]] = [:]
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "M月d日 EEEE"
        for e in filtered {
            let key: String
            if cal.isDateInToday(e.lastReadAt) { key = "今天" }
            else if cal.isDateInYesterday(e.lastReadAt) { key = "昨天" }
            else { key = df.string(from: e.lastReadAt) }
            if map[key] == nil { order.append(key) }
            map[key, default: []].append(e)
        }
        return order.map { DaySection(title: $0, items: map[$0] ?? []) }
    }

    var body: some View {
        List {
            if !history.entries.isEmpty && query.isEmpty {
                Section {
                    HStack(spacing: LGDesign.Spacing.lg) {
                        stat("\(history.entries.count)", "读过")
                        stat("\(history.booksRead(inLastDays: 7))", "近 7 天")
                        stat("\(history.booksRead(inLastDays: 30))", "近 30 天")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            ForEach(sections) { section in
                Section(section.title) {
                    ForEach(section.items) { e in
                        row(e)
                    }
                    .onDelete { offsets in
                        history.delete(ids: offsets.map { section.items[$0].bookId })
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $query, prompt: "书名 / 作者")
        .navigationTitle("阅读记录")
        .toolbar {
            if !history.entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") { showClearConfirm = true }
                }
            }
        }
        .overlay {
            if history.entries.isEmpty {
                ContentUnavailableView("还没有阅读记录", systemImage: "clock",
                                       description: Text("从书架打开书、翻到新章节后会记在这里"))
            }
        }
        .confirmationDialog("清空阅读记录", isPresented: $showClearConfirm) {
            Button("清空全部记录", role: .destructive) { history.clear() }
            Button("取消", role: .cancel) { }
        } message: {
            Text("只清除记录，不影响书架和阅读进度。")
        }
        .navigationDestination(isPresented: $showReader) {
            if let book = openBook {
                BookReaderView(book: book)
            }
        }
    }

    private func row(_ e: ReadHistoryEntry) -> some View {
        let shelfBook = bookStore.book(id: e.bookId)
        return Button {
            if let b = shelfBook {
                bookStore.markOpened(b.id)
                openBook = b
                showReader = true
            }
        } label: {
            HStack(spacing: 12) {
                if let b = shelfBook {
                    BookCoverView(book: b)
                } else {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.secondary.opacity(0.15))
                        .frame(width: 44, height: 62)
                        .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(e.title).font(.body).foregroundStyle(.primary).lineLimit(1)
                    Text(e.author.isEmpty ? "未知作者" : e.author)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(progressText(e))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text(e.lastReadAt, style: .time)
                        .font(.caption2).foregroundStyle(.tertiary)
                    if shelfBook == nil {
                        Text("已移出书架").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(shelfBook == nil)
    }

    private func progressText(_ e: ReadHistoryEntry) -> String {
        var s = "读到 "
        if let t = e.chapterTitle, !t.isEmpty { s += t } else { s += "第 \(e.chapterIndex + 1) 章" }
        if let total = e.totalChapters, total > 0 { s += "（\(min(e.chapterIndex + 1, total))/\(total)）" }
        return s
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title3.weight(.semibold).monospacedDigit())
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}
