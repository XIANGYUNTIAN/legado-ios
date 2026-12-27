import SwiftUI

struct ContentView: View {
    @StateObject private var webViewPresenter = WebViewPresenter.shared
    /// 全局听书会话：迷你听书条点按后在顶层重新打开阅读页
    @ObservedObject private var listening = ListeningSession.shared
    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionSourceStore
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var settings: ReaderSettings
    @EnvironmentObject private var shelfSettings: BookshelfSettings
    /// 「用其他应用打开 / 共享到 阅读」导入结果提示
    @State private var openInMessage: String?
    /// legado:// / yuedu:// 导入链接：先确认再导入（网页也能唤起 scheme，不能静默导入）
    @State private var pendingLink: ExternalImportLink?
    /// 用其他应用打开的本应用备份文件：确认后合并恢复
    @State private var pendingBackup: BackupService.Parsed?

    var body: some View {
        TabView {
            NavigationStack {
                BookshelfView()
            }
            .listeningMiniBarInset()
            .lgFrostedTabBar()
            .tabItem {
                Label("书架", systemImage: "books.vertical.fill")
            }

            NavigationStack {
                DiscoverView()
            }
            .listeningMiniBarInset()
            .lgFrostedTabBar()
            .tabItem {
                Label("发现", systemImage: "safari.fill")
            }

            NavigationStack {
                SubscriptionSourceListView()
            }
            .listeningMiniBarInset()
            .lgFrostedTabBar()
            .tabItem {
                Label("订阅", systemImage: "dot.radiowaves.left.and.right")
            }

            NavigationStack {
                MyView()
            }
            .listeningMiniBarInset()
            .lgFrostedTabBar()
            .tabItem {
                Label("我的", systemImage: "person.crop.circle.fill")
            }
        }
        // startBrowserAwait 的 WebView 载体（起点 Cookie 验证等场景）
        .sheet(item: $webViewPresenter.request) { request in
            WebViewSheet(request: request)
        }
        // 点迷你听书条：全屏重新打开正在听的书，阅读页加载时定位到朗读处
        .fullScreenCover(item: $listening.reopenBook) { book in
            BookReaderView(book: book)
                .environmentObject(sourceStore)
                .environmentObject(subscriptionStore)
                .environmentObject(bookStore)
                .environmentObject(settings)
                .environmentObject(shelfSettings)
        }
        // 文件 App / 其他应用「共享 → 阅读」：系统把文件拷到 Documents/Inbox 后回调这里
        .onOpenURL { url in
            if url.isFileURL {
                Task { await importOpenedFile(url) }
            } else if ExternalImportLinkParser.isImportScheme(url) {
                handleImportLink(url)
            }
        }
        .alert("导入\(pendingLink?.kind.title ?? "")", isPresented: Binding(
            get: { pendingLink != nil },
            set: { if !$0 { pendingLink = nil } }
        )) {
            Button("导入") {
                if let link = pendingLink {
                    pendingLink = nil
                    Task { await runImportLink(link) }
                }
            }
            Button("取消", role: .cancel) { pendingLink = nil }
        } message: {
            Text("来源：\(pendingLink?.payload.displaySource ?? "")\n同地址的已有项会被更新。")
        }
        .alert("恢复备份", isPresented: Binding(
            get: { pendingBackup != nil },
            set: { if !$0 { pendingBackup = nil } }
        )) {
            Button("合并恢复全部") {
                if let parsed = pendingBackup {
                    pendingBackup = nil
                    Task {
                        openInMessage = await BackupService.restore(
                            parsed, sections: Set(parsed.availableSections), bookStore: bookStore,
                            sourceStore: sourceStore, subscriptionStore: subscriptionStore)
                    }
                }
            }
            Button("取消", role: .cancel) { pendingBackup = nil }
        } message: {
            Text("\(pendingBackup?.summary ?? "")\n合并恢复，不会删除本机已有内容。要选择部分内容请到「我的 › 备份与恢复 › 从文件恢复」。")
        }
        .alert("导入", isPresented: Binding(get: { openInMessage != nil },
                                          set: { if !$0 { openInMessage = nil } })) {
            Button("好") { openInMessage = nil }
        } message: {
            Text(openInMessage ?? "")
        }
        .onAppear {
            // 书被移出书架 / 换源时停止后台朗读
            ListeningSession.shared.bind(bookStore: bookStore)
            AudioSession.shared.bind(bookStore: bookStore)
            // 桥的 WebView 呈现入口：JS 调 startBrowserAwait 时弹出 sheet
            JsJavaBridge.webViewPresenter = { url, title in
                WebViewPresenter.shared.present(url: url, title: title)
            }
            // 章节磁盘缓存：后台清理书架上已没有的书留下的目录，并按容量上限 LRU 清理（每次启动一次）
            if !Self.didRunCacheMaintenance {
                Self.didRunCacheMaintenance = true
                ChapterCache.shared.scheduleLaunchMaintenance(books: bookStore.books)
            }
        }
    }

    /// 启动维护只跑一次（onAppear 可能多次触发）
    @MainActor private static var didRunCacheMaintenance = false
}

extension ContentView {
    @MainActor
    fileprivate func handleImportLink(_ url: URL) {
        do {
            pendingLink = try ExternalImportLinkParser.parse(url)
        } catch {
            openInMessage = "无法导入：\(error.localizedDescription)"
        }
    }

    @MainActor
    fileprivate func runImportLink(_ link: ExternalImportLink) async {
        do {
            openInMessage = try await ExternalImportRouter.run(link, sourceStore: sourceStore,
                                                               subscriptionStore: subscriptionStore)
        } catch {
            openInMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    fileprivate func importOpenedFile(_ url: URL) async {
        let inInbox = url.path.contains("/Documents/Inbox/")
        // txt / json：先看内容是书、规则 JSON 还是备份
        let head = await Task.detached { ExternalImportIO.readHead(url) }.value
        switch ExternalFileRoute.classify(ext: url.pathExtension, head: head) {
        case .rules(let kind):
            do {
                openInMessage = try await ExternalImportRouter.importRules(
                    text: head ?? "", kind: kind, sourceStore: sourceStore, subscriptionStore: subscriptionStore)
            } catch {
                openInMessage = "导入失败：\(error.localizedDescription)"
            }
            if inInbox { try? FileManager.default.removeItem(at: url) }
            return
        case .backup:
            do {
                pendingBackup = try BackupService.parse(Data((head ?? "").utf8))
            } catch {
                openInMessage = "无法读取备份：\(error.localizedDescription)"
            }
            if inInbox { try? FileManager.default.removeItem(at: url) }
            return
        case .unknownJSON:
            openInMessage = "无法识别的 JSON：不是书源、订阅源、替换规则或备份文件"
            if inInbox { try? FileManager.default.removeItem(at: url) }
            return
        case .comicArchive, .book:
            break
        }
        let isComic = await Task.detached { BookStore.shouldImportAsComic(url) }.value
        do {
            if isComic {
                let book = try await bookStore.importComicArchive(at: url, removeSource: inInbox)
                openInMessage = "已导入漫画：《\(book.title)》（\(book.totalChapterCount ?? 1) 话），在书架查看"
            } else {
                let secured = url.startAccessingSecurityScopedResource()
                defer { if secured { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                let book = try await bookStore.importBook(data: data,
                                                          suggestedName: url.deletingPathExtension().lastPathComponent,
                                                          ext: url.pathExtension.lowercased(),
                                                          originalFileName: url.lastPathComponent)
                if inInbox { try? FileManager.default.removeItem(at: url) }
                openInMessage = "已导入：《\(book.title)》"
            }
        } catch {
            openInMessage = "导入失败：\(error.localizedDescription)"
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(BookSourceStore())
            .environmentObject(SubscriptionSourceStore())
            .environmentObject(BookStore())
            .environmentObject(ReaderSettings.shared)
            .environmentObject(BookshelfSettings.shared)
    }
}
