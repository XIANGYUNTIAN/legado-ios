import SwiftUI
import UIKit

// MARK: - 本地漫画包阅读器（CBZ / ZIP）
//
// 纵向连续滚动（与书源漫画的 ComicPagesView 一致的阅读方式），但页图来自本地压缩包：
// 每页进入可视区时才从包里读出该条目并按屏宽下采样解码，离开可视区即释放，
// 另有约 64 MB 的解码缓存（ComicPageImageCache）供回翻。
// 进度：话 → BookStore.lastChapterIndex；话内页 → PagePositionStore（offset 字段存页序号）。
// 书源漫画的 ComicPagesView 是「网络 URL + 防盗链头」专用，这里数据源不同，单独成视图。

struct ComicArchiveReaderView: View {
    let book: Book

    @EnvironmentObject private var bookStore: BookStore
    @Environment(\.displayScale) private var displayScale

    @State private var chapters: [ComicChapterGroup] = []
    @State private var chapterIndex = 0
    @State private var scrolledPage: Int?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showChapterList = false
    @State private var chromeHidden = false

    private var archiveURL: URL? { bookStore.fileURL(for: book) }

    private var pages: [String] {
        chapters.indices.contains(chapterIndex) ? chapters[chapterIndex].entries : []
    }

    private var titleText: String {
        if chapters.count > 1, chapters.indices.contains(chapterIndex) {
            return chapters[chapterIndex].title
        }
        return book.displayTitle
    }

    var body: some View {
        Group {
            if isLoading {
                ProgressView("正在打开漫画包…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 16) {
                    ContentUnavailableView {
                        Label("无法打开漫画", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    }
                    Button("重试") {
                        Task { await open(forceReopen: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                pagesView
            }
        }
        .navigationTitle(titleText)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showChapterList = true
                } label: {
                    Image(systemName: "list.bullet")
                }
                .disabled(chapters.count <= 1)
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(chromeHidden)
        .sheet(isPresented: $showChapterList) { chapterList }
        .task { await open(forceReopen: false) }
        .onDisappear { saveProgress() }
    }

    // MARK: 页面

    private var pagesView: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(pages.indices, id: \.self) { idx in
                        if let url = archiveURL {
                            ComicArchivePageView(bookID: book.id,
                                                 archiveURL: url,
                                                 fallbackTitle: book.displayTitle,
                                                 entry: pages[idx],
                                                 index: idx,
                                                 width: width,
                                                 scale: displayScale)
                                .contentShape(Rectangle())
                                .onTapGesture { chromeHidden.toggle() }
                        }
                    }
                    chapterFooter
                        .frame(width: width)
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $scrolledPage, anchor: .top)
            .id(chapterIndex)
            .overlay(alignment: .bottomTrailing) {
                if !chromeHidden, !pages.isEmpty {
                    Text("\(min((scrolledPage ?? 0) + 1, pages.count)) / \(pages.count)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(12)
                }
            }
        }
        .background(Color(.systemBackground))
        .onChange(of: scrolledPage) { _, page in
            if let page { PagePositionStore.shared.save(bookId: book.id, chapter: chapterIndex, offset: page) }
        }
    }

    private var chapterFooter: some View {
        VStack(spacing: 12) {
            if chapterIndex + 1 < chapters.count {
                Button {
                    jump(to: chapterIndex + 1)
                } label: {
                    Label("下一话：\(chapters[chapterIndex + 1].title)", systemImage: "chevron.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text(chapters.count > 1 ? "已是最后一话" : "已读完")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if chapterIndex > 0 {
                Button {
                    jump(to: chapterIndex - 1)
                } label: {
                    Label("上一话", systemImage: "chevron.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 32)
    }

    private var chapterList: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List(chapters.indices, id: \.self) { i in
                    Button {
                        showChapterList = false
                        jump(to: i)
                    } label: {
                        HStack {
                            Text(chapters[i].title)
                                .foregroundStyle(i == chapterIndex ? Color.accentColor : Color.primary)
                            Spacer()
                            Text("\(chapters[i].entries.count) 页")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .id(i)
                }
                .onAppear { proxy.scrollTo(chapterIndex, anchor: .center) }
            }
            .navigationTitle("目录（\(chapters.count) 话）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showChapterList = false }
                }
            }
        }
    }

    // MARK: 打开 / 进度

    @MainActor
    private func open(forceReopen: Bool) async {
        guard let url = archiveURL else {
            errorMessage = ComicArchiveError.fileMissing.localizedDescription
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        if forceReopen { await ComicArchiveStore.shared.close(url: url) }
        do {
            let groups = try await ComicArchiveStore.shared.chapters(at: url, fallbackTitle: book.displayTitle)
            chapters = groups
            let saved = bookStore.book(id: book.id)?.lastChapterIndex ?? book.lastChapterIndex
            chapterIndex = min(max(saved, 0), max(groups.count - 1, 0))
            let page = PagePositionStore.shared.offset(bookId: book.id, chapter: chapterIndex) ?? 0
            isLoading = false
            bookStore.updateProgress(bookID: book.id, chapterIndex: chapterIndex,
                                     chapterTitle: groups[chapterIndex].title, totalChapters: groups.count)
            await restore(page: page)
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    /// 懒加载列表需先完成首次布局，scrollPosition 才能定位到第 N 页
    @MainActor
    private func restore(page: Int) async {
        guard page > 0, page < pages.count else { scrolledPage = 0; return }
        try? await Task.sleep(nanoseconds: 150_000_000)
        scrolledPage = page
    }

    private func jump(to index: Int) {
        guard chapters.indices.contains(index), index != chapterIndex else { return }
        saveProgress()
        chapterIndex = index
        scrolledPage = nil
        bookStore.updateProgress(bookID: book.id, chapterIndex: index,
                                 chapterTitle: chapters[index].title, totalChapters: chapters.count)
        PagePositionStore.shared.save(bookId: book.id, chapter: index, offset: 0)
        Task { await restore(page: 0) }
    }

    private func saveProgress() {
        guard chapters.indices.contains(chapterIndex) else { return }
        bookStore.updateProgress(bookID: book.id, chapterIndex: chapterIndex,
                                 chapterTitle: chapters[chapterIndex].title, totalChapters: chapters.count)
        if let page = scrolledPage {
            PagePositionStore.shared.save(bookId: book.id, chapter: chapterIndex, offset: page)
        }
    }
}

// MARK: - 单页

private struct ComicArchivePageView: View {
    let bookID: String
    let archiveURL: URL
    let fallbackTitle: String
    let entry: String
    let index: Int
    let width: CGFloat
    let scale: CGFloat

    @State private var image: UIImage?
    @State private var failure: String?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: width)
            } else if let failure {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("第 \(index + 1) 页：\(failure)")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        self.failure = nil
                        Task { await load() }
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
                .foregroundStyle(.secondary)
                .padding()
                .frame(width: width, height: max(200, width * 0.8))
            } else {
                ProgressView()
                    .frame(width: width, height: width * 1.4)
            }
        }
        .task(id: entry) { await load() }
    }

    @MainActor
    private func load() async {
        guard image == nil else { return }
        let px = max(width * scale, 320)
        let cache = ComicPageImageCache.shared
        let key = cache.key(bookID: bookID, entry: entry, width: px)
        if let hit = cache.image(for: key) {
            image = hit
            return
        }
        do {
            let decoded = try await ComicArchiveStore.shared.pageImage(
                url: archiveURL, fallbackTitle: fallbackTitle, entry: entry, targetPixelWidth: px)
            cache.store(decoded, for: key)
            image = decoded
        } catch {
            failure = error.localizedDescription
        }
    }
}
