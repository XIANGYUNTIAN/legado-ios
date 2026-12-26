import Foundation
import UIKit
import CoreText

/// 按屏幕尺寸把章节文本切成多页（页 = 一屏）的引擎。
///
/// 用 Core Text `CTFramesetter` 循环切分：每页生成一个 frame，取可见字符范围 `NSRange`，
/// 直至文本切完。这样「左右翻页」翻的是**屏幕页**，章节内部多页，跨章自然衔接——
/// 而不是 v50/v51 的「一页 = 一章，翻页即翻章」。
///
/// 线程说明：所有方法在 UIKit 主线程调用（UIPageViewController 数据源 / 委托回调均主线程），
/// 故不做并发隔离；缓存按章下标索引，设置或尺寸变化时 `invalidate()` 全清重排。
final class ChapterPaginator {
    /// 每章分页缓存：chapterIndex → (文本长度, [NSRange])。
    /// 缓存以「章下标 + 文本长度」为键：正文是整章一次性写入的（网络章抓取后、本地章装载后），
    /// 若文本长度与缓存不符则重算，杜绝「改了字号/字距后仍返回旧分页」的陈旧缓存。
    private var cache: [Int: (textLength: Int, ranges: [NSRange])] = [:]
    /// 分页可用尺寸（内容区，已扣除页边距）
    var pageSize: CGSize = .zero
    /// 排版属性（字体/字号/字距/行距/颜色）
    var attributes: [NSAttributedString.Key: Any] = [:]

    /// 清空分页缓存（设置变化 / 尺寸变化时调用，触发重排）
    func invalidate() {
        cache.removeAll()
    }

    /// 某章的分页结果。文本未就绪或尺寸非法时返回空数组（调用方据此做占位/等待）。
    func pages(chapterIndex: Int, text: String?) -> [NSRange] {
        guard let text, !text.isEmpty,
              pageSize.width > 1, pageSize.height > 1 else { return [] }
        let len = (text as NSString).length
        if let cached = cache[chapterIndex], cached.textLength == len {
            return cached.ranges
        }
        let ranges = Self.paginate(text, pageSize: pageSize, attributes: attributes)
        cache[chapterIndex] = (len, ranges)
        return ranges
    }

    /// 核心分页：Core Text framesetter 循环，把整段文本按可用尺寸逐页切分。
    static func paginate(_ text: String, pageSize: CGSize,
                         attributes: [NSAttributedString.Key: Any]) -> [NSRange] {
        let attr = NSAttributedString(string: text, attributes: attributes)
        guard attr.length > 0, pageSize.width > 1, pageSize.height > 1 else { return [] }
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let path = CGPath(rect: CGRect(origin: .zero, size: pageSize), transform: nil)
        var ranges: [NSRange] = []
        var start = 0
        let total = attr.length
        // 防死循环：每页至少前进 1 个字符
        while start < total {
            let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(start, 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            if visible.length <= 0 {
                // 一页都放不下（极小尺寸）→ 兜底放一页
                if ranges.isEmpty { ranges.append(NSRange(location: start, length: total - start)) }
                break
            }
            ranges.append(NSRange(location: start, length: visible.length))
            start += visible.length
        }
        if ranges.isEmpty {
            ranges.append(NSRange(location: 0, length: total))
        }
        return ranges
    }

    /// 章内字符 offset → 页下标（offset 所在页；越界钳制）。
    static func pageIndex(for offset: Int, in ranges: [NSRange]) -> Int {
        guard !ranges.isEmpty else { return 0 }
        let target = max(0, offset)
        for i in 0..<ranges.count {
            if target < ranges[i].location + ranges[i].length { return i }
        }
        return ranges.count - 1
    }
}

/// 单页文本渲染视图：Core Text 直接绘制一个字符切片。
/// 内容区与分页 `pageSize` 对齐（用相同的 contentInsets），保证「所见即所分」。
final class CoreTextPageView: UIView {
    /// 本页显示的富文本（已按页 range 切好的子串）
    var attrString: NSAttributedString? {
        didSet { setNeedsDisplay() }
    }
    /// 内容内边距（与 ChapterPaginator 分页 pageSize 的扣除量一致）
    var contentInsets: UIEdgeInsets = UIEdgeInsets(top: 12, left: 20, bottom: 40, right: 20)

    override func draw(_ rect: CGRect) {
        guard let attr = attrString,
              let ctx = UIGraphicsGetCurrentContext() else { return }
        // Core Text 坐标系：翻转 Y，使 y 向下为正（UIKit 惯例）
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)

        // 内容区（翻转后 y 从底部起算：bottom 边距在 y 小端）
        let contentRect = CGRect(
            x: contentInsets.left,
            y: contentInsets.bottom,
            width: bounds.width - contentInsets.left - contentInsets.right,
            height: bounds.height - contentInsets.top - contentInsets.bottom
        )
        let path = CGPath(rect: contentRect, transform: nil)
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, attr.length), path, nil)
        CTFrameDraw(frame, ctx)
    }

    /// 点按位置（视图坐标，y 向下）→ 本页切片内的字符下标（UTF-16）。长按段落朗读 / 加书签用。
    /// 与 draw 用同一内容区与排版，命中最近的一行；不在任何行内时返回 nil。
    func characterIndex(at point: CGPoint) -> Int? {
        guard let attr = attrString, attr.length > 0 else { return nil }
        let contentRect = CGRect(
            x: contentInsets.left,
            y: contentInsets.bottom,
            width: bounds.width - contentInsets.left - contentInsets.right,
            height: bounds.height - contentInsets.top - contentInsets.bottom
        )
        guard contentRect.width > 0, contentRect.height > 0 else { return nil }
        let path = CGPath(rect: contentRect, transform: nil)
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, attr.length), path, nil)
        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return nil }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
        // Core Text 坐标：原点在左下，行原点相对 path 包围盒
        let flippedY = bounds.height - point.y
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (i, origin) in origins.enumerated() {
            let baseline = contentRect.minY + origin.y
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            _ = CTLineGetTypographicBounds(lines[i], &ascent, &descent, &leading)
            let top = baseline + ascent
            let bottom = baseline - descent
            let distance: CGFloat = flippedY > top ? flippedY - top : (flippedY < bottom ? bottom - flippedY : 0)
            if distance < bestDistance {
                bestDistance = distance
                best = i
            }
        }
        let line = lines[best]
        let x = point.x - contentRect.minX - origins[best].x
        let index = CTLineGetStringIndexForPosition(line, CGPoint(x: x, y: 0))
        guard index != kCFNotFound else { return nil }
        return min(max(index, 0), attr.length - 1)
    }
}
