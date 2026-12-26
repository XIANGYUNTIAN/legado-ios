import Foundation

// MARK: - 本地漫画包（CBZ / ZIP）纯逻辑部分
//
// 这里只放与解压库无关、可在 tools/comic_archive_harness 单独编译测试的逻辑：
// 条目过滤、自然排序、按顶层文件夹分章、中央目录加密探测。
// 真正读条目的 ComicArchive（ZIPFoundation）在 ComicArchive.swift。
//
// 参考：小浣熊阅读 Aminark/legado-ios（GPL-3.0）Sources/LegadoCore/LocalBook/ComicArchiveBook.swift
// 的条目过滤（__MACOSX / ._ / .DS_Store / Thumbs.db、安全路径）与「去掉多余单一根目录」思路；
// 本仓库同为 GPL-3.0。分章规则按本仓库需求改为「顶层文件夹 = 一话」。

/// 漫画包错误：导入与阅读时给出可读提示
enum ComicArchiveError: LocalizedError, Equatable {
    case notAZip
    case corrupt
    case encrypted
    case noImages
    case tooManyEntries
    case imageTooLarge(String)
    case missingEntry(String)
    case fileMissing

    var errorDescription: String? {
        switch self {
        case .notAZip: return "不是有效的 ZIP / CBZ 漫画包"
        case .corrupt: return "漫画包已损坏或不完整（中央目录读取失败），请重新下载后再导入"
        case .encrypted: return "漫画包已加密（设置了密码），暂不支持读取，请解密后重新打包为 ZIP / CBZ"
        case .noImages: return "压缩包里没有可阅读的图片（支持 JPG / PNG / WEBP / GIF / HEIC）"
        case .tooManyEntries: return "压缩包条目过多（超过 50000 个），无法安全读取"
        case .imageTooLarge(let name): return "图片过大（超过 32 MB），已跳过：\(name)"
        case .missingEntry(let name): return "漫画包中找不到图片：\(name)"
        case .fileMissing: return "漫画文件不存在（可能已被删除），请重新导入"
        }
    }
}

/// 一话：标题 + 该话图片条目路径（已自然排序）
struct ComicChapterGroup: Equatable {
    var title: String
    var entries: [String]
}

enum ComicArchiveIndex {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic", "heif"]
    static let maximumEntryCount = 50_000
    static let maximumImageBytes = 32 * 1024 * 1024
    /// 顶层散图（与文件夹并存时）归入的章节名
    static let looseImagesTitle = "卷首"

    // MARK: 过滤

    /// 路径安全：拒绝绝对路径、反斜杠、NUL、空段、. / ..（防目录穿越）
    static func isSafePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// 系统垃圾 / 隐藏条目：__MACOSX、任一段以 . 开头（._xx、.DS_Store、隐藏目录）、Thumbs.db
    static func isIgnored(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        if parts.contains(where: { $0 == "__MACOSX" || $0.hasPrefix(".") }) { return true }
        if let last = parts.last, last.caseInsensitiveCompare("Thumbs.db") == .orderedSame { return true }
        return false
    }

    static func isImageName(_ path: String) -> Bool {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        return imageExtensions.contains(ext)
    }

    /// 可作为漫画页的条目（目录条目以 / 结尾，自然被 isSafePath 的空段规则挡掉）
    static func isComicImageEntry(_ path: String) -> Bool {
        isSafePath(path) && !isIgnored(path) && isImageName(path)
    }

    // MARK: 自然排序

    /// 全角数字转半角，便于「第１０话」按数值排序
    private static func normalizeDigits(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if u.value >= 0xFF10 && u.value <= 0xFF19, let a = Unicode.Scalar(u.value - 0xFF10 + 0x30) {
                out.append(a)
            } else {
                out.append(u)
            }
        }
        return String(out)
    }

    private enum Token { case number(String), text(String) }

    private static func tokens(_ s: String) -> [Token] {
        var result: [Token] = []
        var buf = ""
        var inDigits = false
        for ch in normalizeDigits(s) {
            let isDigit = ch.isASCII && ch.isNumber
            if buf.isEmpty {
                inDigits = isDigit
            } else if isDigit != inDigits {
                result.append(inDigits ? .number(buf) : .text(buf))
                buf = ""
                inDigits = isDigit
            }
            buf.append(ch)
        }
        if !buf.isEmpty { result.append(inDigits ? .number(buf) : .text(buf)) }
        return result
    }

    /// 单段名字的自然比较：数字段按数值，文本段忽略大小写；完全相同时按原串兜底保证全序
    static func naturalCompare(_ a: String, _ b: String) -> ComparisonResult {
        let ta = tokens(a), tb = tokens(b)
        var i = 0
        while i < ta.count && i < tb.count {
            switch (ta[i], tb[i]) {
            case let (.number(x), .number(y)):
                let xs = x.drop { $0 == "0" }, ys = y.drop { $0 == "0" }
                if xs.count != ys.count { return xs.count < ys.count ? .orderedAscending : .orderedDescending }
                if xs != ys { return xs < ys ? .orderedAscending : .orderedDescending }
                // 数值相同：前导零少者在前（1 < 01 < 001）
                if x.count != y.count { return x.count < y.count ? .orderedAscending : .orderedDescending }
            case let (.text(x), .text(y)):
                let lx = x.lowercased(), ly = y.lowercased()
                if lx != ly { return lx < ly ? .orderedAscending : .orderedDescending }
            case (.number, .text):
                return .orderedAscending
            case (.text, .number):
                return .orderedDescending
            }
            i += 1
        }
        if ta.count != tb.count { return ta.count < tb.count ? .orderedAscending : .orderedDescending }
        if a == b { return .orderedSame }
        return a < b ? .orderedAscending : .orderedDescending
    }

    /// 路径自然比较：逐段比较（目录段先于文件名）
    static func naturalPathLess(_ a: String, _ b: String) -> Bool {
        let pa = a.split(separator: "/").map(String.init)
        let pb = b.split(separator: "/").map(String.init)
        var i = 0
        while i < pa.count && i < pb.count {
            let r = naturalCompare(pa[i], pb[i])
            if r != .orderedSame { return r == .orderedAscending }
            i += 1
        }
        return pa.count < pb.count
    }

    // MARK: 分章

    /// 由全部条目路径（未过滤）生成章节：
    /// 1. 过滤出漫画图片；
    /// 2. 所有图片都在同一个根目录下时逐层剥掉（「漫画名/第1话/001.jpg」→「第1话/001.jpg」）；
    /// 3. 存在顶层文件夹 → 每个顶层文件夹一话（文件夹名自然排序），顶层散图归入「卷首」放最前；
    ///    否则整包一话，标题用 fallbackTitle。
    static func buildChapters(entryPaths: [String], fallbackTitle: String) -> [ComicChapterGroup] {
        let images = entryPaths.filter(isComicImageEntry)
        guard !images.isEmpty else { return [] }

        var split = images.map { (full: $0, parts: $0.split(separator: "/").map(String.init)) }
        while split.allSatisfy({ $0.parts.count >= 2 }),
              let first = split.first?.parts.first,
              split.allSatisfy({ $0.parts.first == first }) {
            split = split.map { (full: $0.full, parts: Array($0.parts.dropFirst())) }
        }

        let hasFolders = split.contains { $0.parts.count >= 2 }
        let title = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasFolders else {
            let pages = split.sorted { naturalPathLess($0.parts.joined(separator: "/"), $1.parts.joined(separator: "/")) }
            return [ComicChapterGroup(title: title.isEmpty ? "全一话" : title, entries: pages.map { $0.full })]
        }

        var loose: [(full: String, rel: String)] = []
        var byFolder: [String: [(full: String, rel: String)]] = [:]
        for item in split {
            if item.parts.count == 1 {
                loose.append((full: item.full, rel: item.parts[0]))
            } else {
                byFolder[item.parts[0], default: []]
                    .append((full: item.full, rel: item.parts.dropFirst().joined(separator: "/")))
            }
        }
        var groups: [ComicChapterGroup] = []
        if !loose.isEmpty {
            let sorted = loose.sorted { naturalPathLess($0.rel, $1.rel) }
            groups.append(ComicChapterGroup(title: looseImagesTitle, entries: sorted.map { $0.full }))
        }
        for folder in byFolder.keys.sorted(by: { naturalCompare($0, $1) == .orderedAscending }) {
            let sorted = (byFolder[folder] ?? []).sorted { naturalPathLess($0.rel, $1.rel) }
            groups.append(ComicChapterGroup(title: folder, entries: sorted.map { $0.full }))
        }
        return groups
    }
}

// MARK: - 中央目录探测（加密 / 截断识别）
//
// ZIPFoundation 遇到加密条目时迭代器直接返回 nil（静默停止），无法区分「加密」与「损坏」。
// 这里只读文件尾部与中央目录（通常几十 KB），按通用位标志 bit0 统计加密条目，
// 让导入时能明确提示「已加密」。

struct ZipDirectoryProbe: Equatable {
    var totalEntries: Int
    var encryptedEntries: Int
    var isZip64: Bool
}

enum ZipCentralDirectoryProbe {
    private static func le16(_ d: [UInt8], _ i: Int) -> Int { Int(d[i]) | (Int(d[i + 1]) << 8) }
    private static func le32(_ d: [UInt8], _ i: Int) -> UInt64 {
        UInt64(d[i]) | (UInt64(d[i + 1]) << 8) | (UInt64(d[i + 2]) << 16) | (UInt64(d[i + 3]) << 24)
    }

    /// 在文件尾部数据中定位 EOCD（PK\x05\x06），返回（中央目录偏移、大小、条目数、是否 ZIP64 占位）
    static func locateEOCD(tail: Data) -> (cdOffset: UInt64, cdSize: UInt64, entries: Int, zip64: Bool)? {
        let d = [UInt8](tail)
        guard d.count >= 22 else { return nil }
        var i = d.count - 22
        while i >= 0 {
            if d[i] == 0x50, d[i + 1] == 0x4B, d[i + 2] == 0x05, d[i + 3] == 0x06 {
                let entries = le16(d, i + 10)
                let size = le32(d, i + 12)
                let offset = le32(d, i + 16)
                let zip64 = entries == 0xFFFF || size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF
                return (offset, size, entries, zip64)
            }
            i -= 1
        }
        return nil
    }

    /// 扫描中央目录：返回（条目数，加密条目数）；结构不完整返回 nil
    static func scan(centralDirectory: Data, expectedEntries: Int) -> (entries: Int, encrypted: Int)? {
        let d = [UInt8](centralDirectory)
        var cursor = 0
        var count = 0
        var encrypted = 0
        while count < expectedEntries {
            guard cursor + 46 <= d.count,
                  d[cursor] == 0x50, d[cursor + 1] == 0x4B, d[cursor + 2] == 0x01, d[cursor + 3] == 0x02 else {
                return nil
            }
            let flags = le16(d, cursor + 8)
            if flags & 0x1 != 0 { encrypted += 1 }
            let nameLen = le16(d, cursor + 28)
            let extraLen = le16(d, cursor + 30)
            let commentLen = le16(d, cursor + 32)
            cursor += 46 + nameLen + extraLen + commentLen
            count += 1
        }
        return (count, encrypted)
    }

    /// 读文件探测。返回 nil = 不是 ZIP 或中央目录损坏；ZIP64 时只报告 isZip64（交给解压库处理）
    static func probe(url: URL) throws -> ZipDirectoryProbe? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else { return nil }
        let tailLen = min(fileSize, 65_557)
        try handle.seek(toOffset: fileSize - tailLen)
        guard let tail = try handle.read(upToCount: Int(tailLen)),
              let eocd = locateEOCD(tail: tail) else { return nil }
        if eocd.zip64 { return ZipDirectoryProbe(totalEntries: -1, encryptedEntries: 0, isZip64: true) }
        guard eocd.entries <= ComicArchiveIndex.maximumEntryCount else {
            return ZipDirectoryProbe(totalEntries: eocd.entries, encryptedEntries: 0, isZip64: false)
        }
        guard eocd.cdOffset + eocd.cdSize <= fileSize, eocd.cdSize <= 64 * 1024 * 1024 else { return nil }
        try handle.seek(toOffset: eocd.cdOffset)
        let cd = try handle.read(upToCount: Int(eocd.cdSize)) ?? Data()
        guard let r = scan(centralDirectory: cd, expectedEntries: eocd.entries) else { return nil }
        return ZipDirectoryProbe(totalEntries: r.entries, encryptedEntries: r.encrypted, isZip64: false)
    }
}
