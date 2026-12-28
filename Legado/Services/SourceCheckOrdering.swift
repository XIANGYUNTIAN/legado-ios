import Foundation

/// 书源校验结果排序（纯逻辑，tools/source_check_harness 覆盖）
enum SourceCheckSort: String, CaseIterable, Identifiable {
    case problem = "问题优先"
    case speed = "响应最快"
    case original = "原顺序"
    var id: String { rawValue }
}

enum SourceCheckOrdering {
    /// 单个书源的检测情况（与 SourceCheckState 对应的轻量值，便于脱离 UI 测试）
    enum Status: Equatable { case ok, failed, unknown, cancelled, pending }

    /// - problem：失效 → 重复 → 无法检测 → 已停止 → 可用 → 待检测
    /// - speed：可用按耗时升序 → 无法检测 / 已停止 / 待检测 → 失效（失效多为超时，放最后）；重复源按自身状态参与排序
    /// - original：保持原顺序
    /// 同级保持原顺序（稳定）
    static func order(ids: [String], status: [String: Status], ms: [String: Int],
                      duplicates: Set<String>, mode: SourceCheckSort) -> [String] {
        guard mode != .original else { return ids }
        func key(_ id: String) -> (Int, Int) {
            let st = status[id] ?? .pending
            switch mode {
            case .problem:
                if st == .failed { return (0, 0) }
                if duplicates.contains(id) { return (1, 0) }
                switch st {
                case .unknown: return (2, 0)
                case .cancelled: return (3, 0)
                case .ok: return (4, 0)
                default: return (5, 0)
                }
            case .speed:
                switch st {
                case .ok: return (0, max(0, ms[id] ?? Int.max))
                case .unknown, .cancelled, .pending: return (1, 0)
                case .failed: return (2, 0)
                }
            case .original:
                return (0, 0)
            }
        }
        return ids.enumerated().sorted { a, b in
            let ka = key(a.element), kb = key(b.element)
            if ka != kb { return ka < kb }
            return a.offset < b.offset
        }.map { $0.element }
    }

    /// 耗时文案：< 1 秒显示 ms，否则保留一位小数的秒
    static func msText(_ ms: Int) -> String {
        if ms < 1000 { return "\(max(0, ms)) ms" }
        return String(format: "%.1f s", Double(ms) / 1000)
    }
}
