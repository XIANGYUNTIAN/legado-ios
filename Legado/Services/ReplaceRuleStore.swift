import Foundation
import SwiftUI

/// 替换净化规则存储（Documents/replace_rules.json），并负责对正文 / 标题执行替换。
///
/// 执行顺序按 `order` 升序（与 legado 一致）；总开关关闭时一律原样返回。
final class ReplaceRuleStore: ObservableObject {
    static let shared = ReplaceRuleStore()

    @Published private(set) var rules: [ReplaceRule] = []
    @Published var isGloballyEnabled: Bool {
        didSet { UserDefaults.standard.set(isGloballyEnabled, forKey: Self.enabledKey) }
    }

    private static let enabledKey = "replaceRules.enabled"
    private let fileURL: URL
    private let lock = NSLock()
    /// 执行时读取的快照，避免后台线程直接读 @Published
    private var snapshot: [ReplaceRule] = []

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = documents.appendingPathComponent("replace_rules.json")
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            isGloballyEnabled = true
        } else {
            isGloballyEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([ReplaceRule].self, from: data) {
            rules = decoded.sorted { $0.order < $1.order }
        }
        updateSnapshot()
    }

    private func updateSnapshot() {
        lock.lock()
        snapshot = rules.filter { $0.isEnabled }.sorted { $0.order < $1.order }
        lock.unlock()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(rules) {
            try? data.write(to: fileURL, options: .atomic)
        }
        updateSnapshot()
    }

    // MARK: - 增删改

    /// 导入规则 JSON（单对象或数组），按 id 去重更新；返回导入条数
    @discardableResult
    func importRules(from text: String) throws -> Int {
        let imported = try ReplaceRule.decode(from: text).filter { !$0.pattern.isEmpty }
        guard !imported.isEmpty else {
            throw RuleError.invalidSource("解析到内容但没有有效的替换规则（缺少 pattern）")
        }
        var nextOrder = (rules.map(\.order).max() ?? 0) + 1
        for var rule in imported {
            if let index = rules.firstIndex(where: { $0.id == rule.id }) {
                rules[index] = rule
            } else {
                if rule.order == 0 {
                    rule.order = nextOrder
                    nextOrder += 1
                }
                rules.append(rule)
            }
        }
        rules.sort { $0.order < $1.order }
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
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            if rule.order == 0 { rule.order = (rules.map(\.order).max() ?? 0) + 1 }
            rules.append(rule)
        }
        rules.sort { $0.order < $1.order }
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

    // MARK: - 执行

    private func activeRules(bookName: String, sourceName: String?, sourceUrl: String?) -> [ReplaceRule] {
        guard isGloballyEnabled else { return [] }
        lock.lock()
        let current = snapshot
        lock.unlock()
        return current.filter { $0.applies(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl) }
    }

    /// 净化正文
    func applyContent(_ text: String, bookName: String, sourceName: String? = nil, sourceUrl: String? = nil) -> String {
        var output = text
        for rule in activeRules(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl) where rule.scopeContent {
            output = rule.apply(to: output)
        }
        return output
    }

    /// 净化章节标题
    func applyTitle(_ title: String, bookName: String, sourceName: String? = nil, sourceUrl: String? = nil) -> String {
        var output = title
        for rule in activeRules(bookName: bookName, sourceName: sourceName, sourceUrl: sourceUrl) where rule.scopeTitle {
            output = rule.apply(to: output)
        }
        return output
    }
}
