import Foundation

// MARK: - 制作书源：极简 HTML 树（纯 Foundation，无 UIKit / SwiftSoup）
//
// 「制作书源」的启发式管线需要在 CI 的 swiftc 逻辑测试里跑（tools/source_maker_harness），
// 那里没有 SPM 依赖，因此这里自带一个容错 HTML 解析器：
// - 按字节扫描，标签名 / 属性名小写；
// - void 元素、script/style/textarea/title 原文、注释、<!DOCTYPE> 跳过；
// - 常见隐式闭合（li / dd / dt / p / tr / td / th / option），不匹配的结束标签忽略；
// - 常用实体解码（&nbsp; &amp; &#NNN; &#xHH; …）。
// 只为「找结构、出选择器」服务；App 内最终仍用真实规则引擎（SwiftSoup）复核。

final class SMNode {
    /// 元素名（小写）；文本节点为 "#text"；根为 "#root"
    let tag: String
    var attrs: [String: String]
    var children: [SMNode] = []
    weak var parent: SMNode?
    /// 文本节点内容（已解码实体）
    var text: String
    /// 文档序号（先序遍历位置，解析结束后赋值）
    var order: Int = 0

    init(tag: String, attrs: [String: String] = [:], text: String = "") {
        self.tag = tag
        self.attrs = attrs
        self.text = text
    }

    var isText: Bool { tag == "#text" }
    var isElement: Bool { !isText }

    var elementChildren: [SMNode] { children.filter { $0.isElement } }

    func attr(_ name: String) -> String { attrs[name] ?? "" }

    var id: String { attr("id").trimmingCharacters(in: .whitespaces) }

    var classes: [String] {
        attr("class").split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
    }

    /// 先序遍历所有后代元素（不含自身）
    func descendants() -> [SMNode] {
        var out: [SMNode] = []
        func walk(_ n: SMNode) {
            for c in n.children where c.isElement {
                out.append(c)
                walk(c)
            }
        }
        walk(self)
        return out
    }

    func descendants(tag t: String) -> [SMNode] { descendants().filter { $0.tag == t } }

    /// Jsoup getElementsByX / select 的作用域：自身（非根）+ 全部后代
    func scope() -> [SMNode] { tag == "#root" ? descendants() : [self] + descendants() }

    func descendants(class c: String) -> [SMNode] { descendants().filter { $0.classes.contains(c) } }

    func isAncestor(of node: SMNode) -> Bool {
        var p = node.parent
        while let x = p {
            if x === self { return true }
            p = x.parent
        }
        return false
    }

    /// 自身到根的祖先链（不含自身，近→远）
    var ancestors: [SMNode] {
        var out: [SMNode] = []
        var p = parent
        while let x = p, x.tag != "#root" {
            out.append(x)
            p = x.parent
        }
        return out
    }

    /// 等价 Jsoup text()：全部后代文本，空白折叠
    var textContent: String {
        var buf = ""
        func walk(_ n: SMNode) {
            for c in n.children {
                if c.isText { buf += c.text; buf += "" }
                else if c.tag == "script" || c.tag == "style" { continue }
                else {
                    if c.tag == "br" { buf += " " }
                    walk(c)
                    if SMHTML.blockTags.contains(c.tag) { buf += " " }
                }
            }
        }
        walk(self)
        return SMHTML.collapse(buf)
    }

    /// 自身直接文本（ownText）
    var ownText: String {
        SMHTML.collapse(children.filter { $0.isText }.map { $0.text }.joined(separator: " "))
    }

    /// 结构签名：标签 + 排序后的 class（用于判断「同构兄弟」）
    var signature: String {
        tag + "." + classes.sorted().joined(separator: ".")
    }

    /// 近似 outerHTML（AI 骨架 / 调试用）
    func outerHTML(maxText: Int = .max) -> String {
        if isText {
            let t = SMHTML.collapse(text)
            return t.count > maxText ? String(t.prefix(maxText)) + "…" : t
        }
        if tag == "#root" { return children.map { $0.outerHTML(maxText: maxText) }.joined() }
        var s = "<" + tag
        for k in attrs.keys.sorted() {
            let v = attrs[k] ?? ""
            s += v.isEmpty ? " \(k)" : " \(k)=\"\(v.replacingOccurrences(of: "\"", with: "&quot;"))\""
        }
        s += ">"
        if SMHTML.voidTags.contains(tag) { return s }
        s += children.map { $0.outerHTML(maxText: maxText) }.joined()
        s += "</\(tag)>"
        return s
    }
}

enum SMHTML {
    static let voidTags: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input",
                                        "link", "meta", "param", "source", "track", "wbr", "keygen"]
    static let rawTextTags: Set<String> = ["script", "style", "textarea", "title", "noscript"]
    static let blockTags: Set<String> = ["p", "div", "li", "dd", "dt", "dl", "ul", "ol", "tr", "td", "th",
                                         "table", "h1", "h2", "h3", "h4", "h5", "h6", "section",
                                         "article", "header", "footer", "form", "br", "option"]
    /// 打开这些元素时会隐式关闭一个未闭合的 <p>
    private static let closesP: Set<String> = ["p", "div", "ul", "ol", "dl", "table", "h1", "h2", "h3",
                                               "h4", "h5", "h6", "form", "section", "article", "header",
                                               "footer", "pre", "blockquote", "hr", "nav", "aside"]

    static func collapse(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var lastSpace = true
        for ch in s.unicodeScalars {
            let isWS = ch == " " || ch == "\n" || ch == "\t" || ch == "\r" || ch == "\u{000C}"
            if isWS {
                if !lastSpace { out.unicodeScalars.append(" ") }
                lastSpace = true
            } else {
                out.unicodeScalars.append(ch)
                lastSpace = false
            }
        }
        if out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    // MARK: 解析

    static func parse(_ html: String) -> SMNode {
        let root = SMNode(tag: "#root")
        let bytes = Array(html.utf8)
        let n = bytes.count
        var i = 0
        var stack: [SMNode] = [root]
        var textStart = 0

        func current() -> SMNode { stack[stack.count - 1] }

        func flushText(_ end: Int) {
            guard end > textStart else { return }
            let raw = String(decoding: bytes[textStart..<end], as: UTF8.self)
            let node = SMNode(tag: "#text", text: decodeEntities(raw))
            node.parent = current()
            current().children.append(node)
        }

        func lower(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b + 32 : b }
        func isNameChar(_ b: UInt8) -> Bool {
            (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) || b == 45 || b == 95 || b == 58
        }
        func isSpace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 13 || b == 12 }

        func find(_ pattern: [UInt8], from: Int, caseInsensitive: Bool = false) -> Int? {
            guard pattern.count > 0, from <= n - pattern.count else { return nil }
            var k = from
            while k <= n - pattern.count {
                var ok = true
                for j in 0..<pattern.count {
                    let a = caseInsensitive ? lower(bytes[k + j]) : bytes[k + j]
                    if a != pattern[j] { ok = false; break }
                }
                if ok { return k }
                k += 1
            }
            return nil
        }

        func closeTo(_ name: String, stopAt: Set<String>) {
            // 从栈顶向下找 name，遇到 stopAt 中的元素则放弃
            var k = stack.count - 1
            while k > 0 {
                let t = stack[k].tag
                if t == name { stack.removeSubrange(k...); return }
                if stopAt.contains(t) { return }
                k -= 1
            }
        }

        func implicitClose(for name: String) {
            switch name {
            case "li": closeTo("li", stopAt: ["ul", "ol", "div", "table"])
            case "dd", "dt":
                closeTo("dd", stopAt: ["dl", "div"])
                closeTo("dt", stopAt: ["dl", "div"])
            case "tr":
                closeTo("tr", stopAt: ["table", "tbody", "thead", "tfoot"])
            case "td", "th":
                closeTo("td", stopAt: ["tr", "table"])
                closeTo("th", stopAt: ["tr", "table"])
            case "option": closeTo("option", stopAt: ["select", "datalist"])
            case "tbody", "thead", "tfoot":
                closeTo("tbody", stopAt: ["table"]); closeTo("thead", stopAt: ["table"])
            default: break
            }
            if closesP.contains(name) { closeTo("p", stopAt: ["div", "td", "li", "dd", "section", "article", "body"]) }
        }

        while i < n {
            guard bytes[i] == 60 /* < */ else { i += 1; continue }
            // 注释
            if i + 3 < n, bytes[i + 1] == 33, bytes[i + 2] == 45, bytes[i + 3] == 45 {
                flushText(i)
                let end = find(Array("-->".utf8), from: i + 4) ?? n - 3
                i = end + 3
                textStart = i
                continue
            }
            // <!DOCTYPE / <?xml
            if i + 1 < n, bytes[i + 1] == 33 || bytes[i + 1] == 63 {
                flushText(i)
                var k = i + 2
                while k < n, bytes[k] != 62 { k += 1 }
                i = k + 1
                textStart = i
                continue
            }
            // 结束标签
            if i + 1 < n, bytes[i + 1] == 47 {
                var k = i + 2
                var name = [UInt8]()
                while k < n, isNameChar(bytes[k]) { name.append(lower(bytes[k])); k += 1 }
                if name.isEmpty { i += 1; continue }
                flushText(i)
                while k < n, bytes[k] != 62 { k += 1 }
                let tagName = String(decoding: name, as: UTF8.self)
                if let idx = stack.lastIndex(where: { $0.tag == tagName }), idx > 0 {
                    stack.removeSubrange(idx...)
                }
                i = k + 1
                textStart = i
                continue
            }
            // 开始标签
            var k = i + 1
            var name = [UInt8]()
            while k < n, isNameChar(bytes[k]) { name.append(lower(bytes[k])); k += 1 }
            guard !name.isEmpty, (name[0] >= 97 && name[0] <= 122) else { i += 1; continue }
            flushText(i)
            let tagName = String(decoding: name, as: UTF8.self)
            var attrs: [String: String] = [:]
            var selfClosing = false
            // 属性
            while k < n {
                while k < n, isSpace(bytes[k]) { k += 1 }
                if k >= n { break }
                if bytes[k] == 62 { k += 1; break }
                if bytes[k] == 47 { selfClosing = true; k += 1; continue }
                var an = [UInt8]()
                while k < n, !isSpace(bytes[k]), bytes[k] != 61, bytes[k] != 62, bytes[k] != 47 {
                    an.append(lower(bytes[k])); k += 1
                }
                if an.isEmpty { k += 1; continue }
                while k < n, isSpace(bytes[k]) { k += 1 }
                var value = ""
                if k < n, bytes[k] == 61 {
                    k += 1
                    while k < n, isSpace(bytes[k]) { k += 1 }
                    if k < n, bytes[k] == 34 || bytes[k] == 39 {
                        let q = bytes[k]
                        let start = k + 1
                        var e = start
                        while e < n, bytes[e] != q { e += 1 }
                        value = String(decoding: bytes[start..<min(e, n)], as: UTF8.self)
                        k = e + 1
                    } else {
                        let start = k
                        while k < n, !isSpace(bytes[k]), bytes[k] != 62 { k += 1 }
                        value = String(decoding: bytes[start..<k], as: UTF8.self)
                    }
                }
                let key = String(decoding: an, as: UTF8.self)
                if attrs[key] == nil { attrs[key] = decodeEntities(value) }
            }
            implicitClose(for: tagName)
            let node = SMNode(tag: tagName, attrs: attrs)
            node.parent = current()
            current().children.append(node)
            i = k
            textStart = i
            if voidTags.contains(tagName) || selfClosing && !rawTextTags.contains(tagName) {
                continue
            }
            if rawTextTags.contains(tagName) {
                let closePattern = Array("</\(tagName)".utf8)
                let end = find(closePattern, from: i, caseInsensitive: true) ?? n
                if end > i {
                    let raw = String(decoding: bytes[i..<end], as: UTF8.self)
                    let t = SMNode(tag: "#text", text: tagName == "title" || tagName == "textarea" ? decodeEntities(raw) : raw)
                    t.parent = node
                    node.children.append(t)
                }
                var e = end
                while e < n, bytes[e] != 62 { e += 1 }
                i = e + 1
                textStart = i
                continue
            }
            stack.append(node)
        }
        flushText(n)
        // 文档序号
        var counter = 0
        func number(_ x: SMNode) {
            x.order = counter
            counter += 1
            for c in x.children { number(c) }
        }
        number(root)
        return root
    }

    // MARK: 实体

    private static let named: [String: String] = [
        "nbsp": "\u{00A0}", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "emsp": "\u{2003}", "ensp": "\u{2002}", "thinsp": "\u{2009}", "middot": "·", "hellip": "…",
        "mdash": "—", "ndash": "–", "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’",
        "copy": "©", "reg": "®", "times": "×", "laquo": "«", "raquo": "»", "bull": "•",
    ]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var idx = s.startIndex
        while idx < s.endIndex {
            let ch = s[idx]
            if ch == "&", let semi = s[idx...].prefix(12).firstIndex(of: ";") {
                let body = String(s[s.index(after: idx)..<semi])
                var rep: String?
                if body.hasPrefix("#x") || body.hasPrefix("#X") {
                    if let v = UInt32(body.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) { rep = String(Character(u)) }
                } else if body.hasPrefix("#") {
                    if let v = UInt32(body.dropFirst()), let u = Unicode.Scalar(v) { rep = String(Character(u)) }
                } else {
                    rep = named[body.lowercased()]
                }
                if let rep {
                    out += rep
                    idx = s.index(after: semi)
                    continue
                }
            }
            out.append(ch)
            idx = s.index(after: idx)
        }
        return out
    }

    /// `<meta charset>` / `http-equiv` 声明的字符集（小写），无则 nil
    static func metaCharset(_ html: String) -> String? {
        let head = String(html.prefix(4096))
        guard let rx = try? NSRegularExpression(pattern: "charset\\s*=\\s*[\"']?\\s*([A-Za-z0-9_\\-]+)",
                                                options: .caseInsensitive) else { return nil }
        let ns = head as NSString
        guard let m = rx.firstMatch(in: head, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1)).lowercased()
    }
}

// MARK: - legado 默认语法子集求值（自检用）

/// 只覆盖制作书源会**生成**的写法：`class.X` / `id.X` / `tag.X` / `text.X` / `children` /
/// `tag[attr="v"]`，索引 `.N` `!N` `[N]` `[N:]` `[!N,M]`，抽取器 text / ownText / html /
/// textNodes / href / src / content / 任意属性，以及 `##正则##替换`。
/// App 内另用真实引擎复核（SourceMakerValidator），这里保证 CI 逻辑测试有闭环。
enum SMRuleEval {

    static func elements(_ rule: String, root: SMNode) -> [SMNode] {
        let parts = splitAt(stripReplace(rule).0)
        var current: [SMNode] = [root]
        for p in parts where !p.isEmpty {
            current = select(p, from: current)
        }
        return current
    }

    static func strings(_ rule: String, root: SMNode) -> [String] {
        let (body, replace) = stripReplace(rule)
        var parts = splitAt(body)
        var extractor = "text"
        if let last = parts.last, isExtractor(last) {
            extractor = last
            parts.removeLast()
        }
        var current: [SMNode] = [root]
        for p in parts where !p.isEmpty {
            current = select(p, from: current)
        }
        var out: [String] = []
        for e in current {
            var v = extract(e, extractor)
            if let (pattern, rep) = replace,
               let rx = try? NSRegularExpression(pattern: pattern, options: []) {
                let ns = v as NSString
                v = rx.stringByReplacingMatches(in: v, range: NSRange(location: 0, length: ns.length),
                                                withTemplate: rep)
            }
            v = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if !v.isEmpty { out.append(v) }
        }
        return out
    }

    static func string(_ rule: String, root: SMNode) -> String {
        strings(rule, root: root).joined(separator: "\n")
    }

    // MARK: 内部

    private static func stripReplace(_ rule: String) -> (String, (String, String)?) {
        guard let r = rule.range(of: "##") else { return (rule, nil) }
        let body = String(rule[..<r.lowerBound])
        let tail = String(rule[r.upperBound...])
        let pieces = tail.components(separatedBy: "##")
        return (body, (pieces[0], pieces.count > 1 ? pieces[1] : ""))
    }

    /// 按 `@` 切分（方括号 / 引号内不切）
    static func splitAt(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var depth = 0
        var quote: Character?
        for ch in s {
            if let q = quote {
                cur.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; cur.append(ch); continue }
            if ch == "[" || ch == "(" { depth += 1 }
            if ch == "]" || ch == ")" { depth -= 1 }
            if ch == "@" && depth == 0 {
                out.append(cur.trimmingCharacters(in: .whitespaces))
                cur = ""
                continue
            }
            cur.append(ch)
        }
        out.append(cur.trimmingCharacters(in: .whitespaces))
        return out
    }

    private static func isExtractor(_ s: String) -> Bool {
        if ["text", "owntext", "html", "all", "textnodes", "href", "src", "content", "value", "title", "alt"].contains(s.lowercased()) {
            return true
        }
        if s.hasPrefix("class.") || s.hasPrefix("id.") || s.hasPrefix("tag.") || s.hasPrefix("text.") || s == "children" {
            return false
        }
        return s.range(of: "^[A-Za-z][A-Za-z0-9_-]*$", options: .regularExpression) != nil
    }

    private static func extract(_ e: SMNode, _ ex: String) -> String {
        switch ex.lowercased() {
        case "text": return e.textContent
        case "owntext": return e.ownText
        case "html", "all": return e.children.map { $0.outerHTML() }.joined()
        case "textnodes":
            return e.children.filter { $0.isText }.map { SMHTML.collapse($0.text) }.filter { !$0.isEmpty }.joined(separator: "\n")
        default: return e.attr(ex.lowercased())
        }
    }

    private struct Index {
        var exclude = false
        var items: [(Int?, Int?)] = []   // 单点：(n, n)；区间：(start, end)
    }

    /// 段尾索引：`.N` / `!N` / `[...]`
    private static func splitIndex(_ seg: String) -> (String, Index?) {
        if seg.hasSuffix("]"), let open = seg.lastIndex(of: "[") {
            var inner = String(seg[seg.index(after: open)..<seg.index(before: seg.endIndex)])
            if !inner.isEmpty, inner.range(of: "^[!0-9:,\\- ]+$", options: .regularExpression) != nil {
                var idx = Index()
                if inner.hasPrefix("!") { idx.exclude = true; inner.removeFirst() }
                for p in inner.split(separator: ",") {
                    let t = p.trimmingCharacters(in: .whitespaces)
                    if t.contains(":") {
                        let ab = t.split(separator: ":", omittingEmptySubsequences: false)
                        idx.items.append((Int(ab[0]), ab.count > 1 ? Int(ab[1]) : nil))
                    } else if let v = Int(t) {
                        idx.items.append((v, v))
                    }
                }
                return (String(seg[..<open]), idx)
            }
        }
        if let m = seg.range(of: "[.!]-?[0-9]+$", options: .regularExpression) {
            let mark = seg[m.lowerBound]
            if let v = Int(seg[seg.index(after: m.lowerBound)...]) {
                var idx = Index()
                idx.exclude = mark == "!"
                idx.items = [(v, v)]
                return (String(seg[..<m.lowerBound]), idx)
            }
        }
        return (seg, nil)
    }

    private static func applyIndex(_ list: [SMNode], _ idx: Index?) -> [SMNode] {
        guard let idx else { return list }
        let n = list.count
        var picked = Set<Int>()
        var ordered: [Int] = []
        for (a, b) in idx.items {
            if a == b, let v = a {
                let p = v < 0 ? n + v : v
                if p >= 0 && p < n { if picked.insert(p).inserted { ordered.append(p) } }
            } else {
                var s = a ?? 0
                var e = b ?? (n - 1)
                if s < 0 { s += n }
                if e < 0 { e += n }
                if s <= e {
                    for p in max(0, s)...min(n - 1, max(0, e)) where p < n {
                        if picked.insert(p).inserted { ordered.append(p) }
                    }
                }
            }
        }
        if idx.exclude {
            return list.enumerated().filter { !picked.contains($0.offset) }.map { $0.element }
        }
        return ordered.map { list[$0] }
    }

    private static func select(_ seg: String, from: [SMNode]) -> [SMNode] {
        let (base, idx) = splitIndex(seg)
        var out: [SMNode] = []
        for root in from {
            var found: [SMNode]
            if base.isEmpty {
                found = [root]
            } else if base == "children" {
                found = root.elementChildren
            } else if base.hasPrefix("class.") {
                let names = base.dropFirst(6).split(separator: " ").map(String.init)
                found = root.scope().filter { e in names.allSatisfy { e.classes.contains($0) } }
            } else if base.hasPrefix("id.") {
                let v = String(base.dropFirst(3))
                found = root.scope().filter { $0.id == v }
            } else if base.hasPrefix("tag.") {
                let t = String(base.dropFirst(4)).lowercased()
                found = root.scope().filter { $0.tag == t }
            } else if base.hasPrefix("text.") {
                let v = String(base.dropFirst(5))
                found = root.scope().filter { $0.ownText.contains(v) }
            } else {
                found = cssSimple(base, root: root)
            }
            out.append(contentsOf: applyIndex(found, idx))
        }
        return out
    }

    /// `tag[attr="v"]` / `[attr=v]` / `tag.cls` / `#id`
    private static func cssSimple(_ sel: String, root: SMNode) -> [SMNode] {
        var tag = ""
        var attrName: String?
        var attrValue: String?
        var cls: String?
        var idv: String?
        var s = sel
        if let open = s.firstIndex(of: "["), let close = s.lastIndex(of: "]") {
            let inner = String(s[s.index(after: open)..<close])
            let kv = inner.split(separator: "=", maxSplits: 1).map(String.init)
            attrName = kv[0].trimmingCharacters(in: .whitespaces).lowercased()
            if kv.count > 1 {
                attrValue = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            }
            s = String(s[..<open])
        }
        if let h = s.firstIndex(of: "#") { idv = String(s[s.index(after: h)...]); s = String(s[..<h]) }
        if let d = s.firstIndex(of: ".") { cls = String(s[s.index(after: d)...]); s = String(s[..<d]) }
        tag = s.lowercased()
        return root.scope().filter { e in
            if !tag.isEmpty && e.tag != tag { return false }
            if let cls, !e.classes.contains(cls) { return false }
            if let idv, e.id != idv { return false }
            if let attrName {
                guard let v = e.attrs[attrName] else { return false }
                if let attrValue, v != attrValue { return false }
            }
            return true
        }
    }
}
