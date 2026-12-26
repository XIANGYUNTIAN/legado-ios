import Foundation

/// 书架「检查更新」的判定规则（纯函数，tools/url_scheme_harness 里有测试）。
enum ShelfUpdateRule {
    /// 本次检查发现的新章节数：
    /// - 以前从未记录过章节数（nil / 0）：只记录基线，不算更新（避免第一次下拉全书架亮红点）
    /// - 章节数增加：差值
    /// - 章节数不变 / 减少：0（最新章标题格式在搜索列表、目录、替换净化后各不相同，
    ///   只凭标题变化判更新会误报，宁缺毋滥）
    static func newChapters(oldTotal: Int?, oldLatest: String?, newTotal: Int, newLatest: String?) -> Int {
        guard newTotal > 0 else { return 0 }
        guard let oldTotal, oldTotal > 0 else { return 0 }
        if newTotal > oldTotal { return newTotal - oldTotal }
        return 0
    }

    static func normalized(_ s: String?) -> String {
        (s ?? "").filter { !$0.isWhitespace && !$0.isPunctuation }
    }
}
