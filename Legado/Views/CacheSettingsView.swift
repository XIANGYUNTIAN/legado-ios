import SwiftUI

/// 我的 › 缓存管理：章节正文磁盘缓存的占用、上限与清空。
struct CacheSettingsView: View {
    @AppStorage(ChapterCachePolicy.capKey) private var capMB = ChapterCachePolicy.defaultCapMB
    @State private var usage: Int64?
    @State private var working = false
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section {
                LabeledContent("章节缓存") {
                    if let usage {
                        Text(ByteCountFormatter.string(fromByteCount: usage, countStyle: .file))
                    } else {
                        ProgressView()
                    }
                }
                Picker("容量上限", selection: $capMB) {
                    ForEach(ChapterCachePolicy.capOptionsMB, id: \.self) { mb in
                        Text(ChapterCachePolicy.label(megabytes: mb)).tag(mb)
                    }
                }
                Button("清空章节缓存", role: .destructive) { confirmClear = true }
                    .disabled(working || usage == 0)
            } footer: {
                Text("网络书读过 / 下载过的章节正文保存在本机，再次打开无需联网。超过上限时自动删除最久没读的章节；书移出书架时一并清除该书的缓存。系统空间不足时 iOS 也可能自动清理。")
            }
        }
        .navigationTitle("缓存管理")
        .task { await refresh() }
        .onChange(of: capMB) { _, _ in
            Task {
                working = true
                await Task.detached(priority: .utility) { ChapterCache.shared.trimToCap() }.value
                await refresh()
                working = false
            }
        }
        .confirmationDialog("清空全部章节缓存？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                Task {
                    working = true
                    await Task.detached(priority: .utility) { ChapterCache.shared.clearAll() }.value
                    await refresh()
                    working = false
                }
            }
        } message: {
            Text("已下载的章节需要重新联网获取。")
        }
    }

    private func refresh() async {
        usage = await Task.detached(priority: .utility) { ChapterCache.shared.totalBytes() }.value
    }
}
