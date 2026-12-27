import SwiftUI

/// 替换净化规则管理（对齐 legado「替换净化」）：总开关、逐条启停、拖动排序、左滑删除、
/// 导入（粘贴 JSON / 链接）、导出、新建与编辑。
struct ReplaceRuleListView: View {
    @ObservedObject private var store = ReplaceRuleStore.shared
    @State private var showImport = false
    @State private var editing: ReplaceRule?
    @State private var showExport = false

    var body: some View {
        List {
            Section {
                Toggle("启用替换净化", isOn: $store.isGloballyEnabled)
            } footer: {
                Text("按顺序作用于正文（及勾选「标题」的章节名）。规则格式与安卓「阅读」相同，可直接导入其导出的 JSON。")
            }

            if store.rules.isEmpty {
                Section {
                    Text("还没有规则，点右上角「＋」新建或导入。")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section("规则（\(store.rules.count)）") {
                    ForEach(store.rules) { rule in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(rule.displayName)
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    if let group = rule.group, !group.isEmpty {
                                        tag(group)
                                    }
                                    tag(rule.isRegex ? "正则" : "文本")
                                    if rule.scopeTitle { tag("标题") }
                                    if !rule.scopeContent { tag("不含正文") }
                                    if let scope = rule.scope, !scope.isEmpty { tag("限定范围") }
                                    // isPatternValid 走 ReplaceRule 的已编译正则缓存，行渲染不再重复编译
                                    if !rule.isPatternValid { tag("正则无效", color: .red) }
                                    if store.timedOutRuleIDs.contains(rule.id) {
                                        tag("执行超时已跳过", color: .red)
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { editing = rule }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { rule.isEnabled },
                                set: { store.setEnabled($0, for: rule.id) }
                            ))
                            .labelsHidden()
                        }
                    }
                    .onDelete { store.delete(at: $0) }
                    .onMove { store.move(from: $0, to: $1) }
                }
            }
        }
        .navigationTitle("替换净化")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !store.rules.isEmpty { EditButton() }
                Menu {
                    Button {
                        editing = ReplaceRule()
                    } label: {
                        Label("新建规则", systemImage: "square.and.pencil")
                    }
                    Button {
                        showImport = true
                    } label: {
                        Label("导入（JSON / 链接）", systemImage: "square.and.arrow.down")
                    }
                    if !store.rules.isEmpty {
                        Button {
                            showExport = true
                        } label: {
                            Label("导出全部", systemImage: "square.and.arrow.up")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showImport) {
            ReplaceRuleImportView()
        }
        .sheet(item: $editing) { rule in
            ReplaceRuleEditView(rule: rule)
        }
        .sheet(isPresented: $showExport) {
            ShareSheet(items: [store.exportJSON()])
        }
    }

    private func tag(_ text: String, color: Color = .secondary) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }
}

/// 导入替换规则：粘贴 JSON 或单行链接
struct ReplaceRuleImportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var message: String?
    @State private var messageColor: Color = .red
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 220)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                    .padding(.horizontal)

                if let message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(messageColor)
                        .padding(.horizontal)
                }

                Button {
                    startImport()
                } label: {
                    Group {
                        if isLoading { ProgressView() } else { Text("导入") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal)
                .disabled(isLoading || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()
            }
            .padding(.top)
            .navigationTitle("导入替换规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    @MainActor
    private func startImport() {
        let input = text
        isLoading = true
        messageColor = .secondary
        message = BookSourceStore.linkIfAny(input) != nil ? "正在获取规则…" : nil
        Task {
            do {
                let count = try await ReplaceRuleStore.shared.importFromTextOrLink(input)
                messageColor = .green
                message = "成功导入 \(count) 条规则"
                text = ""
            } catch {
                messageColor = .red
                message = error.localizedDescription
            }
            isLoading = false
        }
    }
}

/// 新建 / 编辑单条规则，带即时测试
struct ReplaceRuleEditView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var rule: ReplaceRule
    @State private var sample = ""
    /// 测试结果（后台计算：坏正则 / 长文本不卡输入框）
    @State private var samplePreview = ""

    init(rule: ReplaceRule) {
        _rule = State(initialValue: rule)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本") {
                    TextField("名称", text: $rule.name)
                    TextField("分组（可选）", text: Binding(
                        get: { rule.group ?? "" },
                        set: { rule.group = $0.isEmpty ? nil : $0 }
                    ))
                }

                Section {
                    TextField("替换规则（匹配内容）", text: $rule.pattern, axis: .vertical)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("替换为（留空即删除）", text: $rule.replacement, axis: .vertical)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("使用正则表达式", isOn: $rule.isRegex)
                } header: {
                    Text("规则")
                } footer: {
                    if !rule.pattern.isEmpty && !rule.isPatternValid {
                        Text("正则表达式无效").foregroundStyle(.red)
                    } else if rule.isRegex {
                        Text("替换内容可用 $1、$2 引用分组。")
                    }
                }

                Section {
                    Toggle("作用于正文", isOn: $rule.scopeContent)
                    Toggle("作用于章节标题", isOn: $rule.scopeTitle)
                    TextField("作用范围：书名或书源，; 分隔，空为全部", text: Binding(
                        get: { rule.scope ?? "" },
                        set: { rule.scope = $0.isEmpty ? nil : $0 }
                    ))
                    TextField("排除范围：书名或书源，; 分隔", text: Binding(
                        get: { rule.excludeScope ?? "" },
                        set: { rule.excludeScope = $0.isEmpty ? nil : $0 }
                    ))
                } header: {
                    Text("范围")
                } footer: {
                    Text("范围条目按书名、书源名精确匹配，或按书源地址 / 域名（host）全等匹配；多个条目用 , 或 ; 分隔。")
                }

                Section("测试") {
                    TextField("输入一段测试文字", text: $sample, axis: .vertical)
                    if !sample.isEmpty {
                        Text(samplePreview)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .task(id: "\(rule.pattern)\u{1}\(rule.replacement)\u{1}\(rule.isRegex)\u{1}\(rule.timeoutMillisecond)\u{1}\(sample)") {
                // 输入防抖 + 后台执行（带 timeoutMillisecond 预算），主线程只写结果
                guard !sample.isEmpty else { samplePreview = ""; return }
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled else { return }
                let snapshot = rule
                let text = sample
                let output = await Task.detached(priority: .userInitiated) { snapshot.apply(to: text) }.value
                guard !Task.isCancelled else { return }
                samplePreview = output
            }
            .navigationTitle(rule.pattern.isEmpty && rule.name.isEmpty ? "新建规则" : "编辑规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        ReplaceRuleStore.shared.upsert(rule)
                        dismiss()
                    }
                    .disabled(rule.pattern.isEmpty || !rule.isPatternValid)
                }
            }
        }
    }
}
