import SwiftUI
import UIKit
import Foundation

/// 书源管理排序方式（「手动」= 存储顺序，可拖动 / 置顶）
enum SourceSortKey: String, CaseIterable {
    case manual = "手动"
    case name = "名称"
    case lastUpdate = "更新时间"
    case respond = "响应时间"
}

/// 分组筛选的特殊值
private let ungroupedFilter = "__ungrouped__"

struct SourceListView: View {
    @EnvironmentObject private var store: BookSourceStore
    @State private var query = ""
    @AppStorage("legado.sourceList.sort") private var sortRaw: String = SourceSortKey.manual.rawValue
    @AppStorage("legado.sourceList.group") private var groupFilter: String = ""
    @State private var respondMs: [String: Int] = [:]
    @State private var batchConfirm: BatchAction?
    @State private var showImport = false
    @State private var showScan = false
    @State private var showExport = false
    @State private var showCheck = false
    @State private var showMaker = false

    // 本地文件导入结果提示
    @State private var importResult: String?

    // 批量选择模式
    @State private var isSelecting = false
    @State private var selection = Set<String>()   // 存 bookSourceUrl
    @State private var showDeleteConfirm = false

    /// 批量启停确认（按当前分组筛选 / 勾选）
    struct BatchAction: Identifiable {
        let id = UUID()
        let ids: Set<String>
        let enable: Bool
        let label: String
    }

    private var sortKey: SourceSortKey { SourceSortKey(rawValue: sortRaw) ?? .manual }

    private var allGroups: [String] {
        SourceGroupLogic.allGroups(store.sources.map { $0.bookSourceGroup })
    }

    /// 分组筛选是否有效（分组被删光后自动视为「全部」）
    private var activeGroup: String {
        if groupFilter == ungroupedFilter { return groupFilter }
        return allGroups.contains(groupFilter) ? groupFilter : ""
    }

    private var groupLabel: String {
        switch activeGroup {
        case "": return "全部分组"
        case ungroupedFilter: return "未分组"
        default: return activeGroup
        }
    }

    /// 搜索框 + 分组筛选 + 排序后的列表
    private var displayed: [BookSource] {
        var list = store.sources.filter { s in
            switch activeGroup {
            case "": break
            case ungroupedFilter:
                if !SourceGroupLogic.split(s.bookSourceGroup).isEmpty { return false }
            default:
                if !SourceGroupLogic.contains(s.bookSourceGroup, group: activeGroup) { return false }
            }
            return SourceGroupLogic.matches(query: query, fields: [
                s.bookSourceName, s.bookSourceUrl, s.bookSourceGroup ?? "", s.bookSourceComment
            ])
        }
        switch sortKey {
        case .manual:
            break
        case .name:
            list.sort {
                let a = $0.bookSourceName.isEmpty ? $0.bookSourceUrl : $0.bookSourceName
                let b = $1.bookSourceName.isEmpty ? $1.bookSourceUrl : $1.bookSourceName
                return a.localizedStandardCompare(b) == .orderedAscending
            }
        case .lastUpdate:
            list = list.enumerated().sorted { l, r in
                if l.element.lastUpdateTime != r.element.lastUpdateTime {
                    return l.element.lastUpdateTime > r.element.lastUpdateTime
                }
                return l.offset < r.offset
            }.map { $0.element }
        case .respond:
            // 未测（没搜过）的排最后，保持原顺序
            list = list.enumerated().sorted { l, r in
                let a = respondMs[l.element.bookSourceUrl] ?? Int.max
                let b = respondMs[r.element.bookSourceUrl] ?? Int.max
                if a != b { return a < b }
                return l.offset < r.offset
            }.map { $0.element }
        }
        return list
    }

    /// 只有「手动 + 无筛选 + 无搜索」时列表偏移等于存储偏移，才允许拖动排序
    private var canReorder: Bool {
        sortKey == .manual && activeGroup.isEmpty
            && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var moveHandler: (IndexSet, Int) -> Void {
        { from, to in store.move(fromOffsets: from, toOffset: to) }
    }

    var body: some View {
        List {
            if !isSelecting {
                actionRow
            }
            if !isSelecting && !store.sources.isEmpty {
                filterBar
            }
            ForEach(displayed) { source in
                if isSelecting {
                    selectableRow(source)
                } else {
                    // 点书源统一进详情（启停 / 类型 / 规则 / 测试台）；有发现地址的在详情里点「发现」进分类页。
                    // 发现页卡片的「单独打开」仍直达分类页。
                    NavigationLink {
                        SourceDetailView(source: source)
                    } label: {
                        rowLabel(source)
                    }
                    .overlay(alignment: .trailing) {
                        // 行内启停开关放在 NavigationLink 之外（同订阅源列表），点开关不触发跳转
                        Toggle("", isOn: Binding(
                            get: { source.enabled },
                            set: { _ in store.toggle(source) }
                        ))
                        .labelsHidden()
                        .scaleEffect(0.8)
                        .padding(.trailing, 6)
                    }
                    .contextMenu { rowMenu(source) }
                    .swipeActions(edge: .leading) {
                        Button {
                            store.toggle(source)
                        } label: {
                            Label(source.enabled ? "停用" : "启用",
                                  systemImage: source.enabled ? "pause.circle" : "play.circle")
                        }
                        .tint(source.enabled ? .orange : .green)
                    }
                }
            }
            .onDelete { offsets in
                let ids = offsets.map { displayed[$0].bookSourceUrl }
                store.delete(ids: ids)
            }
            .onMove(perform: canReorder ? moveHandler : nil)
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "书源名 / 网址 / 分组 / 备注")
        .onAppear { respondMs = SourceResponseTimes.all() }
        .confirmationDialog(batchConfirm?.label ?? "", isPresented: Binding(
            get: { batchConfirm != nil },
            set: { if !$0 { batchConfirm = nil } }
        ), titleVisibility: .visible) {
            if let action = batchConfirm {
                Button(action.enable ? "启用 \(action.ids.count) 个" : "停用 \(action.ids.count) 个",
                       role: action.enable ? nil : .destructive) {
                    store.setEnabled(ids: action.ids, action.enable)
                    batchConfirm = nil
                }
            }
            Button("取消", role: .cancel) { batchConfirm = nil }
        }
        .navigationTitle(displayed.count == store.sources.count
                         ? "书源（\(store.sources.count)）"
                         : "书源（\(displayed.count)/\(store.sources.count)）")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if isSelecting {
                    Button("取消") { exitSelecting() }
                } else {
                    EditButton()
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 16) {
                    if isSelecting {
                        Button {
                            toggleSelectAll()
                        } label: {
                            Text(selection.count == displayed.count && !displayed.isEmpty ? "取消全选" : "全选")
                        }
                        Menu {
                            Button {
                                store.setEnabled(ids: selection, true)
                                exitSelecting()
                            } label: {
                                Label("启用所选", systemImage: "play.circle")
                            }
                            Button {
                                store.setEnabled(ids: selection, false)
                                exitSelecting()
                            } label: {
                                Label("停用所选", systemImage: "pause.circle")
                            }
                        } label: {
                            Text("启停")
                        }
                        .disabled(selection.isEmpty)
                        Button {
                            showDeleteConfirm = true
                        } label: {
                            Text("删除（\(selection.count)）")
                                .foregroundStyle(.red)
                        }
                        .disabled(selection.isEmpty)
                    } else {
                        // 导入 / 扫码 / 制作 / 校验 / 导出 都在列表顶部的操作行里直接露出，这里只留批量选择
                        Button {
                            isSelecting = true
                            selection = []
                        } label: {
                            Image(systemName: "checkmark.circle")
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showImport) {
            ImportSourceView()
        }
        .sheet(isPresented: $showMaker) {
            SourceMakerView()
                .environmentObject(store)
        }
        .sheet(isPresented: $showScan) {
            QRSourceScanSheet()
        }
        .sheet(isPresented: $showExport) {
            SourceExportSheet(sources: store.sources)
        }
        .sheet(isPresented: $showCheck, onDismiss: { respondMs = SourceResponseTimes.all() }) {
            SourceCheckView(
                sources: store.sources,
                onApplySelection: { ids in
                    // 失效源「直接选中」：回到书源列表即进入勾选模式，由用户自助决定
                    // 一键删除还是取消部分勾选后删除。
                    isSelecting = true
                    selection = ids
                },
                onDelete: { ids in
                    store.delete(ids: Array(ids))
                    selection.subtract(ids)
                },
                onDisable: { ids in store.setEnabled(ids: ids, false) }
            )
        }
        .confirmationDialog("确认删除", isPresented: $showDeleteConfirm) {
            Button("删除 \(selection.count) 个书源", role: .destructive) {
                store.delete(ids: Array(selection))
                exitSelecting()
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将永久删除选中的 \(selection.count) 个书源，且不可恢复。")
        }
        .overlay {
            if store.sources.isEmpty {
                // 导入 / 制作入口就在列表顶部操作行，空状态只做说明（不再重复放按钮）
                ContentUnavailableView {
                    Label("暂无书源", systemImage: "server.rack")
                } description: {
                    Text("点上方「粘贴/网址」「本地文件」「扫码」导入 legado 格式书源 JSON，或点「制作」输入小说网站网址自动生成")
                }
                .allowsHitTesting(false)
            }
        }
        .alert("书源导入", isPresented: Binding(
            get: { importResult != nil },
            set: { if !$0 { importResult = nil } }
        )) {
            Button("好") { importResult = nil }
        } message: {
            Text(importResult ?? "")
        }
    }

    // MARK: - 行视图

    private func rowLabel(_ source: BookSource) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(source.bookSourceName.isEmpty ? source.bookSourceUrl : source.bookSourceName)
                    .font(.body)
                    .foregroundStyle(source.enabled ? Color.primary : Color.secondary)
                Text(source.bookSourceGroup ?? "未分组")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if sortKey == .respond {
                Text(respondMs[source.bookSourceUrl].map { "\($0)ms" } ?? "未测")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if sortKey == .lastUpdate && source.lastUpdateTime > 0 {
                Text(Self.updateText(source.lastUpdateTime))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(source.typeName)
                .font(.caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.quaternary)
                .clipShape(Capsule())
            if !isSelecting {
                // 给行尾覆盖的启停开关留位
                Color.clear.frame(width: 52, height: 1)
            }
        }
    }

    /// lastUpdateTime 为毫秒时间戳（legado），兼容秒
    private static func updateText(_ t: Int64) -> String {
        let seconds = t > 100_000_000_000 ? Double(t) / 1000 : Double(t)
        let f = DateFormatter()
        f.dateFormat = "yy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: seconds))
    }

    // MARK: - 顶部操作行（原 + 菜单 / 工具栏图标里的入口全部露出，不再重复放在工具栏）

    private var actionRow: some View {
        HStack(spacing: 0) {
            actionTile("粘贴/网址", icon: "doc.on.clipboard") { showImport = true }
            actionTile("本地文件", icon: "folder") {
                DocumentImporter.present(
                    onPick: { url in Task { await importFromLocalFile(url) } },
                    onCancel: { }
                )
            }
            actionTile("扫码", icon: "qrcode.viewfinder") { showScan = true }
            actionTile("制作", icon: "wand.and.stars") { showMaker = true }
            actionTile("校验", icon: "waveform.path.ecg", disabled: store.sources.isEmpty) { showCheck = true }
            actionTile("导出", icon: "square.and.arrow.up", disabled: store.sources.isEmpty) { showExport = true }
        }
        .buttonStyle(.borderless)
        .listRowInsets(EdgeInsets(top: 6, leading: 4, bottom: 6, trailing: 4))
    }

    private func actionTile(_ title: String, icon: String, disabled: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .frame(height: 24)
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .disabled(disabled)
        .accessibilityLabel(title)
    }

    // MARK: - 筛选 / 排序 / 批量启停

    private var filterBar: some View {
        HStack(spacing: 10) {
            Menu {
                Picker("分组", selection: $groupFilter) {
                    Text("全部分组").tag("")
                    Text("未分组").tag(ungroupedFilter)
                    ForEach(allGroups, id: \.self) { g in
                        Text(g).tag(g)
                    }
                }
            } label: {
                Label(groupLabel, systemImage: "folder")
                    .lineLimit(1)
            }
            Menu {
                Picker("排序", selection: $sortRaw) {
                    ForEach(SourceSortKey.allCases, id: \.self) { k in
                        Text(k.rawValue).tag(k.rawValue)
                    }
                }
            } label: {
                Label(sortKey.rawValue, systemImage: "arrow.up.arrow.down")
            }
            Spacer()
            Menu {
                let ids = Set(displayed.map { $0.bookSourceUrl })
                Button {
                    batchConfirm = BatchAction(ids: ids, enable: true, label: "启用「\(groupLabel)」中的 \(ids.count) 个书源？")
                } label: {
                    Label("启用当前列表全部", systemImage: "play.circle")
                }
                Button {
                    batchConfirm = BatchAction(ids: ids, enable: false, label: "停用「\(groupLabel)」中的 \(ids.count) 个书源？")
                } label: {
                    Label("停用当前列表全部", systemImage: "pause.circle")
                }
                if !allGroups.isEmpty {
                    Menu("按分组启停") {
                        ForEach(allGroups, id: \.self) { g in
                            let gids = Set(store.sources
                                .filter { SourceGroupLogic.contains($0.bookSourceGroup, group: g) }
                                .map { $0.bookSourceUrl })
                            Menu("\(g)（\(gids.count)）") {
                                Button("启用本组") {
                                    batchConfirm = BatchAction(ids: gids, enable: true, label: "启用分组「\(g)」的 \(gids.count) 个书源？")
                                }
                                Button("停用本组") {
                                    batchConfirm = BatchAction(ids: gids, enable: false, label: "停用分组「\(g)」的 \(gids.count) 个书源？")
                                }
                            }
                        }
                    }
                }
            } label: {
                Label("批量", systemImage: "switch.2")
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func rowMenu(_ source: BookSource) -> some View {
        Button {
            store.toggle(source)
        } label: {
            Label(source.enabled ? "停用" : "启用", systemImage: source.enabled ? "pause.circle" : "play.circle")
        }
        if !(source.exploreUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                store.setExploreEnabled(!source.enabledExplore, for: source)
            } label: {
                Label(source.enabledExplore ? "关闭发现" : "启用发现", systemImage: "safari")
            }
        }
        Button {
            store.moveToTop(source)
        } label: {
            Label("置顶（手动排序）", systemImage: "arrow.up.to.line")
        }
        if let url = source.siteURLs.first ?? source.bookSourceURL {
            Button {
                UIApplication.shared.open(url)
            } label: {
                Label("浏览站点", systemImage: "globe")
            }
        }
        Button(role: .destructive) {
            store.delete(ids: [source.bookSourceUrl])
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private func selectableRow(_ source: BookSource) -> some View {
        let selected = selection.contains(source.bookSourceUrl)
        return HStack(spacing: 12) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .font(.title3)
            rowLabel(source)
        }
        .contentShape(Rectangle())
        .onTapGesture { toggle(source) }
    }

    // MARK: - 选择逻辑

    private func toggle(_ source: BookSource) {
        let id = source.bookSourceUrl
        if selection.contains(id) { selection.remove(id) }
        else { selection.insert(id) }
    }

    private func toggleSelectAll() {
        if selection.count == displayed.count && !displayed.isEmpty {
            selection = []
        } else {
            selection = Set(displayed.map { $0.bookSourceUrl })
        }
    }

    private func exitSelecting() {
        isSelecting = false
        selection = []
    }

    // MARK: - 本地文件导入

    private func importFromLocalFile(_ url: URL) async {
        do {
            let text = try SourceFileText.read(from: url)
            let count = try await store.importSources(from: text)
            importResult = count > 0
                ? "成功导入 \(count) 个书源"
                : "未解析到有效书源（请确认是 legado 格式书源 JSON）"
        } catch {
            importResult = "导入失败：\(error.localizedDescription)"
        }
    }

}
