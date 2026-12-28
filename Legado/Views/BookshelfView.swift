import SwiftUI
import Foundation
import UniformTypeIdentifiers

struct BookshelfView: View {
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var shelfSettings: BookshelfSettings
    @EnvironmentObject private var sourceStore: BookSourceStore
    @ObservedObject private var groupStore = ShelfGroupStore.shared

    // 分组 / 筛选 chips（记住上次选择）
    @AppStorage("bookshelf.filter") private var filterKey: String = "all"
    @State private var showGroupManager = false
    /// 「新建分组…」后要放进新分组的书（长按单本 / 多选批量）
    @State private var pendingGroupBookIDs: [String]? = nil
    @State private var newGroupName = ""

    // 下拉检查更新
    @State private var isCheckingUpdates = false
    @State private var banner: String?

    // 阅读器呈现
    @State private var selectedBook: Book? = nil
    @State private var showReader = false

    // 搜索 / URL 添加
    @State private var showURLSheet = false
    @State private var showSearch = false
    // 空书架引导：导入书源 / 制作书源
    @State private var showSourceImport = false
    @State private var showSourceMaker = false

    // 提示
    @State private var message: String?
    @State private var messageIsError = false
    @State private var showMsg = false

    // 批量选择（导出 / 删除）
    @State private var isSelecting = false
    @State private var selection = Set<String>()   // 存 book.id
    @State private var showDeleteConfirm = false

    // TXT 导出
    @State private var exportURL: URL? = nil
    @State private var showExport = false

    // 换源（长按书籍）
    @State private var switchingBook: Book? = nil
    // 换封面（长按书籍）
    @State private var coverBook: Book? = nil
    // 编辑书名 / 作者（本地书，长按）
    @State private var editingBook: Book? = nil

    // 长按：书籍详情 / 缓存（打开阅读器并弹下载面板）/ 移出书架
    @State private var detailBook: Book? = nil
    @State private var showDetail = false
    @State private var openDownloadOnLoad = false
    @State private var removingBook: Book? = nil

    var body: some View {
        Group {
            if shelfSettings.layout == .grid {
                gridShelf
            } else {
                listShelf
            }
        }
        .background(LGDesign.pageBackground)
        .navigationTitle("书架（\(bookStore.books.count)）")
        .safeAreaInset(edge: .top, spacing: 0) {
            if !bookStore.books.isEmpty && !isSelecting {
                filterChips
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if isSelecting {
                    Button("取消") { exitSelecting() }
                } else {
                    EmptyView()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 18) {
                    if isSelecting {
                        Button {
                            toggleSelectAll()
                        } label: {
                            Text(selection.count == visibleBooks.count && !visibleBooks.isEmpty ? "取消全选" : "全选")
                        }
                    } else {
                        // 书架右上：🔍 搜书 + 导入本地书（高频，直接露出）+ ⋯（URL 添加 / 布局 / 批量 / 分组 / 检查更新）
                        Button {
                            showSearch = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("搜索书籍")
                        Button {
                            presentLocalImport()
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .accessibilityLabel("导入本地书")
                        moreMenu
                    }
                }
            }
        }
        // 行内选择态底部条
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                HStack {
                    Text("已选 \(selection.count) 本")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    groupAssignMenu(ids: Array(selection)) {
                        Text("分组")
                    }
                    .disabled(selection.isEmpty)
                    Button {
                        tapExport()
                    } label: {
                        Text("导出（\(selection.count)）")
                    }
                    .disabled(selection.isEmpty)
                    Button {
                        tapDelete()
                    } label: {
                        Text("删除（\(selection.count)）")
                            .foregroundStyle(.red)
                    }
                    .disabled(selection.isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial)
            }
        }
        .navigationDestination(isPresented: $showReader) {
            if let book = selectedBook {
                BookReaderView(book: book, openDownloadOnLoad: openDownloadOnLoad)
            }
        }
        .navigationDestination(isPresented: $showDetail) {
            if let book = detailBook {
                BookDetailView(book: book)
            }
        }
        .onChange(of: showReader) { _, shown in
            if !shown { openDownloadOnLoad = false }
        }
        .confirmationDialog("移出书架", isPresented: Binding(
            get: { removingBook != nil },
            set: { if !$0 { removingBook = nil } }
        ), presenting: removingBook) { book in
            Button("移出《\(book.displayTitle)》", role: .destructive) {
                bookStore.delete(ids: [book.id])
                removingBook = nil
            }
            Button("取消", role: .cancel) { removingBook = nil }
        } message: { _ in
            Text("将从书架删除这本书（本地书会一并删除文件），且不可恢复。")
        }
        .sheet(isPresented: $showURLSheet) {
            AddBookByURLView { msg, isErr in
                message = msg
                messageIsError = isErr
                showMsg = true
            }
        }
        .sheet(isPresented: $showSourceImport) {
            ImportSourceView(extraMethods: true)
                .environmentObject(sourceStore)
        }
        .sheet(isPresented: $showSourceMaker) {
            SourceMakerView()
                .environmentObject(sourceStore)
        }
        .sheet(isPresented: $showSearch) {
            BookSearchView()
        }
        .sheet(isPresented: $showGroupManager) {
            ShelfGroupManageView()
        }
        .alert("新建分组", isPresented: Binding(
            get: { pendingGroupBookIDs != nil },
            set: { if !$0 { pendingGroupBookIDs = nil } }
        )) {
            TextField("分组名", text: $newGroupName)
            Button("创建") {
                if let group = groupStore.add(name: newGroupName), let ids = pendingGroupBookIDs {
                    bookStore.setGroup(group.id, for: ids)
                    if isSelecting { exitSelecting() }
                }
                newGroupName = ""
                pendingGroupBookIDs = nil
            }
            Button("取消", role: .cancel) {
                newGroupName = ""
                pendingGroupBookIDs = nil
            }
        } message: {
            Text("创建后把所选书籍放进这个分组")
        }
        .sheet(item: $coverBook) { target in
            ChangeCoverView(book: target)
        }
        .sheet(item: $editingBook) { target in
            EditBookInfoView(book: target)
        }
        .onAppear {
            CoverAutoFetcher.shared.attach(bookStore: bookStore, sourceStore: sourceStore)
            LocalMetaVerifier.shared.attach(bookStore: bookStore, sourceStore: sourceStore)
            CoverAutoFetcher.shared.trigger(.shelfAppear)
        }
        .sheet(item: $switchingBook) { target in
            SourceSwitchView(book: target) { prepared in
                let applied = bookStore.applySourceSwitch(prepared)
                showMessage("《\(applied.displayTitle)》已换源到「\(applied.originName ?? prepared.source.bookSourceName)」", false)
            }
        }
        .confirmationDialog("确认删除", isPresented: $showDeleteConfirm) {
            Button("删除 \(selection.count) 本书", role: .destructive) {
                bookStore.delete(ids: Array(selection))
                exitSelecting()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将永久删除选中的 \(selection.count) 本书（含本地文件），且不可恢复。")
        }
        .sheet(isPresented: $showExport) {
            if let url = exportURL {
                ShareSheet(items: [url])
            }
        }
        .overlay {
            if bookStore.books.isEmpty {
                emptyShelfGuide
            } else if visibleBooks.isEmpty {
                ContentUnavailableView(
                    "「\(filterTitle(currentFilter))」里没有书",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text(currentFilter == .updated ? "下拉书架检查网络书更新" : "长按书籍 › 分组，或多选后批量分组")
                )
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if let banner {
                Text(banner)
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .alert("提示", isPresented: $showMsg) {
            Button("好") { showMsg = false }
        } message: {
            Text(message ?? "")
                .foregroundStyle(messageIsError ? .red : .green)
        }
    }

    // MARK: - 行视图

    private func bookRow(_ book: Book) -> some View {
        HStack(spacing: 12) {
            if isSelecting {
                Image(systemName: selection.contains(book.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(book.id) ? Color.accentColor : Color.secondary)
                    .font(.title3)
            }
            BookCoverView(book: book)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(book.displayTitle)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if isAudioBook(book) {
                        Image(systemName: "headphones")
                            .font(.caption2)
                            .foregroundStyle(LGDesign.accent)
                            .accessibilityLabel("有声书")
                    }
                    if book.hasUpdate {
                        updateBadge(book.newChapterCount)
                    }
                }
                Text(book.author)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let progress = ShelfProgressText.progress(book) {
                    Text("读到 \(progress)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("未读")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let latest = book.latestChapterTitle, !latest.isEmpty {
                    Text("最新 \(latest)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let fraction = progressFraction(book) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .tint(LGDesign.accent)
                        .frame(maxWidth: 160)
                }
            }
            Spacer()
            LGTag(text: book.format.rawValue.uppercased())
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                toggle(book)
            } else {
                openReader(book)
            }
        }
        .contextMenu { bookContextMenu(book) }
    }

    /// 这本书是否来自有声书源（书架角标）
    private func isAudioBook(_ book: Book) -> Bool {
        guard let sid = book.sourceId, !sid.isEmpty else { return false }
        let key = BookSource.normalizedURL(sid)
        return sourceStore.sources.first {
            BookSource.normalizedURL($0.bookSourceUrl) == key && $0.bookSourceType == .audio
        } != nil
    }

    /// 阅读进度（0…1）；没有章节总数时不画进度条
    private func progressFraction(_ book: Book) -> Double? {
        guard let total = book.totalChapterCount, total > 0,
              book.lastReadAt != nil || book.lastChapterIndex > 0 else { return nil }
        return min(1, Double(book.lastChapterIndex + 1) / Double(total))
    }

    private func openReader(_ book: Book, download: Bool = false) {
        bookStore.markOpened(book.id)
        selectedBook = book
        openDownloadOnLoad = download
        showReader = true
    }

    // MARK: - 空书架引导（首次启动 / 清空书架）

    /// 没有书源：导入书源 / 制作书源 / 导入本地书；有书源没书：搜索 / 导入本地书
    private var emptyShelfGuide: some View {
        let noSources = sourceStore.sources.isEmpty
        return ContentUnavailableView {
            Label(noSources ? "先添加书源，或导入本地书" : "书架还是空的",
                  systemImage: noSources ? "books.vertical" : "books.vertical")
        } description: {
            Text(noSources
                 ? "书源决定能搜到哪些网络书；手头有 TXT / EPUB 等文件可直接导入"
                 : "按书源搜书加入书架，或导入手机里的 TXT / EPUB / PDF 等文件")
        } actions: {
            VStack(spacing: 10) {
                if noSources {
                    guideButton("导入书源", icon: "square.and.arrow.down.on.square", prominent: true) {
                        showSourceImport = true
                    }
                    guideButton("制作书源", icon: "wand.and.stars") { showSourceMaker = true }
                } else {
                    guideButton("搜索书籍", icon: "magnifyingglass", prominent: true) { showSearch = true }
                }
                guideButton("导入本地书", icon: "doc.badge.plus") { presentLocalImport() }
            }
            .frame(maxWidth: 260)
        }
    }

    @ViewBuilder
    private func guideButton(_ title: String, icon: String, prominent: Bool = false,
                             action: @escaping () -> Void) -> some View {
        if prominent {
            Button(action: action) {
                Label(title, systemImage: icon).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else {
            Button(action: action) {
                Label(title, systemImage: icon).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    private func presentLocalImport() {
        DocumentImporter.present(
            onPick: { url in handlePickedURL(url) },
            onCancel: { }
        )
    }

    // MARK: - 右上 ⋯ 菜单

    private var moreMenu: some View {
        Menu {
            // 本地导入已露在右上（⬇︎ 图标），这里不再重复
            Section("添加书籍") {
                Button {
                    showURLSheet = true
                } label: {
                    Label("URL 添加书籍", systemImage: "link")
                }
            }
            Section("布局") {
                Picker("布局", selection: Binding(
                    get: { shelfSettings.layout },
                    set: { shelfSettings.layout = $0; shelfSettings.save() }
                )) {
                    Label("列表", systemImage: "list.bullet").tag(BookshelfSettings.Layout.list)
                    Label("网格", systemImage: "square.grid.2x2").tag(BookshelfSettings.Layout.grid)
                }
                if shelfSettings.layout == .grid {
                    Picker("网格列数", selection: Binding(
                        get: { shelfSettings.gridColumns },
                        set: { shelfSettings.gridColumns = $0; shelfSettings.save() }
                    )) {
                        ForEach(BookshelfSettings.gridColumnOptions, id: \.self) { n in
                            Text("\(n) 列").tag(n)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            Section {
                Button {
                    enterSelecting()
                } label: {
                    Label("批量管理（分组 / 导出 / 删除）", systemImage: "checklist")
                }
                .disabled(bookStore.books.isEmpty)
                Button {
                    showGroupManager = true
                } label: {
                    Label("分组管理", systemImage: "folder")
                }
                Button {
                    Task { await refreshUpdates() }
                } label: {
                    Label("检查更新", systemImage: "arrow.clockwise")
                }
                .disabled(isCheckingUpdates || !bookStore.books.contains(where: { $0.supportsRuleReading }))
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多")
    }

    // MARK: - 列表 / 网格渲染

    private var listShelf: some View {
        List {
            Section {
                ForEach(visibleBooks) { book in
                    bookRow(book)
                }
                .onDelete { offsets in
                    let shown = visibleBooks
                    bookStore.delete(ids: offsets.compactMap { shown.indices.contains($0) ? shown[$0].id : nil })
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable { await refreshUpdates() }
    }

    private var gridShelf: some View {
        ScrollView {
            VStack(spacing: LGDesign.Spacing.md) {
                LazyVGrid(columns: gridColumns, spacing: LGDesign.Spacing.md) {
                    ForEach(visibleBooks) { book in
                        gridCell(book)
                    }
                }
            }
            .padding(LGDesign.Spacing.lg)
        }
        .refreshable { await refreshUpdates() }
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: LGDesign.Spacing.md), count: shelfSettings.gridColumns)
    }

    /// 网格封面尺寸：列数越多封面越小（保持 1:1.4 书籍比例）
    private func gridCoverSize(columns: Int) -> CGSize {
        let w: CGFloat = columns >= 5 ? 56 : columns == 4 ? 72 : columns == 3 ? 92 : 120
        return CGSize(width: w, height: w * 1.4)
    }

    private func gridCell(_ book: Book) -> some View {
        VStack(alignment: .center, spacing: 6) {
            if isSelecting {
                Image(systemName: selection.contains(book.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(book.id) ? Color.accentColor : Color.secondary)
                    .font(.title3)
            }
            BookCoverView(book: book, size: gridCoverSize(columns: shelfSettings.gridColumns))
                .overlay(alignment: .topTrailing) {
                    if book.hasUpdate {
                        updateBadge(book.newChapterCount)
                            .offset(x: 6, y: -6)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if isAudioBook(book) {
                        Image(systemName: "headphones")
                            .font(.caption2)
                            .padding(5)
                            .background(.regularMaterial, in: Circle())
                            .offset(x: 4, y: -4)
                            .accessibilityLabel("有声书")
                    }
                }
            Text(book.displayTitle)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary)
            Text(book.author)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let fraction = progressFraction(book) {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(LGDesign.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .lgCard(padding: LGDesign.Spacing.sm,
                radius: LGDesign.Radius.card,
                highlighted: isSelecting && selection.contains(book.id))
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                toggle(book)
            } else {
                openReader(book)
            }
        }
        .contextMenu { bookContextMenu(book) }
    }

    /// 长按菜单：书籍详情 / 换源(/切回) / 缓存 / 导出 TXT / 移出书架
    @ViewBuilder
    private func bookContextMenu(_ book: Book) -> some View {
        if !isSelecting {
            Button {
                detailBook = book
                showDetail = true
            } label: {
                Label("书籍详情", systemImage: "info.circle")
            }
            Button {
                coverBook = book
            } label: {
                Label("换封面", systemImage: "photo")
            }
            if book.isLocalFile {
                Button {
                    editingBook = book
                } label: {
                    Label("编辑书籍信息", systemImage: "pencil")
                }
            }
            if book.supportsRuleReading {
                Button {
                    switchingBook = book
                } label: {
                    Label("换源", systemImage: "arrow.triangle.2.circlepath")
                }
                if let rec = book.sourceSwitch, rec.sourceId?.isEmpty == false {
                    Button {
                        if let reverted = bookStore.revertSourceSwitch(book) {
                            showMessage("《\(reverted.displayTitle)》已切回「\(reverted.originName ?? "原书源")」", false)
                        }
                    } label: {
                        Label("切回原书源「\(rec.originName ?? "上一个书源")」", systemImage: "arrow.uturn.backward")
                    }
                }
                Button {
                    openReader(book, download: true)
                } label: {
                    Label("缓存 / 下载", systemImage: "arrow.down.circle")
                }
            }
            if bookStore.fileURL(for: book) != nil && book.format.isTextExportable {
                Button {
                    exportSingle(book)
                } label: {
                    Label("导出 TXT", systemImage: "square.and.arrow.up")
                }
            }
            groupAssignMenu(ids: [book.id], current: book.groupId) {
                Label(groupStore.group(id: book.groupId).map { "分组：\($0.name)" } ?? "移到分组", systemImage: "folder")
            }
            Divider()
            Button(role: .destructive) {
                removingBook = book
            } label: {
                Label("移出书架", systemImage: "trash")
            }
        }
    }

    // MARK: - 选择逻辑

    private func toggle(_ book: Book) {
        let id = book.id
        if selection.contains(id) { selection.remove(id) }
        else { selection.insert(id) }
    }

    private func toggleSelectAll() {
        let ids = Set(visibleBooks.map { $0.id })
        if !ids.isEmpty && selection == ids {
            selection = []
        } else {
            selection = ids
        }
    }

    private func exitSelecting() {
        isSelecting = false
        selection = []
    }

    private func enterSelecting() {
        guard !bookStore.books.isEmpty else {
            showMessage("书架是空的", false)
            return
        }
        selection = []
        isSelecting = true
    }

    /// 多选底部条「导出」：未在选择态→进入选择态；已在选择态→执行导出
    private func tapExport() {
        if isSelecting {
            exportSelected()
        } else {
            guard !bookStore.books.isEmpty else {
                showMessage("书架是空的", false)
                return
            }
            selection = []
            isSelecting = true
        }
    }

    /// 多选底部条「删除」：未在选择态→进入选择态；已在选择态→执行删除
    private func tapDelete() {
        if isSelecting {
            guard !selection.isEmpty else {
                showMessage("请先选择要删除的书籍", true)
                return
            }
            showDeleteConfirm = true
        } else {
            guard !bookStore.books.isEmpty else {
                showMessage("书架是空的", false)
                return
            }
            selection = []
            isSelecting = true
        }
    }

    // MARK: - 导出 TXT

    /// 把勾选的本地书籍（含 txt / epub / pdf / docx / mobi / azw3）合并导出为 TXT。
    /// 规则阅读书籍（无本地文件）与 .doc 无法导出，会被跳过。
    private func exportSelected() {
        let selected = bookStore.books.filter { selection.contains($0.id) }
        let localItems = selected.compactMap { book -> (Book, URL)? in
            if !book.format.isTextExportable { return nil }
            if let url = bookStore.fileURL(for: book) { return (book, url) }
            return nil
        }
        guard !localItems.isEmpty else {
            showMessage("所选书籍没有可导出的本地文件（规则书或无本地实体）", true)
            return
        }
        Task {
            do {
                let text = try await BookExporter.exportMultiple(localItems)
                let fileName = localItems.count == 1
                    ? (localItems.first?.0.title ?? "book")
                    : "书架导出\(localItems.count)本"
                let tmp = BookExporter.writeTxtFile(named: fileName, text: text)
                await MainActor.run {
                    exportURL = tmp
                    showExport = true
                }
            } catch {
                await MainActor.run { showMessage("导出失败：\(error.localizedDescription)", true) }
            }
        }
    }

    /// 单本导出（长按菜单）
    private func exportSingle(_ book: Book) {
        guard let url = bookStore.fileURL(for: book) else {
            showMessage("该书没有本地文件，无法导出", true)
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
                await MainActor.run { showMessage("导出失败：\(error.localizedDescription)", true) }
            }
        }
    }

    // MARK: - 导入

    private func showMessage(_ msg: String, _ isError: Bool) {
        message = msg
        messageIsError = isError
        showMsg = true
    }

    /// asCopy 模式给出的 URL 指向系统拷贝到本地临时目录的文件，可直接读
    private func handlePickedURL(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "cbz" || ext == "zip" {
            // 漫画包可能几百 MB：不整文件读进内存，直接拷贝 + 按需读条目
            Task {
                let isComic = await Task.detached { BookStore.shouldImportAsComic(url) }.value
                if isComic {
                    do {
                        let book = try await bookStore.importComicArchive(at: url)
                        showMessage("已导入漫画：《\(book.title)》（\(book.totalChapterCount ?? 1) 话）", false)
                        CoverAutoFetcher.shared.trigger(.imported)
                    } catch {
                        showMessage("漫画导入失败：\(error.localizedDescription)", true)
                    }
                } else {
                    readAndImport(url)
                }
            }
            return
        }
        readAndImport(url)
    }

    private func readAndImport(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            handlePickedData(
                data,
                name: url.deletingPathExtension().lastPathComponent,
                ext: url.pathExtension.lowercased(),
                originalFileName: url.lastPathComponent
            )
        } catch {
            showMessage("读取文件失败：\(error.localizedDescription)", true)
        }
    }

    /// 数据已读取，这里只做异步骤落盘与入清单
    private func handlePickedData(_ data: Data, name: String, ext: String, originalFileName: String? = nil) {
        Task {
            do {
                let book = try await bookStore.importBook(
                    data: data, suggestedName: name, ext: ext, originalFileName: originalFileName
                )
                showMessage("已导入：《\(book.title)》", false)
                CoverAutoFetcher.shared.trigger(.imported)
            } catch {
                showMessage(error.localizedDescription, true)
            }
        }
    }
}

// MARK: - 分组 / 筛选 chips / 检查更新（界面重设计 Phase 3B）

extension BookshelfView {
    /// 当前筛选（分组被删后自动回到「全部」）
    fileprivate var currentFilter: ShelfFilter {
        let f = ShelfFilter(storageKey: filterKey)
        if case .group(let id) = f, groupStore.group(id: id) == nil { return .all }
        return f
    }

    fileprivate var visibleBooks: [Book] {
        let f = currentFilter
        return f == .all ? bookStore.books : bookStore.books.filter { f.matches($0) }
    }

    fileprivate func filterTitle(_ f: ShelfFilter) -> String {
        if case .group(let id) = f { return groupStore.group(id: id)?.name ?? "分组" }
        return f.title
    }

    fileprivate func count(_ f: ShelfFilter) -> Int {
        f == .all ? bookStore.books.count : bookStore.books.reduce(0) { $0 + (f.matches($1) ? 1 : 0) }
    }

    /// 顶部 chips：全部 · 各分组 · 未分组 ｜ 在读 · 未读 · 有更新 · 本地（数量为 0 的智能筛选不显示，当前选中的除外）
    fileprivate var filterChips: some View {
        let groupFilters: [ShelfFilter] = groupStore.groups.map { .group($0.id) }
        let ungrouped: [ShelfFilter] = groupStore.groups.isEmpty ? [] : [.ungrouped]
        let smart = ShelfFilter.smart.filter { count($0) > 0 || $0 == currentFilter }
        let all: [ShelfFilter] = [.all] + groupFilters + ungrouped + smart
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(all, id: \.self) { f in
                        chip(f).id(f.storageKey)
                    }
                    Button {
                        showGroupManager = true
                    } label: {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.subheadline)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("分组管理")
                }
                .padding(.horizontal, LGDesign.Spacing.lg)
                .padding(.vertical, 6)
            }
            .onAppear { proxy.scrollTo(currentFilter.storageKey, anchor: .center) }
        }
        // build 35：背景只铺 chips 自身。ShapeStyle 版 .background 默认 ignoresSafeAreaEdges: .all，
        // chips 行贴着顶部安全区（导航栏）时，96% 不透明的页面底色会一路向上铺满导航栏区域，
        // 在 iOS 26+（导航栏透明 / Liquid Glass，大标题绘制在内容层之下）把「书架（N）」大标题盖成近乎透明。
        .background(LGDesign.pageBackground.opacity(0.96), ignoresSafeAreaEdges: [])
    }

    fileprivate func chip(_ f: ShelfFilter) -> some View {
        let selected = f == currentFilter
        let n = count(f)
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) { filterKey = f.storageKey }
        } label: {
            HStack(spacing: 4) {
                if f == .updated { Image(systemName: "sparkles").font(.caption2) }
                Text(filterTitle(f))
                Text("\(n)").foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(selected ? AnyShapeStyle(LGDesign.accent) : AnyShapeStyle(Color.secondary.opacity(0.12)))
            )
            .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if case .group(let id) = f {
                Button {
                    showGroupManager = true
                } label: {
                    Label("管理分组", systemImage: "folder")
                }
                Button {
                    selection = Set(bookStore.books.filter { $0.groupId == id }.map(\.id))
                    filterKey = f.storageKey
                    isSelecting = true
                } label: {
                    Label("多选本组书籍", systemImage: "checklist")
                }
            }
        }
    }

    fileprivate func updateBadge(_ n: Int) -> some View {
        Text(n > 99 ? "99+" : "+\(n)")
            .font(.caption2.weight(.bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.red))
            .accessibilityLabel("\(n) 章更新")
    }

    /// 「移到分组」菜单：未分组 / 各分组 / 新建分组…
    fileprivate func groupAssignMenu<L: View>(ids: [String], current: String? = nil,
                                               @ViewBuilder label: () -> L) -> some View {
        Menu {
            Button {
                bookStore.setGroup(nil, for: ids)
                if isSelecting { exitSelecting() }
            } label: {
                if current == nil && ids.count == 1 {
                    Label("未分组", systemImage: "checkmark")
                } else {
                    Text("未分组")
                }
            }
            ForEach(groupStore.groups) { g in
                Button {
                    bookStore.setGroup(g.id, for: ids)
                    if isSelecting { exitSelecting() }
                } label: {
                    if current == g.id && ids.count == 1 {
                        Label(g.name, systemImage: "checkmark")
                    } else {
                        Text(g.name)
                    }
                }
            }
            Divider()
            Button {
                newGroupName = ""
                pendingGroupBookIDs = ids
            } label: {
                Label("新建分组…", systemImage: "folder.badge.plus")
            }
        } label: {
            label()
        }
    }

    /// 下拉刷新：检查网络书最新章节（并发受限），结果用底部横幅提示
    fileprivate func refreshUpdates() async {
        // 下拉刷新顺便补缺失封面（后台进行，不阻塞检查更新）
        CoverAutoFetcher.shared.trigger(.pullToRefresh)
        guard !isCheckingUpdates else { return }
        let targets = visibleBooks.filter { $0.supportsRuleReading }
        guard !targets.isEmpty else {
            showBanner("当前列表没有网络书可检查")
            return
        }
        isCheckingUpdates = true
        let summary = await ShelfUpdateChecker.check(books: targets, sources: sourceStore.sources,
                                                    bookStore: bookStore)
        isCheckingUpdates = false
        showBanner(summary.message)
    }

    fileprivate func showBanner(_ text: String) {
        withAnimation { banner = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if banner == text { withAnimation { banner = nil } }
        }
    }
}
