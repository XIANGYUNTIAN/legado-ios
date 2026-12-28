import SwiftUI

// MARK: - 书源检测结果页
//
// 公子 2026-11-05 需求：筛查失效书源、失效源直接选中，自助决定一键 / 部分删除。
// 公子 2026-11-06 需求：合并去重检测，重复书源直接选中，确保相同的有效书源只保留一个。
// 两类问题独立统计、独立一键删除；「删除选中」对当前勾选集通用。
// 「无法检测」的书源不自动选中，避免误删；每个重复组的保留项永不因「重复」被选中。

private enum DeleteMode {
    case selected
    case failed
    case duplicate
}

struct SourceCheckView: View {
    let sources: [BookSource]
    let onApplySelection: (Set<String>) -> Void
    let onDelete: (Set<String>) -> Void
    /// 「禁用失效源」：停用而不删除（可在书源管理里重新启用）
    let onDisable: ((Set<String>) -> Void)?
    /// 是否显示「返回列表并选中」：从「我的 › 书源校验」独立打开时没有可回填的列表，隐藏该按钮
    let showsApplySelection: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var targets: [SourceCheckTarget] = []
    @State private var results: [String: SourceCheckResult] = [:]
    @State private var checked: Set<String> = []
    @State private var duplicateGroups: [SourceDuplicateGroup] = []
    /// 判重指纹（Sendable）：检测任务里重算分组只传它，不捕获非 Sendable 的 BookSource
    @State private var fingerprints: [SourceFingerprint] = []
    /// 用户手动改过的行：自动勾选重算时不覆盖这些行
    @State private var manualOverrides: Set<String> = []
    @State private var doneCount = 0
    @State private var elapsedSeconds = 0
    @State private var isRunning = false
    @AppStorage("legado.sourceCheck.sort") private var sortRaw: String = SourceCheckSort.problem.rawValue
    /// 本次已一键禁用的失效源（按钮变成「已禁用」，避免重复点）
    @State private var disabledIDs: Set<String> = []
    @State private var toast: String?
    @State private var showDeleteConfirm = false
    @State private var deleteMode: DeleteMode = .selected
    @State private var runTask: Task<Void, Never>?

    // 结构含 private @State 时合成 memberwise init 会是 private，必须显式声明
    init(sources: [BookSource],
         onApplySelection: @escaping (Set<String>) -> Void,
         onDelete: @escaping (Set<String>) -> Void,
         onDisable: ((Set<String>) -> Void)? = nil,
         showsApplySelection: Bool = true) {
        self.sources = sources
        self.onApplySelection = onApplySelection
        self.onDelete = onDelete
        self.onDisable = onDisable
        self.showsApplySelection = showsApplySelection
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                List {
                    if !duplicateGroups.isEmpty {
                        Section("重复分组（\(duplicateGroups.count) 组）") {
                            ForEach(duplicateGroups) { group in
                                duplicateGroupRow(group)
                            }
                        }
                    }
                    Section("检测结果") {
                        ForEach(displayTargets) { target in
                            resultRow(target)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                actionBar
            }
            .navigationTitle("书源检测")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { stop(); dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        // 一键禁用 / 删除失效、删除重复：检测完成后直接显示在底部操作区，不再收在 ⋯ 里
                        if isRunning {
                            Button("停止") { stop(); syncAutoSelection() }
                        } else {
                            Button("重新检测") { start() }
                        }
                    }
                }
            }
            .confirmationDialog("确认删除", isPresented: $showDeleteConfirm) {
                Button(deleteTitle, role: .destructive) {
                    onDelete(checked)
                    stop()
                    dismiss()
                }
                Button("取消", role: .cancel) { }
            } message: {
                Text(deleteMessage)
            }
            .overlay(alignment: .top) {
                if let toast {
                    Text(toast)
                        .font(.footnote)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .onAppear { start() }
            .onDisappear { stop() }
        }
    }

    // MARK: - 顶部进度

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已检测 \(doneCount) / \(targets.count)")
                    .font(.subheadline.weight(.medium))
                Spacer()
                if elapsedSeconds > 0 {
                    Text("已用 \(elapsedSeconds) 秒")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if isRunning { ProgressView().scaleEffect(0.8) }
            }
            Text("失效 \(failedCount) · 重复 \(duplicateCount) · 可用 \(okCount) · 无法检测 \(unknownCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
            ProgressView(value: Double(doneCount), total: Double(max(targets.count, 1)))
            Text("仅检测站点连通性，不代表搜索 / 目录 / 正文规则仍可用；401/403 视为站点可达，"
                 + "无地址标为「无法检测」且不自动选中。重复按规范化地址判定"
                 + "（忽略 http/https、www、大小写、尾斜杠、默认端口；名称相同但地址不同不算重复），"
                 + "每组保留 1 个（保留项不自动选中），其余自动选中。")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        // build 35：同书架 chips —— 顶部 header 的 .bar 背景不得向上铺进导航栏区域盖住标题
        .background(.bar, ignoresSafeAreaEdges: [])
    }

    // MARK: - 底部操作

    private var actionBar: some View {
        VStack(spacing: 10) {
            if !isRunning && (failedCount > 0 || duplicateCount > 0) {
                quickActions
            }
            HStack(spacing: 16) {
                Menu {
                    Picker("排序", selection: $sortRaw) {
                        ForEach(SourceCheckSort.allCases) { k in
                            Text(k.rawValue).tag(k.rawValue)
                        }
                    }
                } label: {
                    Label(sortMode.rawValue, systemImage: "arrow.up.arrow.down")
                }
                Spacer()
                Button("全选失效") { apply(selection: failedIDSet) }
                    .disabled(failedIDSet.isEmpty)
                Button("全选重复") { apply(selection: duplicateIDSet) }
                    .disabled(duplicateIDSet.isEmpty)
                Button("取消全选") {
                    manualOverrides.formUnion(failedIDSet.union(duplicateIDSet))
                    checked = []
                }
                .disabled(checked.isEmpty)
            }
            .font(.caption)
            HStack(spacing: 12) {
                if showsApplySelection {
                    Button {
                        onApplySelection(checked)
                        stop()
                        dismiss()
                    } label: {
                        Text("返回列表并选中（\(checked.count)）")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(checked.isEmpty)
                }
                Button {
                    deleteMode = .selected
                    showDeleteConfirm = true
                } label: {
                    Text("删除选中（\(checked.count)）")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(checked.isEmpty || isRunning)
            }
            .font(.subheadline)
        }
        .padding()
        .background(.regularMaterial)
    }

    /// 检测完成后的一键处理：禁用失效（可恢复）/ 删除失效（确认）/ 删除重复（确认）
    private var quickActions: some View {
        let failed = failedIDSet
        let pendingDisable = failed.subtracting(disabledIDs)
        return HStack(spacing: 8) {
            if failedCount > 0, onDisable != nil {
                Button {
                    onDisable?(pendingDisable)
                    disabledIDs.formUnion(pendingDisable)
                    showToast("已禁用 \(pendingDisable.count) 个失效源，可在书源管理里重新启用")
                } label: {
                    Label(pendingDisable.isEmpty ? "已禁用失效源" : "禁用失效源（\(pendingDisable.count)）",
                          systemImage: "pause.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(pendingDisable.isEmpty)
            }
            if failedCount > 0 {
                Button(role: .destructive) {
                    checked = failed
                    deleteMode = .failed
                    showDeleteConfirm = true
                } label: {
                    Label("删除失效源（\(failedCount)）", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
            }
            if duplicateCount > 0 {
                Button(role: .destructive) {
                    // 已排除每组保留项，删完每组恰好剩 1 个
                    checked = duplicateIDSet
                    deleteMode = .duplicate
                    showDeleteConfirm = true
                } label: {
                    Label("删除重复（\(duplicateCount)）", systemImage: "square.on.square")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
            }
        }
        .font(.subheadline)
        .labelStyle(.titleOnly)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation { if toast == text { toast = nil } }
        }
    }

    // MARK: - 重复分组行

    private func duplicateGroupRow(_ group: SourceDuplicateGroup) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.label)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("保留「\(group.keepName)」，重复 \(group.duplicateIDs.count) 个")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("选中重复") {
                checked.formUnion(group.duplicateIDs)
                manualOverrides.formUnion(group.duplicateIDs)
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    // MARK: - 结果行

    private func resultRow(_ target: SourceCheckTarget) -> some View {
        let record = results[target.id]
        let state = record?.state
        let isDuplicate = duplicateIDSet.contains(target.id)
        let isKeeper = keptIDSet.contains(target.id)
        let tag = isDuplicate ? "【重复】" : (isKeeper ? "【保留】" : "")
        return HStack(spacing: 10) {
            Image(systemName: symbol(for: state))
                .foregroundStyle(color(for: state))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(target.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(tag + (record?.detail ?? (isRunning ? "检测中…" : "待检测")))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(target.host)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            if let record, record.milliseconds > 0, state != .unknown {
                Text(SourceCheckOrdering.msText(record.milliseconds))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(state == .failed ? Color.red.opacity(0.8) : Color.secondary)
            }
            if state == .failed || isDuplicate {
                Button {
                    toggle(target.id)
                } label: {
                    Image(systemName: checked.contains(target.id)
                          ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(checked.contains(target.id)
                                         ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 检测调度

    /// 滑动窗口并发：每完成一个书源立刻补位下一个，慢源不再阻塞整批（原来固定
    /// 5 个一批且要等全批齐活，一个 18 秒的失效源会拖住另外 4 个）。
    /// 无地址的源直接本地判「无法检测」，不占并发名额。
    /// 结果攒够一批再统一写 @State：列表不逐条跳动，判重也不必每个结果重算一次。
    private func start() {
        guard !isRunning else { return }
        stop()
        if targets.isEmpty { targets = SourceHealthChecker.targets(from: sources) }
        results = [:]
        checked = []
        manualOverrides = []
        isRunning = true
        elapsedSeconds = 0
        let begun = Date()
        // 检测前先按「启用 / 规则完整 / 原顺序」给出保留项；检测中随结果重算
        fingerprints = SourceDuplicateDetector.fingerprints(from: sources)
        duplicateGroups = SourceDuplicateDetector.groups(from: fingerprints, health: [:])
        let list = targets
        let prints = fingerprints

        // 零成本出结果：书源没写可请求地址，无需网络请求
        var pending: [SourceCheckTarget] = []
        var immediate = 0
        for target in list where target.candidates.isEmpty {
            results[target.id] = SourceCheckResult(
                id: target.id,
                state: .unknown,
                detail: SourceCheckText.noAddress,
                milliseconds: 0)
            immediate += 1
        }
        for target in list where !target.candidates.isEmpty {
            pending.append(target)
        }
        doneCount = immediate

        runTask = Task { @MainActor in
            let window = SourceHealthChecker.concurrency
            let total = pending.count
            var next = 0
            var buffer: [SourceCheckResult] = []
            await withTaskGroup(of: SourceCheckResult.self, returning: Void.self) { group in
                // 先填满窗口
                while next < min(window, total) {
                    let target = pending[next]
                    group.addTask { await SourceHealthChecker.check(target) }
                    next += 1
                }
                // group.next() 逐个取结果并即时补位；不用 for-await 是为了避免在
                // 迭代期间对 inout group 的潜在重叠访问。
                while let item = await group.next() {
                    if Task.isCancelled { group.cancelAll(); break }
                    buffer.append(item)
                    if next < total {
                        let target = pending[next]
                        group.addTask { await SourceHealthChecker.check(target) }
                        next += 1
                    }
                    if buffer.count >= 12 || next >= total {
                        for record in buffer { results[record.id] = record }
                        doneCount += buffer.count
                        buffer.removeAll()
                        duplicateGroups = SourceDuplicateDetector.groups(
                            from: prints, health: results.mapValues { $0.state })
                        // 失效 + 重复自动勾选；保留项与用户手动改过的行不覆盖
                        syncAutoSelection()
                        elapsedSeconds = Int(Date().timeIntervalSince(begun))
                    }
                }
                return
            }
            elapsedSeconds = Int(Date().timeIntervalSince(begun))
            isRunning = false
            // 可用源的耗时写回，书源管理「按响应时间」排序直接用
            var okMs: [String: Int] = [:]
            for r in results.values where r.state == .ok && r.milliseconds > 0 { okMs[r.id] = r.milliseconds }
            SourceResponseTimes.record(okMs)
        }
    }

    private func stop() {
        runTask?.cancel()
        runTask = nil
        isRunning = false
    }

    /// 把「失效 ∪ 重复」同步进勾选集合，同时撤回已不再属于建议项的自动勾选。
    private func syncAutoSelection() {
        // 重复组的保留项不因「失效」被自动勾选，避免自动勾选集把整组清空；
        // 用户仍可手动勾选它，或用「一键删除全部失效」主动删除。
        let suggested = failedIDSet.union(duplicateIDSet).subtracting(keptIDSet)
        for id in suggested where !manualOverrides.contains(id) {
            checked.insert(id)
        }
        let snapshot = checked
        for id in snapshot where !manualOverrides.contains(id) && !suggested.contains(id) {
            checked.remove(id)
        }
    }

    private func toggle(_ id: String) {
        manualOverrides.insert(id)
        if checked.contains(id) { checked.remove(id) }
        else { checked.insert(id) }
    }

    private func apply(selection: Set<String>) {
        checked = selection
        manualOverrides.formUnion(selection)
    }

    // MARK: - 派生数据

    private var failedIDs: [String] {
        targets.filter { results[$0.id]?.state == .failed }.map { $0.id }
    }
    private var failedIDSet: Set<String> { Set(failedIDs) }
    private var duplicateIDSet: Set<String> {
        Set(duplicateGroups.flatMap { $0.duplicateIDs })
    }
    private var duplicateCount: Int { duplicateIDSet.count }
    private var keptIDSet: Set<String> { Set(duplicateGroups.map { $0.keepID }) }
    private var failedCount: Int {
        results.values.filter { $0.state == .failed }.count
    }
    private var okCount: Int {
        results.values.filter { $0.state == .ok }.count
    }
    private var unknownCount: Int {
        results.values.filter { $0.state == .unknown }.count
    }

    private var deleteTitle: String {
        switch deleteMode {
        case .failed: return "删除全部 \(checked.count) 个失效书源"
        case .duplicate: return "删除 \(checked.count) 个重复书源"
        case .selected: return "删除 \(checked.count) 个书源"
        }
    }

    private var deleteMessage: String {
        switch deleteMode {
        case .failed:
            return "将永久删除本次检测出的全部失效书源，不可恢复。"
        case .duplicate:
            return "将永久删除各重复组中多余的 \(checked.count) 个书源，每组保留 1 个，不可恢复。"
        case .selected:
            return "将永久删除选中的 \(checked.count) 个书源，不可恢复。未勾选的书源会保留。"
        }
    }

    private var sortMode: SourceCheckSort { SourceCheckSort(rawValue: sortRaw) ?? .problem }

    /// 检测中保持原顺序（不跳动）；完成后按所选排序
    private var displayTargets: [SourceCheckTarget] {
        guard !isRunning, sortMode != .original else { return targets }
        let status: [String: SourceCheckOrdering.Status] = results.mapValues {
            switch $0.state {
            case .ok: return .ok
            case .failed: return .failed
            case .unknown: return .unknown
            case .cancelled: return .cancelled
            }
        }
        let order = SourceCheckOrdering.order(ids: targets.map(\.id), status: status,
                                              ms: results.mapValues(\.milliseconds),
                                              duplicates: duplicateIDSet, mode: sortMode)
        let byID = Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return order.compactMap { byID[$0] }
    }

    private func problemRank(_ id: String) -> Int {
        if results[id]?.state == .failed { return 0 }
        if duplicateIDSet.contains(id) { return 1 }
        switch results[id]?.state {
        case .some(.unknown): return 2
        case .some(.cancelled): return 3
        case .some(.ok): return 4
        default: return 5
        }
    }

    private func symbol(for state: SourceCheckState?) -> String {
        switch state {
        case .failed: return "xmark.circle.fill"
        case .ok: return "checkmark.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        case .cancelled: return "minus.circle.fill"
        case nil: return "clock"
        }
    }

    private func color(for state: SourceCheckState?) -> Color {
        switch state {
        case .failed: return .red
        case .ok: return .green
        case .unknown: return .orange
        default: return .secondary
        }
    }
}
