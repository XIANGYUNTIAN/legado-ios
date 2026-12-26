import SwiftUI

// MARK: - 发现的书籍

struct ExploredBook: Identifiable {
    let id = UUID()
    let name: String
    let author: String
    let intro: String
    let bookUrl: String
    let coverUrl: String
    let lastChapter: String
    /// 结果来源书源（多源遍历时为每条结果标注出处，方便加入书架时回写 sourceId）
    let sourceId: String
    let sourceName: String

    init(name: String, author: String, intro: String, bookUrl: String,
         coverUrl: String, lastChapter: String, sourceId: String = "", sourceName: String = "") {
        self.name = name
        self.author = author
        self.intro = intro
        self.bookUrl = bookUrl
        self.coverUrl = coverUrl
        self.lastChapter = lastChapter
        self.sourceId = sourceId
        self.sourceName = sourceName
    }
}

// MARK: - 书源发现（分类页）

/// 单个书源的发现页：解析 exploreUrl 得到分类（legado ExploreKind），以标签网格展示；
/// 点分类进入 ExploreBookListView 分页浏览书籍。
/// 分类解析（含 `@js:` / `<js>` 脚本）在后台线程执行，结果按书源缓存在内存中。
struct SourceExploreView: View {
    let source: BookSource

    @State private var kinds: [ExploreKind] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didLoad = false
    @State private var showDetail = false
    @State private var showBrowser = false

    var body: some View {
        Group {
            if isLoading && kinds.isEmpty {
                ProgressView("正在解析发现分类…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = errorMessage, kinds.isEmpty {
                ContentUnavailableView {
                    Label("发现分类解析失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { load(force: true) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if kinds.filter(\.isNavigable).isEmpty && didLoad {
                ContentUnavailableView(
                    "该书源没有发现分类",
                    systemImage: "safari",
                    description: Text("exploreUrl 未解析出可用的「分类::地址」；可在规则中检查，或到书架用搜索找书")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    ExploreKindGrid(source: source, kinds: kinds)
                        .padding(LGDesign.Spacing.lg)
                }
                .background(LGDesign.pageBackground)
                .refreshable { await reload() }
            }
        }
        .navigationTitle(source.bookSourceName.isEmpty ? "发现" : source.bookSourceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 14) {
                    if !source.siteURLs.isEmpty {
                        Button { showBrowser = true } label: {
                            Image(systemName: "safari")
                        }
                    }
                    Button("规则") {
                        showDetail = true
                    }
                }
            }
        }
        .onAppear { if !didLoad { load(force: false) } }
        .sheet(isPresented: $showDetail) {
            // 包一层 NavigationStack：详情里的「站点浏览 / 规则 / 测试台」是 NavigationLink，裸 sheet 里点不动
            NavigationStack {
                SourceDetailView(source: source, showsExploreLink: false)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showDetail = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showBrowser) {
            if let site = source.siteURLs.first {
                SourceBrowserView(title: source.bookSourceName, initialURL: site)
            }
        }
    }

    private func load(force: Bool) {
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        let source = self.source
        Task { @MainActor in
            do {
                let result = try await ExploreService.kinds(for: source, forceRefresh: force)
                kinds = result
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
            didLoad = true
        }
    }

    @MainActor
    private func reload() async {
        do {
            kinds = try await ExploreService.kinds(for: source, forceRefresh: true)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        didLoad = true
    }
}

// MARK: - 分类网格

/// 发现分类网格：分组标题（url 为空的条目）独占一行，分类以胶囊标签自适应排列；
/// style.layout_flexBasisPercent≈1 的分类独占一行。
struct ExploreKindGrid: View {
    let source: BookSource
    let kinds: [ExploreKind]

    private enum Block: Identifiable {
        case grid(Int, [ExploreKind])
        case wide(ExploreKind)

        var id: String {
            switch self {
            case .grid(let i, _): return "g\(i)"
            case .wide(let k): return "w\(k.index)"
            }
        }
    }

    private var sections: [ExploreKindSection] { ExploreKindParser.sections(kinds) }

    private func blocks(_ kinds: [ExploreKind]) -> [Block] {
        var result: [Block] = []
        var pending: [ExploreKind] = []
        for kind in kinds {
            if kind.isFullWidth {
                if !pending.isEmpty {
                    result.append(.grid(pending[0].index, pending))
                    pending = []
                }
                result.append(.wide(kind))
            } else {
                pending.append(kind)
            }
        }
        if !pending.isEmpty { result.append(.grid(pending[0].index, pending)) }
        return result
    }

    private var columns: [GridItem] { [GridItem(.adaptive(minimum: 84), spacing: LGDesign.Spacing.sm)] }

    var body: some View {
        VStack(alignment: .leading, spacing: LGDesign.Spacing.md) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: LGDesign.Spacing.sm) {
                    if let title = section.title, !title.isEmpty {
                        Text(title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(blocks(section.kinds)) { block in
                        switch block {
                        case .wide(let kind):
                            chipLink(kind)
                        case .grid(_, let items):
                            LazyVGrid(columns: columns, alignment: .leading, spacing: LGDesign.Spacing.sm) {
                                ForEach(items) { kind in
                                    chipLink(kind)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chipLink(_ kind: ExploreKind) -> some View {
        NavigationLink {
            ExploreBookListView(source: source, kind: kind)
        } label: {
            Text(kind.title.isEmpty ? "未命名" : kind.title)
                .font(.footnote)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, LGDesign.Spacing.sm)
                .padding(.vertical, 7)
                .foregroundStyle(Color.primary)
                .background(
                    Capsule().fill(LGDesign.fill)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 分类书籍列表（分页）

/// 某个发现分类下的书籍：地址走 AnalyzeUrl（{{page}} / <a,b> / ,{选项} / JS），
/// 列表按 ruleExplore（bookList 为空时退回 ruleSearch）解析；滚动到底自动加载下一页。
struct ExploreBookListView: View {
    let source: BookSource
    let kind: ExploreKind

    @EnvironmentObject private var bookStore: BookStore

    @State private var books: [ExploredBook] = []
    @State private var seenKeys: Set<String> = []
    @State private var nextPage = 1
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var didStart = false
    @State private var addedMessage: String?
    /// 行点按 → 书籍详情
    @State private var detailCandidate: Book?
    @State private var detailIntro: String?

    var body: some View {
        Group {
            if books.isEmpty && isLoading {
                ProgressView("正在发现书籍…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty, let error = errorMessage {
                ContentUnavailableView {
                    Label("发现失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("重试") { reset(); loadNext() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if books.isEmpty && didStart && !hasMore {
                ContentUnavailableView(
                    "该分类没有书籍",
                    systemImage: "magnifyingglass",
                    description: Text("规则未从该分类页解析出书籍；可检查书源的 ruleExplore 规则")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(books) { book in
                        exploredRow(book)
                    }
                    footer
                }
                .listStyle(.plain)
                .refreshable { await refresh() }
            }
        }
        .navigationTitle(kind.title.isEmpty ? source.bookSourceName : kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: Binding(
            get: { detailCandidate != nil },
            set: { if !$0 { detailCandidate = nil } }
        )) {
            if let candidate = detailCandidate {
                BookDetailView(book: candidate, intro: detailIntro)
            }
        }
        .onAppear {
            if !didStart {
                didStart = true
                loadNext()
            }
        }
        .alert("提示", isPresented: Binding(
            get: { addedMessage != nil },
            set: { if !$0 { addedMessage = nil } }
        )) {
            Button("好") { addedMessage = nil }
        } message: {
            Text(addedMessage ?? "")
        }
    }

    @ViewBuilder
    private var footer: some View {
        if hasMore {
            HStack {
                Spacer()
                if let error = errorMessage {
                    VStack(spacing: 4) {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Button("加载失败，点此重试") { loadNext() }
                            .font(.footnote)
                            .buttonStyle(.borderless)
                    }
                } else {
                    ProgressView()
                }
                Spacer()
            }
            .listRowSeparator(.hidden)
            .onAppear {
                if errorMessage == nil { loadNext() }
            }
        } else if !books.isEmpty {
            Text("没有更多了")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
        }
    }

    @MainActor
    private func refresh() async {
        reset()
        loadNext()
    }

    private func reset() {
        books = []
        seenKeys = []
        nextPage = 1
        hasMore = true
        errorMessage = nil
    }

    private func loadNext() {
        guard !isLoading, hasMore, let url = kind.url else { return }
        isLoading = true
        errorMessage = nil
        let page = nextPage
        let source = self.source
        Task { @MainActor in
            do {
                let result = try await ExploreService.books(source: source, kindUrl: url, page: page)
                var added = 0
                var newKeys = seenKeys
                var appended: [ExploredBook] = []
                for book in result {
                    let key = book.bookUrl.isEmpty ? "name:\(book.name)" : book.bookUrl
                    if newKeys.insert(key).inserted {
                        appended.append(book)
                        added += 1
                    }
                }
                seenKeys = newKeys
                books.append(contentsOf: appended)
                nextPage = page + 1
                // 无新书（空页 / 与上一页重复）即视为到底；地址不含分页变量则只取一页
                hasMore = added > 0 && ExploreService.supportsPaging(url)
            } catch {
                errorMessage = error.localizedDescription
                if books.isEmpty { hasMore = false }
            }
            isLoading = false
        }
    }

    private func exploredRow(_ book: ExploredBook) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if !book.coverUrl.isEmpty, let coverURL = URL(string: book.coverUrl) {
                AsyncImage(url: coverURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .frame(width: 44, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Rectangle().fill(.quaternary)
                    .frame(width: 44, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(book.name.isEmpty ? "（无书名）" : book.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !book.author.isEmpty {
                    Text(book.author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !book.lastChapter.isEmpty {
                    Text("最新：\(book.lastChapter)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if !book.intro.isEmpty {
                    Text(book.intro)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            Button {
                addToShelf(book)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.borderless)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // 行点按 → 书籍详情（简介 / 换源 / 加入书架 / 开始阅读）；⊕ 仍为快捷加入
            guard !book.bookUrl.isEmpty else { return }
            detailIntro = book.intro
            detailCandidate = Book.candidate(from: book,
                                             fallbackSourceId: source.bookSourceUrl,
                                             fallbackSourceName: source.bookSourceName)
        }
    }

    private func addToShelf(_ book: ExploredBook) {
        guard !book.bookUrl.isEmpty else {
            addedMessage = "该书目没有可用链接，无法加入书架"
            return
        }
        if bookStore.books.contains(where: { $0.sourceId == source.bookSourceUrl && $0.bookUrl == book.bookUrl }) {
            addedMessage = "《\(book.name)》已在书架"
            return
        }
        let newBook = Book(
            id: UUID().uuidString,
            title: book.name.isEmpty ? "未命名" : book.name,
            author: book.author.isEmpty ? "未知" : book.author,
            format: .txt,
            fileRelativePath: nil,
            remoteURL: book.bookUrl,
            addedAt: Date(),
            fileSize: nil,
            sourceId: source.bookSourceUrl,
            bookUrl: book.bookUrl,
            originName: source.bookSourceName,
            coverRemoteURL: book.coverUrl.isEmpty ? nil : book.coverUrl
        )
        var stored = newBook
        stored.originalSourceId = source.bookSourceUrl
        if !book.lastChapter.isEmpty { stored.latestChapterTitle = book.lastChapter }
        bookStore.addBook(stored)
        addedMessage = "已加入书架：《\(newBook.title)》"
    }
}
