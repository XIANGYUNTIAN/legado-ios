import SwiftUI

struct ContentView: View {
    @StateObject private var webViewPresenter = WebViewPresenter.shared

    var body: some View {
        TabView {
            NavigationStack {
                BookshelfView()
            }
            .lgFrostedTabBar()
            .tabItem {
                Label("书架", systemImage: "books.vertical.fill")
            }

            NavigationStack {
                DiscoverView()
            }
            .lgFrostedTabBar()
            .tabItem {
                Label("发现", systemImage: "safari.fill")
            }

            NavigationStack {
                SubscriptionSourceListView()
            }
            .lgFrostedTabBar()
            .tabItem {
                Label("订阅", systemImage: "dot.radiowaves.left.and.right")
            }

            NavigationStack {
                MyView()
            }
            .lgFrostedTabBar()
            .tabItem {
                Label("我的", systemImage: "person.crop.circle.fill")
            }
        }
        // startBrowserAwait 的 WebView 载体（起点 Cookie 验证等场景）
        .sheet(item: $webViewPresenter.request) { request in
            WebViewSheet(request: request)
        }
        .onAppear {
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
            .environmentObject(BookStore())
    }
}
