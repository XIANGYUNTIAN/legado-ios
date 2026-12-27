import SwiftUI
import PhotosUI
import UIKit

/// 换封面：在已启用书源里按书名搜索（4 路并发、单源 8 秒），列出候选封面，点一下即用；
/// 也可从相册选、或恢复自动封面。参考 legado-E ChangeCoverDialog。
struct ChangeCoverView: View {
    let book: Book
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var sourceStore: BookSourceStore
    @Environment(\.dismiss) private var dismiss

    @State private var ranked: [CoverMatcher.Ranked] = []
    @State private var extras: [CoverMatcher.Ranked] = []
    @State private var completed = 0
    @State private var total = 0
    @State private var finished = false
    @State private var applying: String?
    @State private var errorText: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var scanTask: Task<Void, Never>?

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 12)]

    private var all: [CoverMatcher.Ranked] { extras + ranked }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        BookCoverView(book: book, size: CGSize(width: 72, height: 100))
                        VStack(alignment: .leading, spacing: 6) {
                            Text(book.displayTitle).font(.headline).lineLimit(2)
                            Text(book.author).font(.subheadline).foregroundStyle(.secondary)
                            if total > 0 && !finished {
                                ProgressView(value: Double(completed), total: Double(max(total, 1)))
                                Text("正在搜索书源 \(completed)/\(total)").font(.caption).foregroundStyle(.secondary)
                            } else if finished {
                                Text(all.isEmpty ? "没有找到封面" : "共 \(all.count) 个封面 · 已搜 \(total) 个书源")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 12) {
                        PhotosPicker(selection: $photoItem, matching: .images) {
                            Label("从相册选择", systemImage: "photo.on.rectangle")
                        }
                        .buttonStyle(.bordered)
                        Button {
                            resetToAuto()
                        } label: {
                            Label("恢复自动", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundStyle(.red)
                    }
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(all, id: \.candidate.coverUrl) { r in
                            Button { apply(r) } label: { cell(r) }
                                .buttonStyle(.plain)
                                .disabled(applying != nil)
                        }
                    }
                    if finished && all.isEmpty {
                        ContentUnavailableView("没有找到封面", systemImage: "photo",
                                               description: Text("已启用书源里没有同名书的封面。可从相册选择，或在「我的 › 封面设置」配置封面规则。"))
                    }
                }
                .padding()
            }
            .navigationTitle("换封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("重新搜索") { startScan() }.disabled(!finished)
                }
            }
            .task { startScan() }
            .onDisappear { scanTask?.cancel() }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task { await applyPhoto(item) }
            }
        }
    }

    private func cell(_ r: CoverMatcher.Ranked) -> some View {
        VStack(spacing: 4) {
            RemoteCoverThumb(url: r.candidate.coverUrl, headers: r.candidate.headers)
                .frame(width: 96, height: 134)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay {
                    if applying == r.candidate.coverUrl { ProgressView() }
                }
                .overlay(alignment: .topTrailing) {
                    if CoverMatcher.isDecisive(r.grade) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                            .background(Circle().fill(.background))
                            .offset(x: 4, y: -4)
                    }
                }
            Text(r.candidate.sourceName).font(.caption2).lineLimit(1)
            Text(r.grade.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func startScan() {
        scanTask?.cancel()
        ranked = []; extras = []; completed = 0; total = 0; finished = false; errorText = nil
        let target = book
        let sources = sourceStore.sources
        scanTask = Task {
            let q = CoverSearch.query(for: target)
            async let rule = CoverSearch.searchByCoverRule(name: q.name, author: q.author)
            async let douban = CoverSearch.searchDouban(name: q.name)
            _ = await CoverSearch.scan(
                book: target, sources: sources,
                onProgress: { list, done, count in
                    ranked = list; completed = done; total = count
                },
                stop: { Task.isCancelled })
            var more: [CoverMatcher.Ranked] = []
            if let u = await rule {
                more.append(.init(candidate: .init(sourceName: "封面规则", sourceOrder: -2, name: q.name, author: q.author, coverUrl: u),
                                  grade: .exactName))
            }
            if let u = await douban {
                more.append(.init(candidate: .init(sourceName: "豆瓣", sourceOrder: 9999, name: q.name, author: "", coverUrl: u,
                                                   headers: ["Referer": "https://book.douban.com/"]),
                                  grade: .exactName))
            }
            if Task.isCancelled { return }
            let seen = Set(ranked.map { $0.candidate.coverUrl })
            extras = more.filter { !seen.contains($0.candidate.coverUrl) }
            finished = true
        }
    }

    private func apply(_ r: CoverMatcher.Ranked) {
        applying = r.candidate.coverUrl
        errorText = nil
        Task {
            let img = await CoverImageCache.shared.image(for: r.candidate.coverUrl, headers: r.candidate.headers)
            applying = nil
            guard let img else {
                errorText = "这张封面下载失败，换一张试试"
                return
            }
            CoverService.shared.setCover(img, for: book.id)
            bookStore.setCoverResult(bookID: book.id, remoteURL: r.candidate.coverUrl, origin: "manual")
            dismiss()
        }
    }

    private func applyPhoto(_ item: PhotosPickerItem) async {
        guard let data = try? await item.loadTransferable(type: Data.self),
              let img = CoverImageCache.decode(data) else {
            errorText = "读取照片失败"
            return
        }
        CoverService.shared.setCover(img, for: book.id)
        bookStore.setCoverResult(bookID: book.id, remoteURL: nil, origin: "photo")
        dismiss()
    }

    private func resetToAuto() {
        CoverService.shared.removeCover(for: book.id)
        bookStore.resetCover(bookID: book.id)
        CoverAutoFetcher.shared.trigger(.imported)
        dismiss()
    }
}

/// 远程封面缩略图：走 CoverImageCache（带请求头、校验、磁盘 LRU），不用 AsyncImage
struct RemoteCoverThumb: View {
    let url: String
    var headers: [String: String] = [:]
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color(.secondarySystemFill))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .task(id: url) {
            image = await CoverImageCache.shared.image(for: url, headers: headers)
            failed = image == nil
        }
    }
}

/// 我的 › 封面设置
struct CoverSettingsView: View {
    @AppStorage(CoverSettings.autoFetchKey) private var autoFetch = true
    @AppStorage(CoverSettings.wifiOnlyKey) private var wifiOnly = false
    @AppStorage(CoverSettings.ruleEnabledKey) private var ruleEnabled = false
    @AppStorage(CoverSettings.ruleSearchUrlKey) private var ruleSearchUrl = ""
    @AppStorage(CoverSettings.ruleCoverRuleKey) private var ruleCoverRule = ""
    @State private var usage: Int64 = 0

    var body: some View {
        Form {
            Section {
                Toggle("自动获取封面", isOn: $autoFetch)
                Toggle("仅 Wi‑Fi", isOn: $wifiOnly).disabled(!autoFetch)
            } footer: {
                Text("书架上没有封面、或封面加载失败的书，会在后台按书名到已启用书源里找封面（书名作者一致优先）。本地 EPUB / 漫画包优先用书里自带的封面。失败的书 3 天后再试；手动换过的封面不会被覆盖。")
            }
            Section {
                Toggle("启用封面规则", isOn: $ruleEnabled)
                TextField("搜索地址，如 https://x.com/search?q={{key}}", text: $ruleSearchUrl, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
                TextField("封面规则，如 class.book-img@img@src", text: $ruleCoverRule, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.footnote.monospaced())
            } header: {
                Text("封面规则（legado）")
            } footer: {
                Text("与 legado「封面规则」相同：用搜索地址（{{key}} 为书名、{{author}} 为作者，支持 legado 地址语法）请求页面，再用封面规则从结果页取第一个封面地址。启用后优先于书源搜索。")
            }
            Section {
                LabeledContent("封面缓存", value: ByteCountFormatter.string(fromByteCount: usage, countStyle: .file))
                Button("清空封面缓存", role: .destructive) {
                    CoverImageCache.shared.clear()
                    usage = 0
                }
            } footer: {
                Text("网络封面缓存上限 \(ByteCountFormatter.string(fromByteCount: CoverImageCache.diskLimitBytes, countStyle: .file))，超出自动清理最久未用的。书架上已选定的封面单独保存，不受影响。")
            }
        }
        .navigationTitle("封面设置")
        .task { usage = await CoverImageCache.shared.diskUsage() }
    }
}
