import Foundation

// MARK: - 发现分类：纯逻辑（Foundation only，进 tools/explore_kind_harness 逻辑测试）
//
// 对齐 legado-E（阅读Sigma）的发现分类 ExploreKind：
//   {"title":"…","url":"…","type":"url|text|button|toggle|select","action":"js","chars":[…],
//    "default":"…","viewName":"'别名'|js","style":{layout_flexGrow, layout_flexShrink, layout_alignSelf,
//    layout_flexBasisPercent, layout_wrapBefore, layout_justifySelf}}
// - url：点击进入书籍列表（url 为空 → 分组标题 / 纯文字标签）；
// - text：输入框，值写入 infoMap[title]，有 action 时防抖 600ms 执行；
// - button：点击执行 action（JS，绑定 infoMap / java / source，result = infoMap[title]）；
// - toggle：点击在 chars 间循环，值写入 infoMap[title]，显示「值+名」（justifySelf=right 时「名+值」）；
// - select：下拉选择 chars 之一，值写入 infoMap[title]；
// - viewName：`'别名'`（3–19 字符的单引号字面量）直接显示，否则当 JS 求值（绑定 infoMap）。
// 分类地址里的 `{{infoMap['关键词']}}` / `{{infoMap.get('排序')}}` 等由 AnalyzeUrl 的 JS 模板求值读到控件值。
// infoMap 按书源持久化（ExploreInfoMapStore）；JS 生成的分类文本按书源落盘缓存（ExploreDiskCache，默认 1 天）。

// MARK: 样式

/// legado FlexChildStyle（FlexboxLayout 子项参数）
struct ExploreFlexStyle: Codable, Hashable, Sendable {
    var flexGrow: Double = 0
    var flexShrink: Double = 1
    var alignSelf: String = "auto"
    /// 0~1（legado 写法）；>1 视为百分数（25 → 0.25）；≤0 为自动宽度
    var flexBasisPercent: Double = -1
    var wrapBefore: Bool = false
    /// legado-E 自定义：子项内部水平对齐（flex_start / center / flex_end / right）
    var justifySelf: String = "auto"

    static let `default` = ExploreFlexStyle()

    /// 归一化后的占比（0~1），nil 表示自动宽度
    var basisFraction: Double? {
        guard flexBasisPercent > 0 else { return nil }
        let f = flexBasisPercent > 1 ? flexBasisPercent / 100 : flexBasisPercent
        return min(1, f)
    }

    init() {}

    init(flexGrow: Double = 0, flexShrink: Double = 1, alignSelf: String = "auto",
         flexBasisPercent: Double = -1, wrapBefore: Bool = false, justifySelf: String = "auto") {
        self.flexGrow = flexGrow
        self.flexShrink = flexShrink
        self.alignSelf = alignSelf
        self.flexBasisPercent = flexBasisPercent
        self.wrapBefore = wrapBefore
        self.justifySelf = justifySelf
    }

    /// 从 JSON 字典宽松解析（数字可为字符串，布尔可为 "true" / 1）
    init(dictionary d: [String: Any]) {
        flexGrow = ExploreKindParser.doubleValue(d["layout_flexGrow"]) ?? 0
        flexShrink = ExploreKindParser.doubleValue(d["layout_flexShrink"]) ?? 1
        alignSelf = ExploreKindParser.stringValue(d["layout_alignSelf"]) ?? "auto"
        flexBasisPercent = ExploreKindParser.doubleValue(d["layout_flexBasisPercent"]) ?? -1
        wrapBefore = ExploreKindParser.boolValue(d["layout_wrapBefore"]) ?? false
        justifySelf = ExploreKindParser.stringValue(d["layout_justifySelf"]) ?? "auto"
    }
}

// MARK: 分类条目

/// 控件类型（legado ExploreKind.Type）
enum ExploreControlType: String, Codable, Hashable, Sendable {
    case url, text, button, toggle, select
}

/// 书源发现分类：对应 legado `ExploreKind`。
struct ExploreKind: Identifiable, Hashable, Codable, Sendable {
    /// 在分类列表中的序号（同名分类可能重复出现，序号保证 id 唯一）
    var index: Int
    var title: String
    /// 分类地址规则（交给 AnalyzeUrl：{{page}} / <a,b> / ,{选项} / JS 均支持）
    var url: String?
    var type: ExploreControlType = .url
    /// 控件动作（JS）
    var action: String?
    /// toggle / select 的选项（null 已滤掉）
    var chars: [String] = []
    /// toggle / select 的默认值（legado `default`）
    var defaultValue: String?
    /// 显示名：`'别名'` 字面量或 JS
    var viewName: String?
    /// 未写 style 时为 nil
    var style: ExploreFlexStyle?

    var id: Int { index }

    init(index: Int, title: String, url: String?, flexBasisPercent: Double? = nil) {
        self.index = index
        self.title = title
        self.url = url
        if let flexBasisPercent { self.style = ExploreFlexStyle(flexBasisPercent: flexBasisPercent) }
    }

    init(index: Int, title: String, url: String? = nil, type: ExploreControlType, action: String? = nil,
         chars: [String] = [], defaultValue: String? = nil, viewName: String? = nil, style: ExploreFlexStyle? = nil) {
        self.index = index
        self.title = title
        self.url = url
        self.type = type
        self.action = action
        self.chars = chars
        self.defaultValue = defaultValue
        self.viewName = viewName
        self.style = style
    }

    var resolvedStyle: ExploreFlexStyle { style ?? .default }

    /// legado style.layout_flexBasisPercent（兼容旧字段）
    var flexBasisPercent: Double? { style?.basisFraction }

    /// 可点击进入书籍列表
    var isNavigable: Bool {
        guard type == .url, let url else { return false }
        return !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 交互控件（输入框 / 按钮 / 开关 / 下拉）
    var isControl: Bool { type != .url }

    /// url 型但没有地址：分组标题或纯文字标签
    var isLabel: Bool { type == .url && !isNavigable }

    /// 是否独占一行（legado 用 flexBasisPercent=1 表示整行）
    var isFullWidth: Bool { (style?.basisFraction ?? 0) >= 0.95 }

    /// 是否作为分组标题（另起一段）：无样式，或样式为整行。显式窄宽度的无地址条目是行内文字标签。
    var isSectionHeader: Bool {
        guard isLabel else { return false }
        guard let style else { return true }
        if let f = style.basisFraction { return f >= 0.95 }
        return true
    }

    /// 实际选项（chars 为空时按 legado 给占位）
    var options: [String] { chars.isEmpty ? ["chars", "is null"] : chars }
}

/// 分组后的分类：标题（可为空）+ 条目
struct ExploreKindSection: Identifiable {
    let id: Int
    let title: String?
    let kinds: [ExploreKind]
}

// MARK: 分类解析

enum ExploreKindParser {

    /// 解析非 JS 的分类文本（JSON 数组或 `分类::地址` 列表）
    static func parse(_ text: String) -> [ExploreKind] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.hasPrefix("["), let kinds = parseJSONArray(trimmed) {
            return kinds
        }
        return parseLines(trimmed)
    }

    /// legado：`ruleStr.split("(&&|\n)+")`，每段按第一个 `::` 拆成「名称 / 地址」。
    /// 只取第一个 `::`，地址中再出现的 `::`（如 JS 里的写法）原样保留。
    static func parseLines(_ text: String) -> [ExploreKind] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "&&", with: "\n")
        var result: [ExploreKind] = []
        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let title: String
            let url: String?
            if let range = line.range(of: "::") {
                title = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let rest = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                url = rest.isEmpty ? nil : rest
            } else {
                title = line
                url = nil
            }
            guard !title.isEmpty || url != nil else { continue }
            result.append(ExploreKind(index: result.count, title: title, url: url))
        }
        return result
    }

    /// JSON 数组（宽松：允许 JSON5 写法、数字 / 布尔值强转字符串）。返回 nil 表示不是合法 JSON 数组
    static func parseJSONArray(_ text: String) -> [ExploreKind]? {
        let data = Data(text.utf8)
        var object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        #if canImport(Darwin)
        if object == nil {
            object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed, .json5Allowed])
        }
        #endif
        guard let array = object as? [Any] else { return nil }
        var result: [ExploreKind] = []
        for element in array {
            guard let dict = element as? [String: Any] else { continue }
            // 登录 UI 写法用 name，发现用 title：都认
            let title = stringValue(dict["title"]) ?? stringValue(dict["name"]) ?? ""
            var url = stringValue(dict["url"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            if url?.isEmpty == true { url = nil }
            let rawType = (stringValue(dict["type"]) ?? "url").trimmingCharacters(in: .whitespaces).lowercased()
            let type: ExploreControlType
            switch rawType {
            case "", "url": type = .url
            case "title", "header", "label": type = .url; url = nil
            default:
                guard let t = ExploreControlType(rawValue: rawType) else { continue }  // 未知控件跳过
                type = t
            }
            guard !title.isEmpty || url != nil || type != .url else { continue }
            var chars: [String] = []
            if let list = dict["chars"] as? [Any] {
                chars = list.compactMap { stringValue($0) }
            } else if let single = stringValue(dict["chars"]) {
                chars = [single]
            }
            var style: ExploreFlexStyle?
            if let s = dict["style"] as? [String: Any] { style = ExploreFlexStyle(dictionary: s) }
            var action = stringValue(dict["action"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            if action?.isEmpty == true { action = nil }
            var viewName = stringValue(dict["viewName"])
            if viewName?.isEmpty == true { viewName = nil }
            result.append(ExploreKind(index: result.count, title: title, url: url,
                                      type: type, action: action, chars: chars,
                                      defaultValue: stringValue(dict["default"]), viewName: viewName, style: style))
        }
        return result
    }

    /// 按分组标题切分为若干段：每个标题开启新段，标题前的条目归入无标题段
    static func sections(_ kinds: [ExploreKind]) -> [ExploreKindSection] {
        var sections: [ExploreKindSection] = []
        var currentTitle: String?
        var current: [ExploreKind] = []
        var hasHeader = false
        func flush() {
            if !current.isEmpty || (hasHeader && !(currentTitle ?? "").isEmpty) {
                sections.append(ExploreKindSection(id: sections.count, title: currentTitle, kinds: current))
            }
        }
        for kind in kinds {
            if kind.isSectionHeader {
                flush()
                currentTitle = kind.title
                hasHeader = true
                current = []
            } else {
                current.append(kind)
            }
        }
        flush()
        return sections
    }

    /// 是否需要弹性布局（有 style 或交互控件）；否则沿用自适应网格
    static func needsFlexLayout(_ kinds: [ExploreKind]) -> Bool {
        kinds.contains { $0.style != nil || $0.isControl }
    }

    /// 是否有可交互 / 可点击的条目
    static func hasUsableEntries(_ kinds: [ExploreKind]) -> Bool {
        kinds.contains { $0.isNavigable || $0.isControl }
    }

    // MARK: 宽松取值

    static func stringValue(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber:
            // NSNumber 可能是布尔
            if isBoolean(n) { return n.boolValue ? "true" : "false" }
            let d = n.doubleValue
            if d.isFinite, d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
            return n.stringValue
        default: return nil
        }
    }

    static func isBoolean(_ n: NSNumber) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(n) == CFBooleanGetTypeID()
        #else
        return String(cString: n.objCType) == "c" && (n.int8Value == 0 || n.int8Value == 1) && type(of: n) != NSNumber.self
        #endif
    }

    static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func boolValue(_ value: Any?) -> Bool? {
        switch value {
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no", "": return false
            default: return nil
            }
        default: return nil
        }
    }
}

// MARK: 控件取值逻辑

enum ExploreControlLogic {
    /// viewName 为 `'别名'`（总长 3–19，首尾单引号）时直接取字面量（legado 同规则，避免跑 JS）
    static func literalViewName(_ viewName: String?) -> String? {
        guard let v = viewName, (3...19).contains(v.count), v.first == "'", v.last == "'" else { return nil }
        let inner = String(v.dropFirst().dropLast())
        guard !inner.contains("'"), !inner.contains("\\") else { return nil }
        return inner
    }

    /// toggle / select 缺值时的初始值：default → 第一个选项（legado：infoMap 为空才写入）
    static func primedInfoMap(_ map: [String: String], kinds: [ExploreKind]) -> [String: String] {
        var out = map
        for k in kinds where k.type == .toggle || k.type == .select {
            if (out[k.title] ?? "").isEmpty, let v = k.defaultValue ?? k.options.first {
                out[k.title] = v
            }
        }
        return out
    }

    /// toggle 下一值（当前值不在选项里时从第一个开始）
    static func nextToggleValue(current: String?, options: [String]) -> String {
        guard !options.isEmpty else { return "" }
        guard let current, let i = options.firstIndex(of: current) else { return options[0] }
        return options[(i + 1) % options.count]
    }

    /// toggle 显示文字：默认「值+名」；justifySelf=right 时「名+值」
    static func toggleLabel(value: String, name: String, style: ExploreFlexStyle) -> String {
        style.justifySelf == "right" ? name + value : value + name
    }
}

// MARK: 弹性布局（FlexboxLayout 行折算）

struct ExploreFlexItem: Sendable {
    /// 自然宽度（文字 + 内边距）
    var intrinsicWidth: Double
    var style: ExploreFlexStyle
}

struct ExploreFlexFrame: Equatable, Sendable {
    var line: Int
    var x: Double
    var width: Double
}

enum ExploreFlexEngine {
    /// 把子项排成多行：flexBasisPercent 按容器宽度（扣掉间距）折算、wrapBefore 强制换行、
    /// 行内剩余空间按 flexGrow 分配，超宽按 flexShrink 收缩（单项最宽不超过容器）。
    static func layout(_ items: [ExploreFlexItem], containerWidth w: Double, spacing: Double) -> [ExploreFlexFrame] {
        guard w > 0 else { return items.enumerated().map { ExploreFlexFrame(line: $0.offset, x: 0, width: $0.element.intrinsicWidth) } }
        // ① 基准宽度
        let bases: [Double] = items.map { item in
            let raw: Double
            if let f = item.style.basisFraction {
                // 4 个 25% 恰好一行：按 (容器 + 间距) 折算再扣一个间距
                raw = f * (w + spacing) - spacing
            } else {
                raw = item.intrinsicWidth
            }
            return max(0, min(w, raw))
        }
        // ② 折行
        var lines: [[Int]] = []
        var current: [Int] = []
        var used = 0.0
        for (i, item) in items.enumerated() {
            let need = (current.isEmpty ? 0 : spacing) + bases[i]
            if !current.isEmpty && (item.style.wrapBefore || used + need > w + 0.5) {
                lines.append(current)
                current = []
                used = 0
            }
            used += (current.isEmpty ? 0 : spacing) + bases[i]
            current.append(i)
        }
        if !current.isEmpty { lines.append(current) }
        // ③ 行内伸缩
        var frames = [ExploreFlexFrame](repeating: ExploreFlexFrame(line: 0, x: 0, width: 0), count: items.count)
        for (lineIndex, line) in lines.enumerated() {
            var widths = line.map { bases[$0] }
            let total = widths.reduce(0, +) + spacing * Double(max(0, line.count - 1))
            let free = w - total
            if free > 0.5 {
                let grow = line.reduce(0.0) { $0 + max(0, items[$1].style.flexGrow) }
                if grow > 0 {
                    for (k, idx) in line.enumerated() {
                        widths[k] += free * max(0, items[idx].style.flexGrow) / grow
                    }
                }
            } else if free < -0.5 {
                let shrink = line.enumerated().reduce(0.0) { $0 + max(0, items[$1.element].style.flexShrink) * widths[$1.offset] }
                if shrink > 0 {
                    for (k, idx) in line.enumerated() {
                        let share = max(0, items[idx].style.flexShrink) * widths[k] / shrink
                        widths[k] = max(0, widths[k] + free * share)
                    }
                }
            }
            var x = 0.0
            for (k, idx) in line.enumerated() {
                let width = min(w, widths[k])
                frames[idx] = ExploreFlexFrame(line: lineIndex, x: x, width: width)
                x += width + spacing
            }
        }
        return frames
    }
}

// MARK: 磁盘缓存（分类文本 / 书籍列表首页）

enum ExploreCacheFreshness: Equatable { case fresh, stale, expired }

enum ExploreCacheKey {
    /// FNV-1a 64 位（稳定、跨平台），16 位十六进制
    static func hash(_ parts: [String]) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for (i, part) in parts.enumerated() {
            if i > 0 { h ^= 0xff; h = h &* 0x100000001b3 }
            for b in part.utf8 {
                h ^= UInt64(b)
                h = h &* 0x100000001b3
            }
        }
        return String(format: "%016llx", h)
    }

    /// 分类缓存键：书源地址 + exploreUrl + jsLib + header + 更新时间（书源一改即失效）
    static func kinds(sourceUrl: String, exploreUrl: String?, jsLib: String?, header: String?, lastUpdateTime: Int64) -> String {
        "k-" + hash([sourceUrl, exploreUrl ?? "", jsLib ?? "", header ?? "", String(lastUpdateTime)])
    }

    /// 书籍列表首页缓存键：书源 + 分类地址 + 控件值（infoMap 影响地址）
    static func books(sourceUrl: String, kindUrl: String, infoMap: [String: String], lastUpdateTime: Int64) -> String {
        let map = infoMap.keys.sorted().map { "\($0)=\(infoMap[$0] ?? "")" }.joined(separator: "\u{1}")
        return "b-" + hash([sourceUrl, kindUrl, map, String(lastUpdateTime)])
    }

    /// 新鲜度：ttl 内 fresh（直接用）；maxAge 内 stale（先显示再后台刷新）；更老 expired（丢弃）
    static func freshness(savedAt: Date, now: Date, ttl: TimeInterval, maxAge: TimeInterval) -> ExploreCacheFreshness {
        let age = now.timeIntervalSince(savedAt)
        if age < 0 { return .stale }  // 时钟回拨：当陈旧处理
        if age <= ttl { return .fresh }
        if age <= maxAge { return .stale }
        return .expired
    }
}

/// 发现缓存落盘：每个键一个小 JSON 文件 {savedAt, payload}。线程安全。
final class ExploreDiskCache: @unchecked Sendable {
    struct Entry: Codable {
        var savedAt: Date
        var payload: String
    }

    static let shared = ExploreDiskCache(directory: ExploreDiskCache.defaultDirectory())

    /// 分类：1 天内直接用；7 天内先显示再刷新
    static let kindsTTL: TimeInterval = 24 * 3600
    static let kindsMaxAge: TimeInterval = 7 * 24 * 3600
    /// 书籍列表首页：只作「先显示」，1 天内的才显示，随后总会刷新
    static let booksMaxAge: TimeInterval = 24 * 3600

    let directory: URL?
    private let lock = NSLock()
    private var didPrune = false

    init(directory: URL?) {
        self.directory = directory
    }

    static func defaultDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("explore-cache", isDirectory: true)
    }

    private func fileURL(_ key: String) -> URL? {
        let safe = key.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory?.appendingPathComponent(safe + ".json")
    }

    func read(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let url = fileURL(key), let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(Entry.self, from: data)
    }

    func write(_ key: String, payload: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let dir = directory, let url = fileURL(key) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(Entry(savedAt: now, payload: payload)) else { return }
        try? data.write(to: url, options: .atomic)
        if !didPrune {
            didPrune = true
            pruneLocked(olderThan: Self.kindsMaxAge, now: now)
        }
    }

    func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        if let url = fileURL(key) { try? FileManager.default.removeItem(at: url) }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        if let dir = directory { try? FileManager.default.removeItem(at: dir) }
    }

    /// 删掉超过 maxAge 的文件（按修改时间）
    func prune(olderThan maxAge: TimeInterval, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        pruneLocked(olderThan: maxAge, now: now)
    }

    private func pruneLocked(olderThan maxAge: TimeInterval, now: Date) {
        guard let dir = directory,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files where f.pathExtension == "json" {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(date) > maxAge { try? FileManager.default.removeItem(at: f) }
        }
    }
}

// MARK: infoMap 持久化

/// 发现控件值（legado InfoMap）按书源持久化：`infoMap.save(秒)` 给了时长则到期作废；
/// 界面上改控件值随即保存（legado 退出发现页时保存，这里更早，效果一致）。
final class ExploreInfoMapStore: @unchecked Sendable {
    struct Stored: Codable {
        var map: [String: String]
        var expiresAt: Date?
    }

    static let shared = ExploreInfoMapStore(fileURL: ExploreInfoMapStore.defaultFile())

    let fileURL: URL?
    private let lock = NSLock()
    private var storage: [String: Stored]?

    init(fileURL: URL?) {
        self.fileURL = fileURL
    }

    static func defaultFile() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("explore-infomap.json")
    }

    private func loadLocked() -> [String: Stored] {
        if let storage { return storage }
        var loaded: [String: Stored] = [:]
        if let fileURL, let data = try? Data(contentsOf: fileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            loaded = (try? decoder.decode([String: Stored].self, from: data)) ?? [:]
        }
        storage = loaded
        return loaded
    }

    private func flushLocked() {
        guard let fileURL, let storage else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        if let data = try? encoder.encode(storage) { try? data.write(to: fileURL, options: .atomic) }
    }

    func get(_ sourceUrl: String, now: Date = Date()) -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        guard let s = loadLocked()[sourceUrl] else { return [:] }
        if let exp = s.expiresAt, exp < now { return [:] }
        return s.map
    }

    /// - Parameter seconds: >0 时到期作废（legado `infoMap.save(秒)`）；nil / 0 为长期
    func set(_ map: [String: String], for sourceUrl: String, seconds: Int? = nil, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var all = loadLocked()
        if map.isEmpty {
            all.removeValue(forKey: sourceUrl)
        } else {
            let exp = (seconds ?? 0) > 0 ? now.addingTimeInterval(TimeInterval(seconds!)) : nil
            all[sourceUrl] = Stored(map: map, expiresAt: exp)
        }
        storage = all
        flushLocked()
    }
}

/// 一次 JS 求值结束后 infoMap 的状态（RuleEngine 读回）
struct ExploreInfoMapState: Equatable {
    var map: [String: String]
    /// infoMap.save(秒, need)：秒数
    var saveSeconds: Int = 0
    /// infoMap.save(…, false) 显式不保存 → false；save() → true；没调用 → nil
    var needSave: Bool?
    /// infoMap.saveNow() 当时的快照（最后一次）
    var savedNowSnapshot: [String: String]?

    /// 求值结束后应持久化的 map（nil = 不写）：
    /// saveNow 的快照总会写；save(…, false) 只写 saveNow 快照；其余按 byDefault 或 save() 决定是否写最终值
    func mapToPersist(original: [String: String], byDefault: Bool) -> [String: String]? {
        if needSave == false { return savedNowSnapshot }
        if needSave == true { return map }
        if byDefault && map != original { return map }
        return savedNowSnapshot
    }

    /// 从 RuleEngine `__lgInfoMapDump()` 的 JSON 解析
    static func decode(_ json: String) -> ExploreInfoMapState? {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func strMap(_ v: Any?) -> [String: String]? {
            guard let d = v as? [String: Any] else { return nil }
            var out: [String: String] = [:]
            for (k, val) in d {
                if val is NSNull { continue }
                out[k] = ExploreKindParser.stringValue(val) ?? String(describing: val)
            }
            return out
        }
        var s = ExploreInfoMapState(map: strMap(obj["map"]) ?? [:])
        s.saveSeconds = Int(ExploreKindParser.doubleValue(obj["seconds"]) ?? 0)
        if let n = obj["need"], !(n is NSNull) { s.needSave = ExploreKindParser.boolValue(n) }
        s.savedNowSnapshot = strMap(obj["snapshot"])
        return s
    }
}
