import Foundation
import SwiftSoup
#if canImport(JavaScriptCore)
import JavaScriptCore

// MARK: - Jsoup JS 垫片（legado `Packages.org.jsoup.Jsoup` / `org.jsoup.Jsoup`）

/// legado 的 Rhino 引擎可以直接调用 Java 类，书源 JS 里大量出现：
///
/// ```js
/// var d = Packages.org.jsoup.Jsoup.parse(String(result));
/// var a = d.select('article a[href^=/video/]');
/// for (var i = 0; i < a.size(); i++) { var e = a.get(i); e.attr('href'); e.select('p').first().text(); }
/// ```
///
/// JavaScriptCore 里没有 `Packages.org`，旧实现直接 TypeError —— 而 JSContext 自定义了
/// exceptionHandler，异常被吞掉，最终只报「规则求值为空」（发现页「全部视频」等分类即此症状）。
/// 这里用 SwiftSoup 实现 Jsoup Document / Element / Elements 的常用子集：
/// 一个包装类同时承担 Element 与 Elements 两种语义（单元素 = 长度为 1 的列表），
/// 与 Jsoup 的行为保持一致：Elements.text() 以空格连接、attr() 取第一个有该属性的元素。
@objc protocol JsSoupExports: JSExport {
    func select(_ css: String) -> JsSoup
    func selectFirst(_ css: String) -> JsSoup?
    func first() -> JsSoup?
    func last() -> JsSoup?
    func get(_ index: Int) -> JsSoup?
    func eq(_ index: Int) -> JsSoup
    func size() -> Int
    func isEmpty() -> Bool
    func hasText() -> Bool
    func text() -> String
    func ownText() -> String
    func html() -> String
    func outerHtml() -> String
    func attr(_ name: String) -> String
    func hasAttr(_ name: String) -> Bool
    func absUrl(_ name: String) -> String
    func tagName() -> String
    func hasClass(_ name: String) -> Bool
    func children() -> JsSoup
    func parent() -> JsSoup?
    func nextElementSibling() -> JsSoup?
    func previousElementSibling() -> JsSoup?
    func getElementsByTag(_ tag: String) -> JsSoup
    func getElementsByClass(_ name: String) -> JsSoup
    func getElementById(_ id: String) -> JsSoup?
    func body() -> JsSoup?
    func head() -> JsSoup?
    func title() -> String
    func val() -> String
    func data() -> String
    func eachText() -> [String]
    func eachAttr(_ name: String) -> [String]
    func toArray() -> [JsSoup]
    func toString() -> String
    var length: Int { get }
}

final class JsSoup: NSObject, JsSoupExports {
    let elements: [Element]
    private let baseUri: String

    init(_ elements: [Element], baseUri: String = "") {
        self.elements = elements
        self.baseUri = baseUri
    }

    /// 解析 HTML 为「文档」包装（选择器作用于整个文档）
    static func parse(_ html: String, baseUri: String = "") -> JsSoup {
        if let doc = try? SwiftSoup.parse(html, baseUri) {
            return JsSoup([doc], baseUri: baseUri)
        }
        return JsSoup([], baseUri: baseUri)
    }

    private func wrap(_ list: [Element]) -> JsSoup { JsSoup(list, baseUri: baseUri) }
    private func wrapOne(_ e: Element?) -> JsSoup? { e.map { JsSoup([$0], baseUri: baseUri) } }

    func select(_ css: String) -> JsSoup {
        var out: [Element] = []
        var seen = Set<ObjectIdentifier>()
        for e in elements {
            guard let found = try? e.select(css) else { continue }
            for f in found.array() where seen.insert(ObjectIdentifier(f)).inserted {
                out.append(f)
            }
        }
        return wrap(out)
    }

    func selectFirst(_ css: String) -> JsSoup? { select(css).first() }
    func first() -> JsSoup? { wrapOne(elements.first) }
    func last() -> JsSoup? { wrapOne(elements.last) }

    func get(_ index: Int) -> JsSoup? {
        guard elements.indices.contains(index) else { return nil }
        return wrapOne(elements[index])
    }

    func eq(_ index: Int) -> JsSoup {
        let i = index < 0 ? elements.count + index : index
        return elements.indices.contains(i) ? wrap([elements[i]]) : wrap([])
    }

    func size() -> Int { elements.count }
    var length: Int { elements.count }
    func isEmpty() -> Bool { elements.isEmpty }
    func hasText() -> Bool { elements.contains { $0.hasText() } }

    func text() -> String {
        elements.compactMap { try? $0.text() }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    func ownText() -> String {
        elements.map { $0.ownText() }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    func html() -> String {
        elements.compactMap { try? $0.html() }.joined(separator: "\n")
    }

    func outerHtml() -> String {
        elements.compactMap { try? $0.outerHtml() }.joined(separator: "\n")
    }

    func attr(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.hasPrefix("abs:") {
            return absUrl(String(name.dropFirst(4)))
        }
        for e in elements where e.hasAttr(name) {
            return (try? e.attr(name)) ?? ""
        }
        return ""
    }

    func hasAttr(_ name: String) -> Bool { elements.contains { $0.hasAttr(name) } }

    func absUrl(_ name: String) -> String {
        for e in elements where e.hasAttr(name) {
            if let abs = try? e.absUrl(name), !abs.isEmpty { return abs }
            let raw = (try? e.attr(name)) ?? ""
            if let base = URL(string: baseUri), let u = URL(string: raw, relativeTo: base) {
                return u.absoluteString
            }
            return raw
        }
        return ""
    }

    func tagName() -> String { elements.first?.tagName() ?? "" }
    func hasClass(_ name: String) -> Bool { elements.contains { $0.hasClass(name) } }

    func children() -> JsSoup {
        wrap(elements.flatMap { $0.children().array() })
    }

    func parent() -> JsSoup? { wrapOne(elements.first?.parent() as? Element) }
    func nextElementSibling() -> JsSoup? { wrapOne(try? elements.first?.nextElementSibling()) }
    func previousElementSibling() -> JsSoup? { wrapOne(try? elements.first?.previousElementSibling()) }

    func getElementsByTag(_ tag: String) -> JsSoup {
        wrap(elements.flatMap { (try? $0.getElementsByTag(tag).array()) ?? [] })
    }

    func getElementsByClass(_ name: String) -> JsSoup {
        wrap(elements.flatMap { (try? $0.getElementsByClass(name).array()) ?? [] })
    }

    func getElementById(_ id: String) -> JsSoup? {
        for e in elements {
            if let hit = try? e.getElementById(id) { return wrapOne(hit) }
        }
        return nil
    }

    func body() -> JsSoup? {
        for e in elements {
            if let doc = e as? Document, let b = doc.body() { return wrapOne(b) }
        }
        return select("body").first()
    }

    func head() -> JsSoup? {
        for e in elements {
            if let doc = e as? Document, let h = doc.head() { return wrapOne(h) }
        }
        return select("head").first()
    }

    func title() -> String {
        for e in elements {
            if let doc = e as? Document, let t = try? doc.title() { return t }
        }
        return select("title").text()
    }

    func val() -> String {
        guard let e = elements.first else { return "" }
        return (try? e.val()) ?? ""
    }

    func data() -> String {
        elements.map { $0.data() }.joined(separator: "\n")
    }

    func eachText() -> [String] {
        elements.compactMap { try? $0.text() }.filter { !$0.isEmpty }
    }

    func eachAttr(_ name: String) -> [String] {
        elements.compactMap { $0.hasAttr(name) ? (try? $0.attr(name)) : nil }
    }

    func toArray() -> [JsSoup] { elements.map { JsSoup([$0], baseUri: baseUri) } }

    func toString() -> String {
        if elements.count == 1, let doc = elements.first as? Document {
            return (try? doc.outerHtml()) ?? ""
        }
        return outerHtml()
    }

    override var description: String { toString() }
}

/// `Packages.org.jsoup.Jsoup` 的工厂对象：parse / parseBodyFragment / clean（近似）
@objc protocol JsJsoupFactoryExports: JSExport {
    func parse(_ html: String) -> JsSoup
    func parseBodyFragment(_ html: String) -> JsSoup
    func clean(_ html: String) -> String
}

final class JsJsoupFactory: NSObject, JsJsoupFactoryExports {
    func parse(_ html: String) -> JsSoup { JsSoup.parse(html) }

    func parseBodyFragment(_ html: String) -> JsSoup {
        if let doc = try? SwiftSoup.parseBodyFragment(html) { return JsSoup([doc]) }
        return JsSoup([])
    }

    func clean(_ html: String) -> String {
        (try? SwiftSoup.parse(html).text()) ?? html
    }
}
#endif
