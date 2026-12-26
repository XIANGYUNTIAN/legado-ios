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
        .onAppear {
            // 书被移出书架 / 换源时停止后台朗读
            ListeningSession.shared.bind(bookStore: bookStore)
            // 桥的 WebView 呈现入口：JS 调 startBrowserAwait 时弹出 sheet
            JsJavaBridge.webViewPresenter = { url, title in
                WebViewPresenter.shared.present(url: url, title: title)
            }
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
