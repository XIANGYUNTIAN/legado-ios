import SwiftUI
import UIKit

/// 「订阅」标签页：已启用订阅源的宫格（点进去看内容），顶部分组筛选；
/// 管理（导入 / 导出 / 启停 / 删除）移到右上 ⋯ › 订阅源管理。对齐 legado 的 RSS 页布局。
struct SubscriptionHomeView: View {
    @EnvironmentObject private var store: SubscriptionSourceStore
    @AppStorage("legado.rssHome.group") private var selectedGroup: String = ""
    @State private var showImport = false
    @State private var showScan = false
    @State private var showManage = false
    @State private var query = ""

    private let columns = [GridItem(.adaptive(minimum: 76, maximum: 110), spacing: 12)]

    private var enabledSources: [SubscriptionSource] {
        store.sources.filter { $0.enabled }
    }

    private var groups: [String] {
        SourceGroupLogic.allGroups(enabledSources.map { $0.sourceGroup })
    }

    private var visibleSources: [SubscriptionSource] {
        enabledSources.filter { s in
            (selectedGroup.isEmpty || !groups.contains(selectedGroup)
                || SourceGroupLogic.contains(s.sourceGroup, group: selectedGroup))
            && SourceGroupLogic.matches(query: query, fields: [s.sourceName, s.sourceUrl, s.sourceGroup])
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if groups.count > 1 {
                    groupChips
                }
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(visibleSources) { source in
                        NavigationLink {
                            SubscriptionArticleListView(source: source)
                        } label: {
                            SubscriptionSourceTile(source: source)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                store.toggle(source)
                            } label: {
                                Label("停用此订阅源", systemImage: "pause.circle")
                            }
                            if let url = URLSanitizer.sanitize(source.sourceUrl) {
                                Button {
                                    UIPasteboard.general.string = url.absoluteString
                                } label: {
                                    Label("复制地址", systemImage: "doc.on.doc")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
            .padding(.vertical, 8)
        }
        .searchable(text: $query, prompt: "搜索订阅源")
        .navigationTitle("订阅")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        showManage = true
                    } label: {
                        Label("订阅源管理", systemImage: "list.bullet.rectangle")
                    }
                    Button {
                        showImport = true
                    } label: {
                        Label("粘贴 / 网址导入", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        showScan = true
                    } label: {
                        Label("扫码导入", systemImage: "qrcode.viewfinder")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .navigationDestination(isPresented: $showManage) {
            SubscriptionSourceManageView()
        }
        .sheet(isPresented: $showImport) {
            ImportSubscriptionSourceView()
        }
        .sheet(isPresented: $showScan) {
            QRSubscriptionScanSheet()
        }
        .overlay {
            if store.sources.isEmpty {
                ContentUnavailableView {
                    Label("暂无订阅源", systemImage: "dot.radiowaves.left.and.right")
                } description: {
                    Text("导入 legado 格式订阅源 JSON 后，这里以宫格展示，点开即看内容")
                } actions: {
                    Button("导入订阅源") { showImport = true }
                        .buttonStyle(.borderedProminent)
                }
            } else if enabledSources.isEmpty {
                ContentUnavailableView {
                    Label("订阅源均已停用", systemImage: "pause.circle")
                } description: {
                    Text("在 ⋯ › 订阅源管理 中启用后显示在这里")
                } actions: {
                    Button("订阅源管理") { showManage = true }
                }
            } else if visibleSources.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private var groupChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("全部", selected: selectedGroup.isEmpty || !groups.contains(selectedGroup)) {
                    selectedGroup = ""
                }
                ForEach(groups, id: \.self) { g in
                    chip(g, selected: selectedGroup == g) { selectedGroup = g }
                }
            }
            .padding(.horizontal)
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                            in: Capsule())
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

/// 宫格单元：图标（favicon，失败回退首字徽标）+ 名称
struct SubscriptionSourceTile: View {
    let source: SubscriptionSource

    private var displayName: String {
        source.sourceName.isEmpty ? source.sourceUrl : source.sourceName
    }

    var body: some View {
        VStack(spacing: 6) {
            icon
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
                )
            Text(displayName)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var icon: some View {
        if let url = URLSanitizer.sanitize(source.sourceIcon),
           url.scheme == "http" || url.scheme == "https" {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    badge
                }
            }
        } else {
            badge
        }
    }

    private var badge: some View {
        let ch = displayName.first.map { String($0) } ?? "订"
        let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .indigo, .red]
        let sum = source.sourceUrl.utf8.reduce(0) { $0 + Int($1) }
        return Text(ch)
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette[sum % palette.count])
    }
}
