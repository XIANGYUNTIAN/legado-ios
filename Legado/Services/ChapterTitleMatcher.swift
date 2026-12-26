import Foundation

// MARK: - 换源进度对齐：按章节名定位
//
// 换源后两个书源的目录很少一一对应：有的多了「作品相关 / 请假条」，有的分卷、
// 有的标题写「第一百零五章 xxx」而另一边写「105.xxx」。只按下标继承会跳章或重读。
//
// 对齐顺序（命中即返回，同名多处时取离「预期位置」最近的一处）：
//   1. 规范化后全等（去空白 / 标点 / 全半角差异，忽略大小写）；
//   2. 「纯章节名」全等（去掉 第x章 / 105. 这类序号前缀与括号注记）；
//   3. 纯章节名相似（字符二元组 Dice ≥ 0.8，只在预期位置附近找）；
//   4. 章节序号相同（中文数字 / 阿拉伯数字都换算成整数），先附近后全局（全局须唯一）；
//   5. 都不中：按「旧下标 / 旧章节数」的比例换算到新目录（旧章节数未知时直接沿用下标）。
//
// 思路参考小浣熊阅读（Aminark/legado-ios，GPL-3.0）BookSourceSwitchService 中
// 对 Android BookHelp.getDurChapter 的移植；本文件为独立实现，只依赖 Foundation，
// 便于在 tools/title_align_harness 里用 swiftc 直接跑逻辑测试。

enum ChapterTitleMatcher {

    enum Method: String, Equatable {
        case exact      // 规范化标题全等
        case pureName   // 去序号后的章节名全等
        case fuzzy      // 章节名相似
        case number     // 章节序号相同
        case ratio      // 按比例换算（未能按标题确认）
        case empty      // 新目录为空
    }

    struct Alignment: Equatable {
        let index: Int
        let method: Method
        /// 是否按标题 / 序号确认到了同一章（false 表示只是按比例估算）
        var confirmed: Bool { method != .ratio && method != .empty }
    }

    /// 把旧进度对齐到新目录。
    /// - Parameters:
    ///   - oldTitle: 旧书源当前章标题（未知时传 nil，直接走比例）
    ///   - oldIndex: 旧书源当前章下标
    ///   - oldTotal: 旧目录章节数（未知传 nil）
    ///   - newTitles: 新目录标题
    ///   - isVolume: 新目录各项是否为卷标题（卷标题不作为落点）
    static func align(oldTitle: String?, oldIndex: Int, oldTotal: Int?,
                      newTitles: [String], isVolume: [Bool]? = nil) -> Alignment {
        let n = newTitles.count
        guard n > 0 else { return Alignment(index: 0, method: .empty) }
        let volume: (Int) -> Bool = { i in
            guard let isVolume, isVolume.indices.contains(i) else { return false }
            return isVolume[i]
        }
        let readable = (0..<n).filter { !volume($0) }
        let pool = readable.isEmpty ? Array(0..<n) : readable

        let safeOld = max(oldIndex, 0)
        let expected = expectedIndex(oldIndex: safeOld, oldTotal: oldTotal, newCount: n)
        // 附近窗口：覆盖「旧下标」与「比例位置」之间，再各扩 15 章（或 5%）
        let pad = max(15, n / 20)
        let lower = max(0, min(min(safeOld, n - 1), expected) - pad)
        let upper = min(n - 1, max(min(safeOld, n - 1), expected) + pad)
        let window = pool.filter { $0 >= lower && $0 <= upper }

        func nearest(_ indices: [Int]) -> Int? {
            indices.min { abs($0 - expected) < abs($1 - expected) }
        }

        let title = oldTitle ?? ""
        let key = normalized(title)
        if !key.isEmpty {
            // 1. 规范化全等（全局，取最近）
            if let i = nearest(pool.filter { normalized(newTitles[$0]) == key }) {
                return Alignment(index: i, method: .exact)
            }
            // 2. 纯章节名全等：附近优先，全局须唯一（「番外」之类重名不跨远跳）
            let pure = pureName(title)
            if pure.count >= 2 {
                if let i = nearest(window.filter { pureName(newTitles[$0]) == pure }) {
                    return Alignment(index: i, method: .pureName)
                }
                let global = pool.filter { pureName(newTitles[$0]) == pure }
                if global.count == 1 { return Alignment(index: global[0], method: .pureName) }
            }
            let number = chapterNumber(title)
            // 3. 纯章节名相似（只在附近）；序号都存在时要求序号一致，避免「第十章 重逢」配「第九章 重逢前夜」
            if pure.count >= 3 {
                var best: (index: Int, score: Double)? = nil
                for i in window {
                    let other = pureName(newTitles[i])
                    guard other.count >= 2 else { continue }
                    if let number, let otherNumber = chapterNumber(newTitles[i]), otherNumber != number { continue }
                    let s = similarity(pure, other)
                    guard s >= 0.8 else { continue }
                    if let b = best {
                        if s > b.score || (s == b.score && abs(i - expected) < abs(b.index - expected)) {
                            best = (i, s)
                        }
                    } else {
                        best = (i, s)
                    }
                }
                if let best { return Alignment(index: best.index, method: .fuzzy) }
            }
            // 4. 序号相同：附近取最近，否则全局唯一
            if let number, number > 0 {
                if let i = nearest(window.filter { chapterNumber(newTitles[$0]) == number }) {
                    return Alignment(index: i, method: .number)
                }
                let global = pool.filter { chapterNumber(newTitles[$0]) == number }
                if global.count == 1 { return Alignment(index: global[0], method: .number) }
            }
        }
        // 5. 比例回退：落在卷标题上时顺延到下一个可读章
        var idx = min(max(expected, 0), n - 1)
        if volume(idx) {
            if let next = pool.first(where: { $0 > idx }) { idx = next }
            else if let prev = pool.last(where: { $0 < idx }) { idx = prev }
        }
        return Alignment(index: idx, method: .ratio)
    }

    /// 比例位置：旧章节数已知且 > 1 时按比例换算，否则沿用旧下标（夹到新目录范围内）
    static func expectedIndex(oldIndex: Int, oldTotal: Int?, newCount: Int) -> Int {
        guard newCount > 0 else { return 0 }
        let old = max(oldIndex, 0)
        if let total = oldTotal, total > 1, newCount > 1 {
            let ratio = Double(min(old, total - 1)) / Double(total - 1)
            let scaled = Int((ratio * Double(newCount - 1)).rounded())
            return min(max(scaled, 0), newCount - 1)
        }
        return min(old, newCount - 1)
    }

    // MARK: - 规范化

    /// 全角转半角 + 去空白
    /// 只折叠全角 ASCII（！～ → !~、全角数字字母），不动「、。」等中文标点——
    /// 系统 fullwidthToHalfwidth 会把「、」变成半角片假名标点「､」，导致序号前缀识别失败。
    static func folded(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(u) || u.value == 0x3000 { continue }
            if (0xFF01...0xFF5E).contains(u.value), let h = Unicode.Scalar(u.value - 0xFEE0) {
                out.append(h)
            } else {
                out.append(u)
            }
        }
        return String(out)
    }

    /// 去空白 / 标点 / 符号，小写
    static func normalized(_ s: String) -> String {
        let f = folded(s)
        return String(f.unicodeScalars.filter {
            !CharacterSet.punctuationCharacters.contains($0) && !CharacterSet.symbols.contains($0)
        }).lowercased()
    }

    private static let numerals = "0-9零〇一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟"

    /// 去掉「第x章 / 第x节 / 105. / 105、 / (一)」等序号前缀和首尾括号注记，只留汉字字母数字
    static func pureName(_ s: String) -> String {
        var t = folded(s)
        // 卷名前缀：「第一卷 xxx 第三章 yyy」只比较章名
        t = t.replacingOccurrences(of: "^.*?第[\(numerals)]+[卷部篇集](?=.*第[\(numerals)]+[章节回话])", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "^.*?第[\(numerals)]+[章节回话]", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "^[\(numerals)]+[.、,，:：_\\-]", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "^[\\(（\\[【〔〖][^\\)）\\]】〕〗]*[\\)）\\]】〕〗]", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "[\\(（\\[【〔〖][^\\)）\\]】〕〗]*[\\)）\\]】〕〗]$", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "[^A-Za-z0-9\\p{Han}]", with: "", options: .regularExpression)
        // 纯数字的残余（「第105章」去前缀后可能为空，「105」本身）不当名字用
        if t.range(of: "^[0-9]*$", options: .regularExpression) != nil { return "" }
        return t.lowercased()
    }

    /// 字符二元组 Dice 系数（短串退化为字符集合 Jaccard）
    static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        let x = Array(a), y = Array(b)
        guard x.count >= 2, y.count >= 2 else {
            let sa = Set(x), sb = Set(y)
            let u = sa.union(sb).count
            return u == 0 ? 0 : Double(sa.intersection(sb).count) / Double(u)
        }
        var grams: [String: Int] = [:]
        for i in 0..<(x.count - 1) { grams[String(x[i...i + 1]), default: 0] += 1 }
        var hit = 0
        for i in 0..<(y.count - 1) {
            let g = String(y[i...i + 1])
            if let c = grams[g], c > 0 { hit += 1; grams[g] = c - 1 }
        }
        return 2.0 * Double(hit) / Double(x.count - 1 + y.count - 1)
    }

    /// 章节序号：「第一百零五章」「第105章」「105.标题」「105 标题」→ 105；无序号返回 nil
    static func chapterNumber(_ s: String) -> Int? {
        let t = folded(s)
        func capture(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
            let ns = t as NSString
            guard let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
        let raw = capture("第([\(numerals)]+)[章节回话]")
            ?? capture("^([0-9]+)(?:[.、,，:：_\\-]|[^0-9]|$)")
            ?? capture("^([零〇一二两三四五六七八九十百千万]+)[.、,，:：]")
        guard let raw else { return nil }
        return parseNumber(raw)
    }

    /// 阿拉伯数字或中文数字（含大写）→ 整数
    static func parseNumber(_ raw: String) -> Int? {
        if let v = Int(raw) { return v }
        let digits: [Character: Int] = [
            "零": 0, "〇": 0, "一": 1, "壹": 1, "二": 2, "两": 2, "贰": 2, "三": 3, "叁": 3,
            "四": 4, "肆": 4, "五": 5, "伍": 5, "六": 6, "陆": 6, "七": 7, "柒": 7,
            "八": 8, "捌": 8, "九": 9, "玖": 9
        ]
        let units: [Character: Int] = ["十": 10, "拾": 10, "百": 100, "佰": 100, "千": 1000, "仟": 1000]
        var total = 0      // 万以上
        var section = 0    // 万以内已结算部分
        var number = 0     // 当前待乘单位的数字
        for ch in raw {
            // 注意：Character.wholeNumberValue 对「十 / 百 / 万」也返回数值，只能用于 ASCII 数字
            if let d = digits[ch] ?? (ch.isASCII ? ch.wholeNumberValue : nil) {
                number = number * 10 + d
                if number > 1_000_000 { return nil }
            } else if let u = units[ch] {
                section += (number == 0 ? 1 : number) * u
                number = 0
            } else if ch == "万" {
                total += (section + number) * 10_000
                section = 0
                number = 0
            } else {
                return nil
            }
        }
        return total + section + number
    }
}
