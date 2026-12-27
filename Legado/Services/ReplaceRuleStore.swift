import Foundation
import SwiftUI

/// 替换净化规则存储（Documents/replace_rules.json），并负责对正文 / 标题执行替换。
///
/// 执行顺序按 `order` 升序（与 legado 一致）；总开关关闭时一律原样返回。
///
/// 线程模型：`rules` / `isGloballyEnabled` / `timedOutRuleIDs` 只在主线程修改（UI 与导入都在主线程）；
/// 执行替换（applyContent / applyTitle）可在任意线程调用，只读加锁保护的预编译快照。
final class ReplaceRuleStore: ObservableObject {
    static let shared = ReplaceRuleStore()

    @Published private(set) var rules: [ReplaceRule] = []
    @Published var isGloballyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isGloballyEnabled, forKey: Self.enabledKey)
            lock.lock()
            snapshotEnabled = isGloballyEnabled
            lock.unlock()
        }
    }
    /// 本次运行中执行超时（超过 timeoutMillisecond）而被跳过的规则 id，列表里标红提示。
    /// 编辑保存该规则后清除。
    @Published private(set) var timedOutRuleIDs: Set<Int64> = []

    private static let enabledKey = "replaceRules.enabled"
    private let fileURL: URL
    private let writer: JSONFileWriter<[ReplaceRule]>
    private let lock = NSLock()

    /// 预编译好的启用规则（正则只编译一次；规则增删改时重建）
    fileprivate struct CompiledRule {
        let rule: ReplaceRule
        let regex: NSRegularExpression?
    }

    /// 执行时读取的快照，避免后台线程直接读 @Published（受 lock 保护）
    private var snapshot: [CompiledRule] = []
    private var snapshotEnabled = true
    /// 已超时的规则 key（id + pattern），受 lock 保护；超时一次后本次运行内不再执行，
    /// 避免本地书逐章重复卡满超时时间。pattern 变了 key 也变，等于自动失效。
    private var timedOutKeys: Set<String> = []

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = documents.appendingPathComponent("replace_rules.json")
        writer = JSONFileWriter(url: fileURL)
        let enabled: Bool
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            enabled = true
        } else {
            enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        isGloballyEnabled = enabled
        snapshotEnabled = enabled
        // 整文件解码失败时先备份原文件，避免下次保存把规则覆盖掉
        if var decoded = JSONFileGuard.load([ReplaceRule].self, from: fileURL) {
            // 修复历史数据里可能重复的 id（重复 id 会让 ForEach / 去重逻辑错乱）
            var seen = Set<Int64>()
            for index in decoded.indices {
                if seen.contains(decoded[index].id) {
                    decoded[index].hasExplicitId = false
                } else {
                    seen.insert(decoded[index].id)
                }
            }
            ReplaceRule.assignMissingIds(&decoded)
            for index in decoded.indices { decoded[index].hasExplicitId = true }
            rules = decoded.sorted { $0.order < $1.order }
        }
        updateSnapshot()
    }

    private func updateSnapshot() {
        let compiled = rules
            .filter { $0.isEnabled }
            .sorted { $0.order < $1.order }
            .map { CompiledRule(rule: $0, regex: $0.compiledRegex) }
        lock.lock()
        snapshot = compiled
        lock.unlock()
    }

    private func persist() {
        writer.scheduleImmediate(rules)
        updateSnapshot()
    }

    // MARK: - 增删改

    /// 导入规则 JSON（单对象或数组），返回导入条数。
    /// 只有原始 JSON 显式带 id 的规则才按 id 去重更新；缺 id 的规则一律新增，
    /// 并分配与现有规则不冲突的唯一 id（基准毫秒 + 序号）。
    @discardableResult
    func importRules(from text: String) throws -> Int {
        var imported = try ReplaceRule.decode(from: text).filter { !$0.pattern.isEmpty }
        guard !imported.isEmpty else {
            throw RuleError.invalidSource("解析到内容但没有有效的替换规则（缺少 pattern）")
        }
        // decode 已保证批内唯一；这里再避开现有规则的 id
        ReplaceRule.assignMissingIds(&imported, avoiding: Set(rules.map(\.id)))

        var merged = rules
        var nextOrder = (merged.map(\.order).max() ?? 0) + 1
        var clearedTimeouts: [Int64] = []
        for var rule in imported {
            let explicit = rule.hasExplicitId
            rule.hasExplicitId = true
            if explicit, let index = merged.firstIndex(where: { $0.id == rule.id }) {
                merged[index] = rule
                clearedTimeouts.append(rule.id)
            } else {
                if rule.order == 0 {
                    rule.order = nextOrder
                    nextOrder += 1
                }
                merged.append(rule)
            }
        }
        merged.sort { $0.order < $1.order }
        rules = merged
        clearTimeout(ids: clearedTimeouts)
        persist()
        return imported.count
    }

    /// 文本或单行链接导入
    @discardableResult
    func importFromTextOrLink(_ input: String) async throws -> Int {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RuleError.invalidSource("内容为空") }
        if let url = BookSourceStore.linkIfAny(trimmed) {
            let body = try await BookSourceStore.fetchText(from: url)
            return try await MainActor.run { try self.importRules(from: body) }
        }
        return try await MainActor.run { try self.importRules(from: trimmed) }
    }

    func upsert(_ rule: ReplaceRule) {
        var rule = rule
        rule.hasExplicitId = true
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            if rule.order == 0 { rule.order = (rules.map(\.order).max() ?? 0) + 1 }
            rules.append(rule)
        }
        rules.sort { $0.order < $1.order }
        // 编辑过的规则重新给一次执行机会
        clearTimeout(ids: [rule.id])
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: Int64) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[index].isEnabled = enabled
        persist()
    }

    func delete(at offsets: IndexSet) {
        rules.remove(atOffsets: offsets)
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        rules.move(fromOffsets: source, toOffset: destination)
        for index in rules.indices { rules[index].order = index + 1 }
        persist()
    }

    func exportJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(rules), let text = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return text
    }

    // MARK: - 超时标记

    private static func timeoutKey(_ rule: ReplaceRule) -> String {
        "\(rule.id)|\(rule.pattern)"
    }

    private func clearTimeout(ids: [Int64]) {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        lock.lock()
        timedOutKeys = timedOutKeys.filter { key in
            guard let idPart = key.split(separator: "|", maxSplits: 1).first,
                  let id = Int64(idPart) else { return true }
            return !idSet.contains(id)
        }
        lock.unlock()
        if !timedOutRuleIDs.isDisjoint(with: idSet) {
            timedOutRuleIDs.subtract(idSet)
        }
    }

    /// 记录超时（任意线程调用）；@Published 的更新切回主线程
    private func markTimedOut(_ rule: ReplaceRule) {
        lock.lock()
        timedOutKeys.insert(Self.timeoutKey(rule))
        lock.unlock()
        let id = rule.id
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.timedOutRuleIDs.contains(id) else { return }
            self.timedOutRuleIDs.insert(id)
        }
    }

    // MARK: - 执行

    private func activeRules(bookName: String, sourceName: String?, sourceUrl: String?) -> [CompiledRule] {
        lock.lock()
        let enabled = snapshotEnabled
        let current = snapshot
        let skipped = timedOutKeys
        lock.unlock()
        guard enabled else { return [] }
        return current.filter {
            !skipped.contains(Self.timeoutKey($0.rule))
                && $0.rule.applies(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl)
        }
    }

    /// 依次执行规则；单条规则超过 timeoutMillisecond 时跳过（保留上一步结果）并标记
    fileprivate func run(_ rules: [CompiledRule], on text: String) -> String {
        var output = text
        for item in rules {
            switch item.rule.applyWithBudget(to: output, regex: item.regex) {
            case .replaced(let replaced):
                output = replaced
            case .unchanged:
                break
            case .timedOut:
                markTimedOut(item.rule)
            }
        }
        return output
    }

    /// 一次性取出「作用于这本书」的规则快照，供整本批量净化使用（本地书打开 / 规则变化后重排）。
    /// 快照在后台线程上多次、并发调用都安全：规则顺序与单章 applyContent / applyTitle 完全一致，
    /// 但只做一次加锁与范围匹配，整本处理期间规则集合也不会中途变化。
    struct Applier {
        fileprivate let contentRules: [CompiledRule]
        fileprivate let titleRules: [CompiledRule]
        fileprivate unowned let store: ReplaceRuleStore

        var isEmpty: Bool { contentRules.isEmpty && titleRules.isEmpty }

        func content(_ text: String) -> String {
            contentRules.isEmpty ? text : store.run(contentRules, on: text)
        }

        func title(_ text: String) -> String {
            titleRules.isEmpty ? text : store.run(titleRules, on: text)
        }
    }

    /// 任意线程可调用
    func applier(bookName: String, sourceName: String? = nil, sourceUrl: String? = nil) -> Applier {
        let active = activeRules(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl)
        return Applier(contentRules: active.filter { $0.rule.scopeContent },
                       titleRules: active.filter { $0.rule.scopeTitle },
                       store: self)
    }

    /// 净化正文
    func applyContent(_ text: String, bookName: String, sourceName: String? = nil, sourceUrl: String? = nil) -> String {
        let active = activeRules(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl)
            .filter { $0.rule.scopeContent }
        return run(active, on: text)
    }

    /// 净化章节标题
    func applyTitle(_ title: String, bookName: String, sourceName: String? = nil, sourceUrl: String? = nil) -> String {
        let active = activeRules(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl)
            .filter { $0.rule.scopeTitle }
        return run(active, on: title)
    }
}
