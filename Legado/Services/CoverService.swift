import Foundation
import UIKit

/// 书架封面服务：为每本书解析封面，优先级如下：
/// 1. 内存缓存（NSCache，有上限）→ 2. 书的封面文件（Documents/Covers/<id>.cover，真实封面才落盘）→
/// 3. 本地 EPUB / CBZ 内嵌封面 → 4. 已记录的远程封面地址（经 CoverImageCache 下载、校验、磁盘 LRU 缓存）→
/// 5. 本地自动生成封面（渐变底 + 书名/作者，只放内存，不落盘）。
///
/// 网络搜索封面（书源 / 封面规则 / 豆瓣）不在这里做，由 CoverAutoFetcher 在后台按设置、节流、
/// 失败 3 天重试的规则处理；拿到后 setCover(...) 并 bump 该书的 revision，BookCoverView 自动刷新。
///
/// 旧版把生成封面也写成 Covers/<id>.png，与真实封面分不清，导致「没封面的书永远不会再去找」。
/// 迁移：旧 .png 若尺寸正好是生成封面（300×420 的 1~3 倍）就删掉，否则改名为 .cover 继续用。
@MainActor
final class CoverService: ObservableObject {
    static let shared = CoverService()

    private let coversDir: URL
    /// 内存缓存：id → 封面图（真实或生成），按像素成本限额
    private let inMemory = NSCache<NSString, UIImage>()
    /// 当前内存里那张是生成封面的书
    private var generatedIDs = Set<String>()
    /// 在途请求：合并同 id 并发请求，避免重复打网络
    private var pending: [String: Task<(UIImage?, String?), Never>] = [:]
    /// 本次运行里远程地址下载失败过的书（不再反复请求，交给自动获取）
    private(set) var remoteFailedIDs = Set<String>()
    /// 每本书的封面版本：换封面 / 自动取到后 +1，BookCoverView 以它为 task id 重新加载
    @Published private(set) var revisions: [String: Int] = [:]

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        coversDir = docs.appendingPathComponent("Covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        inMemory.totalCostLimit = 32 * 1024 * 1024
        inMemory.countLimit = 300
    }

    private static let embeddedMissingKey = "cover.embeddedMissing"
    private static var embeddedMissing: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: embeddedMissingKey) ?? [])
    }

    func revision(for id: String) -> Int { revisions[id] ?? 0 }

    private func bump(_ id: String) { revisions[id, default: 0] += 1 }

    // MARK: - 主入口

    /// 取得某本书的封面。返回（封面图，远程地址）。远程地址非空表示来自网络，调用方可回填到 Book。
    func cover(for book: Book) async -> (UIImage?, String?) {
        if let img = inMemory.object(forKey: book.id as NSString) { return (img, book.coverRemoteURL) }
        if let img = loadRealCover(book) {
            inMemory.setObject(img, forKey: book.id as NSString, cost: CoverImageCache.cost(img))
            generatedIDs.remove(book.id)
            return (img, book.coverRemoteURL)
        }
        if let task = pending[book.id] { return await task.value }
        let task = Task<(UIImage?, String?), Never> { [weak self] in
            await self?.resolveLocalOrRemote(book) ?? (nil, nil)
        }
        pending[book.id] = task
        defer { pending.removeValue(forKey: book.id) }
        return await task.value
    }

    /// 这本书现在有没有真实封面（不是生成的）
    func hasRealCover(_ book: Book) -> Bool {
        if let _ = inMemory.object(forKey: book.id as NSString), !generatedIDs.contains(book.id) { return true }
        return FileManager.default.fileExists(atPath: coverPath(for: book.id).path) || legacyLooksReal(book)
    }

    /// 当前显示的是生成封面（自动获取的目标）
    func isShowingGenerated(_ id: String) -> Bool { generatedIDs.contains(id) }

    // MARK: - 解析顺序（不含网络搜索）

    private func resolveLocalOrRemote(_ book: Book) async -> (UIImage?, String?) {
        // 本地漫画包：第一页做封面
        if book.format == .cbz, let rel = book.fileRelativePath {
            let url = coversDir.deletingLastPathComponent().appendingPathComponent(rel)
            if let first = try? await ComicArchiveStore.shared.chapters(at: url, fallbackTitle: book.displayTitle).first?.entries.first,
               let img = try? await ComicArchiveStore.shared.pageImage(url: url, fallbackTitle: book.displayTitle,
                                                                      entry: first, targetPixelWidth: 480) {
                store(img, for: book.id)
                return (img, nil)
            }
        }
        // 本地 EPUB：书里自带的封面
        if book.format == .epub, let rel = book.fileRelativePath, !Self.embeddedMissing.contains(book.id) {
            let url = coversDir.deletingLastPathComponent().appendingPathComponent(rel)
            let img = await Task.detached(priority: .utility) { () -> UIImage? in
                guard let data = EPUBReader.coverImageData(from: url) else { return nil }
                return CoverImageCache.decode(data)
            }.value
            if let img {
                store(img, for: book.id)
                return (img, nil)
            }
            // 记住「这本 EPUB 没有内嵌封面」，下次启动不再整包读一遍
            var missing = Self.embeddedMissing
            missing.insert(book.id)
            UserDefaults.standard.set(Array(missing), forKey: Self.embeddedMissingKey)
        }
        // 已有远程地址：经图片缓存下载（校验是真图片）
        if let remote = book.coverRemoteURL, !remote.isEmpty, !remoteFailedIDs.contains(book.id) {
            let referer = book.sourceId.flatMap { $0.isEmpty ? nil : $0 }
            if let img = await CoverImageCache.shared.image(for: remote, referer: referer, timeout: 12) {
                store(img, for: book.id)
                return (img, remote)
            }
            remoteFailedIDs.insert(book.id)
        }
        // 兜底：生成封面，只放内存
        let gen = Self.generateCover(title: book.displayTitle, author: book.author)
        inMemory.setObject(gen, forKey: book.id as NSString, cost: CoverImageCache.cost(gen))
        generatedIDs.insert(book.id)
        return (gen, nil)
    }

    // MARK: - 本地生成封面

    /// 按书名哈希选色，画渐变底 + 书名 + 作者。逻辑尺寸 300x420（@2x/@3x 屏自动高清）。
    private static func generateCover(title: String, author: String) -> UIImage {
        let w: CGFloat = 300, h: CGFloat = 420
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: w, height: h))
        return renderer.image { _ in
            let stable = title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
            let hue = CGFloat(stable % 360) / 360.0
            let top = UIColor(hue: hue, saturation: 0.55, brightness: 0.42, alpha: 1)
            let bottom = UIColor(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1.0),
                                 saturation: 0.6, brightness: 0.2, alpha: 1)
            guard let ctx = UIGraphicsGetCurrentContext() else { return }
            let space = CGColorSpaceCreateDeviceRGB()
            var locations: [CGFloat] = [0, 1]
            let grad = CGGradient(colorsSpace: space,
                                 colors: [top.cgColor, bottom.cgColor] as CFArray,
                                 locations: &locations)!
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: h), options: [])
            // 标题（居中、自动换行）
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineBreakMode = .byWordWrapping
            let titleFont = UIFont.systemFont(ofSize: 30, weight: .bold)
            let titleStr = NSAttributedString(
                string: title,
                attributes: [.font: titleFont,
                             .foregroundColor: UIColor.white,
                             .paragraphStyle: para]
            )
            titleStr.draw(in: CGRect(x: 24, y: h * 0.26, width: w - 48, height: h * 0.42))
            // 作者
            let authorText = author.isEmpty ? "" : "\(author)"
            if !authorText.isEmpty {
                let authorStr = NSAttributedString(
                    string: authorText,
                    attributes: [.font: UIFont.systemFont(ofSize: 16, weight: .regular),
                                 .foregroundColor: UIColor(white: 0.88, alpha: 0.9),
                                 .paragraphStyle: para]
                )
                authorStr.draw(in: CGRect(x: 24, y: h - 72, width: w - 48, height: 40))
            }
        }
    }

    // MARK: - 缓存工具

    /// 导入时已拿到的封面（如漫画包首页）/ 自动获取 / 手动换封面：落盘并通知界面刷新
    func setCover(_ image: UIImage, for bookID: String) {
        store(image, for: bookID)
        remoteFailedIDs.remove(bookID)
        bump(bookID)
    }

    /// 删除这本书的封面文件与内存缓存（移出书架 / 恢复自动封面）
    func removeCover(for bookID: String) {
        try? FileManager.default.removeItem(at: coverPath(for: bookID))
        try? FileManager.default.removeItem(at: legacyPath(for: bookID))
        inMemory.removeObject(forKey: bookID as NSString)
        generatedIDs.remove(bookID)
        remoteFailedIDs.remove(bookID)
        bump(bookID)
    }

    /// 书名 / 作者改了：内存里的生成封面作废（下次按新书名重画），真实封面不动
    func invalidateGenerated(_ bookID: String) {
        guard generatedIDs.contains(bookID) else { return }
        inMemory.removeObject(forKey: bookID as NSString)
        generatedIDs.remove(bookID)
        bump(bookID)
    }

    /// 清掉某本书的「远程地址失败」标记（换封面后重新尝试）
    func clearRemoteFailure(_ bookID: String) { remoteFailedIDs.remove(bookID) }

    /// 删掉不在书架上的书留下的封面文件
    func pruneOrphans(keeping ids: Set<String>) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: coversDir, includingPropertiesForKeys: nil)) ?? [] {
            let id = f.deletingPathExtension().lastPathComponent
            if !ids.contains(id) { try? fm.removeItem(at: f) }
        }
    }

    private func coverPath(for id: String) -> URL {
        coversDir.appendingPathComponent("\(id).cover")
    }

    private func legacyPath(for id: String) -> URL {
        coversDir.appendingPathComponent("\(id).png")
    }

    /// 真实封面：先读 .cover；没有就看旧版 .png（生成封面删掉，真实封面改名迁移）
    private func loadRealCover(_ book: Book) -> UIImage? {
        if let data = try? Data(contentsOf: coverPath(for: book.id)), let img = UIImage(data: data) { return img }
        let legacy = legacyPath(for: book.id)
        guard let data = try? Data(contentsOf: legacy), let img = UIImage(data: data) else { return nil }
        let w = Double(img.size.width * img.scale), h = Double(img.size.height * img.scale)
        if CoverMatcher.looksLikeLegacyGeneratedCover(width: w, height: h) {
            try? FileManager.default.removeItem(at: legacy)
            return nil
        }
        try? FileManager.default.moveItem(at: legacy, to: coverPath(for: book.id))
        return img
    }

    private func legacyLooksReal(_ book: Book) -> Bool {
        loadRealCover(book) != nil
    }

    /// 落盘：长边 ≤ 720px 的 JPEG（单本几十 KB），并放入内存
    private func store(_ image: UIImage, for id: String) {
        inMemory.setObject(image, forKey: id as NSString, cost: CoverImageCache.cost(image))
        generatedIDs.remove(id)
        let resized: UIImage = {
            let px = max(image.size.width * image.scale, image.size.height * image.scale)
            guard px > CoverImageCache.maxPixel, let data = image.pngData() ?? image.jpegData(compressionQuality: 0.95),
                  let small = CoverImageCache.decode(data) else { return image }
            return small
        }()
        guard let data = resized.jpegData(compressionQuality: 0.85) else { return }
        try? data.write(to: coverPath(for: id), options: .atomic)
    }
}
