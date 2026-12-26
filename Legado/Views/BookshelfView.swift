import SwiftUI
import Foundation
import UniformTypeIdentifiers

struct BookshelfView: View {
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var shelfSettings: BookshelfSettings

    // 阅读器呈现
    @State private var selectedBook: Book? = nil
    @State private var showReader = false

    // 搜索 / URL 添加
    @State private var showURLSheet = false
    @State private var showSearch = false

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
                            Text(selection.count == bookStore.books.count ? "取消全选" : "全选")
                        }
                    } else {
                        // 书架右上只留 🔍 + ⋯（参考小浣熊）；低频动作全部收进 ⋯
                        Button {
                            showSearch = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .accessibilityLabel("搜索书籍")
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
        .sheet(isPresented: $showSearch) {
            BookSearchView()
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
                ContentUnavailableView(
                    "书架还是空的",
                    systemImage: "books.vertical",
                    description: Text("右上角 🔍 按书源搜书；⋯ 里可本地导入 / URL 添加书籍")
                )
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
                Text(book.displayTitle)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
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

    /// 阅读进度（0…1）；没有章节总数时不画进度条
    private func progressFraction(_ book: Book) -> Double? {
        guard let total = book.totalChapterCount, total > 0,
              book.lastReadAt != nil || book.lastChapterIndex > 0 else { return nil }
        return min(1, Double(book.lastChapterIndex + 1) / Double(total))
    }

    private func openReader(_ book: Book, download: Bool = false) {
        selectedBook = book
        openDownloadOnLoad = download
        showReader = true
    }

    // MARK: - 右上 ⋯ 菜单

    private var moreMenu: some View {
        Menu {
            Section("添加书籍") {
                Button {
                    DocumentImporter.present(
                        onPick: { url in handlePickedURL(url) },
                        onCancel: { }
                    )
                } label: {
                    Label("本地导入（TXT/EPUB/PDF/DOCX/MOBI/AZW3/CBZ）", systemImage: "square.and.arrow.down.on.square")
                }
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
                    Label("批量管理（导出 / 删除）", systemImage: "checklist")
                }
                .disabled(bookStore.books.isEmpty)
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
                ForEach(bookStore.books) { book in
                    bookRow(book)
                }
                .onDelete { offsets in
                    bookStore.delete(at: offsets)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private var gridShelf: some View {
        ScrollView {
            VStack(spacing: LGDesign.Spacing.md) {
                LazyVGrid(columns: gridColumns, spacing: LGDesign.Spacing.md) {
                    ForEach(bookStore.books) { book in
                        gridCell(book)
                    }
                }
            }
            .padding(LGDesign.Spacing.lg)
        }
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
        if selection.count == bookStore.books.count {
            selection = []
        } else {
            selection = Set(bookStore.books.map { $0.id })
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
                ext: url.pathExtension.lowercased()
            )
        } catch {
            showMessage("读取文件失败：\(error.localizedDescription)", true)
        }
    }

    /// 数据已读取，这里只做异步骤落盘与入清单
    private func handlePickedData(_ data: Data, name: String, ext: String) {
        Task {
            do {
                let book = try await bookStore.importBook(
                    data: data, suggestedName: name, ext: ext
                )
                showMessage("已导入：《\(book.title)》", false)
            } catch {
                showMessage(error.localizedDescription, true)
            }
        }
    }
}
