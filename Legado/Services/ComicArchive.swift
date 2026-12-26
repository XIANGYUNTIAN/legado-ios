import Foundation
import ImageIO
import UIKit
import ZIPFoundation

// MARK: - 本地漫画包读取（ZIPFoundation，按需读条目，不解压到磁盘）
//
// 旧 ZipArchive 会把整个文件读进内存（Data(contentsOf:)），几百 MB 的漫画包会被系统杀掉。
// 这里改用 ZIPFoundation：打开时只读中央目录，翻到哪页才解压哪页，单张图上限 32 MB。
// 参考：小浣熊阅读 Aminark/legado-ios（GPL-3.0）ComicArchiveBook / ComicArchiveImageStore，
// 本仓库同为 GPL-3.0；分章、自然排序、加密识别见 ComicArchiveIndex.swift。

struct ComicArchiveMetadata: Equatable {
    var title: String?
    var series: String?
    var author: String?
}

/// 已打开的漫画包。ZIPFoundation 的 Archive 内部持有 FILE*，非线程安全：
/// 只在 ComicArchiveStore（actor）里访问。
final class ComicArchive {
    let url: URL
    let chapters: [ComicChapterGroup]
    let metadata: ComicArchiveMetadata
    private let archive: Archive
    private let entries: [String: Entry]

    /// 打开并建立索引。加密 / 损坏 / 无图片分别抛出可读错误。
    init(url: URL, fallbackTitle: String) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ComicArchiveError.fileMissing }

        // 先读中央目录：识别加密与截断（ZIPFoundation 遇加密条目会静默停止迭代）
        let probe: ZipDirectoryProbe?
        do { probe = try ZipCentralDirectoryProbe.probe(url: url) } catch { throw ComicArchiveError.corrupt }
        guard let probe else { throw Self.isZipMagic(url) ? ComicArchiveError.corrupt : ComicArchiveError.notAZip }
        if probe.encryptedEntries > 0 { throw ComicArchiveError.encrypted }
        if probe.totalEntries > ComicArchiveIndex.maximumEntryCount { throw ComicArchiveError.tooManyEntries }

        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) } catch { throw ComicArchiveError.corrupt }

        var map: [String: Entry] = [:]
        var paths: [String] = []
        var comicInfo: Entry?
        var iterated = 0
        for entry in archive {
            iterated += 1
            if iterated > ComicArchiveIndex.maximumEntryCount { throw ComicArchiveError.tooManyEntries }
            guard entry.type == .file else { continue }
            let path = Self.decodedPath(entry)
            guard map[path] == nil else { continue }
            if comicInfo == nil,
               path.split(separator: "/").last.map({ $0.caseInsensitiveCompare("ComicInfo.xml") == .orderedSame }) == true {
                comicInfo = entry
            }
            guard ComicArchiveIndex.isComicImageEntry(path) else { continue }
            map[path] = entry
            paths.append(path)
        }
        // 迭代提前结束（中央目录项读不出来）= 损坏
        if !probe.isZip64, iterated < probe.totalEntries { throw ComicArchiveError.corrupt }

        var meta = ComicArchiveMetadata()
        if let comicInfo, comicInfo.uncompressedSize <= 2 * 1024 * 1024,
           let xml = try? Self.read(comicInfo, from: archive, limit: 2 * 1024 * 1024) {
            meta = ComicInfoParser.parse(xml)
        }
        let groups = ComicArchiveIndex.buildChapters(entryPaths: paths, fallbackTitle: fallbackTitle)
        guard !groups.isEmpty else { throw ComicArchiveError.noImages }

        self.url = url
        self.archive = archive
        self.entries = map
        self.chapters = groups
        self.metadata = meta
    }

    var pageCount: Int { chapters.reduce(0) { $0 + $1.entries.count } }

    func imageData(path: String) throws -> Data {
        guard let entry = entries[path] else { throw ComicArchiveError.missingEntry(path) }
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard entry.uncompressedSize <= UInt64(ComicArchiveIndex.maximumImageBytes) else {
            throw ComicArchiveError.imageTooLarge(name)
        }
        do {
            return try Self.read(entry, from: archive, limit: ComicArchiveIndex.maximumImageBytes)
        } catch let e as ComicArchiveError {
            throw e
        } catch {
            throw ComicArchiveError.corrupt
        }
    }

    // MARK: 内部

    /// 文件名编码：带 UTF-8 标志或本就是合法 UTF-8 → UTF-8；否则按 GB18030（Windows 中文压缩软件常见）；
    /// 再不行用 ZIPFoundation 默认（CP437）。解码结果同时作为条目键，读取时一致。
    private static func decodedPath(_ entry: Entry) -> String {
        let utf8 = entry.path(using: .utf8)
        if !utf8.isEmpty { return utf8 }
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let g = entry.path(using: gb)
        return g.isEmpty ? entry.path : g
    }

    private static func read(_ entry: Entry, from archive: Archive, limit: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(Int(min(entry.uncompressedSize, UInt64(limit))))
        _ = try archive.extract(entry, skipCRC32: false) { chunk in
            guard data.count + chunk.count <= limit else {
                throw ComicArchiveError.imageTooLarge(entry.path)
            }
            data.append(chunk)
        }
        return data
    }

    private static func isZipMagic(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 4)) ?? Data()
        return head.count == 4 && head[head.startIndex] == 0x50 && head[head.startIndex + 1] == 0x4B
    }

    /// 读文件头判断是否为 ZIP（导入 .zip 时决定走漫画还是旧的文本/EPUB 嗅探）
    static func looksLikeComicArchive(url: URL) -> Bool {
        guard let a = try? Archive(url: url, accessMode: .read) else { return false }
        var seen = 0
        for entry in a {
            seen += 1
            if seen > ComicArchiveIndex.maximumEntryCount { return false }
            if entry.type == .file, ComicArchiveIndex.isComicImageEntry(decodedPath(entry)) { return true }
        }
        return false
    }
}

// MARK: - ComicInfo.xml（可选元数据：Series / Title / Writer）

private final class ComicInfoParser: NSObject, XMLParserDelegate {
    private var meta = ComicArchiveMetadata()
    private var buffer = ""

    static func parse(_ data: Data) -> ComicArchiveMetadata {
        let p = ComicInfoParser()
        let x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        return p.meta
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        buffer = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { buffer += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let v = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        guard !v.isEmpty else { return }
        switch elementName.lowercased() {
        case "series": if meta.series == nil { meta.series = v }
        case "title": if meta.title == nil { meta.title = v }
        case "writer", "penciller": if meta.author == nil { meta.author = v }
        default: break
        }
    }
}

// MARK: - 打开的漫画包缓存 + 页图解码

/// 串行访问漫画包（Archive 非线程安全），最多保留 2 个已打开的包；
/// 解码用 ImageIO 按显示宽度下采样，避免 4000px 原图整张解码进内存。
actor ComicArchiveStore {
    static let shared = ComicArchiveStore()

    private var opened: [String: (archive: ComicArchive, used: UInt64)] = [:]
    private var tick: UInt64 = 0

    func archive(at url: URL, fallbackTitle: String) throws -> ComicArchive {
        tick &+= 1
        let key = url.standardizedFileURL.path
        if let hit = opened[key] {
            opened[key] = (hit.archive, tick)
            return hit.archive
        }
        let a = try ComicArchive(url: url, fallbackTitle: fallbackTitle)
        if opened.count >= 2, let oldest = opened.min(by: { $0.value.used < $1.value.used })?.key {
            opened.removeValue(forKey: oldest)
        }
        opened[key] = (a, tick)
        return a
    }

    /// 打开（或复用）并返回分章结果
    func chapters(at url: URL, fallbackTitle: String) throws -> [ComicChapterGroup] {
        try archive(at: url, fallbackTitle: fallbackTitle).chapters
    }

    /// 导入用：校验 + 取元数据 + 首页缩略图（PNG/JPEG 数据），不进缓存
    func inspect(url: URL, fallbackTitle: String) throws -> (chapters: [ComicChapterGroup], metadata: ComicArchiveMetadata, cover: UIImage?) {
        let a = try ComicArchive(url: url, fallbackTitle: fallbackTitle)
        var cover: UIImage?
        if let first = a.chapters.first?.entries.first, let data = try? a.imageData(path: first) {
            cover = ComicImageDecoder.thumbnail(data)
        }
        return (a.chapters, a.metadata, cover)
    }

    func close(url: URL) {
        opened.removeValue(forKey: url.standardizedFileURL.path)
    }

    /// 读一页并下采样解码。targetPixelWidth：显示宽度 × 屏幕倍率。
    func pageImage(url: URL, fallbackTitle: String, entry: String, targetPixelWidth: CGFloat) throws -> UIImage {
        let a = try archive(at: url, fallbackTitle: fallbackTitle)
        let data = try a.imageData(path: entry)
        guard let image = ComicImageDecoder.downsample(data, targetPixelWidth: targetPixelWidth) else {
            throw ComicArchiveError.missingEntry("\(entry)（图片无法解码）")
        }
        return image
    }
}

enum ComicImageDecoder {
    /// 单页解码后像素上限（约 64 MB RGBA）：长条漫按宽度缩放后仍可能很高
    private static let maxPixels: CGFloat = 16_000_000

    static func downsample(_ data: Data, targetPixelWidth: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary) else { return nil }
        var w: CGFloat = 0, h: CGFloat = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            w = CGFloat((props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0)
            h = CGFloat((props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0)
            // EXIF 旋转 5–8：宽高互换
            if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&w, &h) }
        }
        var maxSide: CGFloat
        if w > 0, h > 0 {
            var scale = min(1, max(targetPixelWidth, 320) / w)
            if w * h * scale * scale > maxPixels { scale = sqrt(maxPixels / (w * h)) }
            maxSide = max(w, h) * scale
        } else {
            maxSide = max(targetPixelWidth, 320) * 3
        }
        maxSide = max(1, maxSide.rounded())
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// 封面缩略图（导入时生成，书架用）
    static func thumbnail(_ data: Data, maxPixel: CGFloat = 480) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// 解码后的页图内存缓存（NSCache 自动在内存紧张时清空）
final class ComicPageImageCache {
    static let shared = ComicPageImageCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 30
    }

    func key(bookID: String, entry: String, width: CGFloat) -> NSString {
        "\(bookID)|\(Int(width))|\(entry)" as NSString
    }

    func image(for key: NSString) -> UIImage? { cache.object(forKey: key) }

    func store(_ image: UIImage, for key: NSString) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(image, forKey: key, cost: cost)
    }

    func removeAll() { cache.removeAllObjects() }
}
