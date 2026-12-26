import Foundation

var failures = 0
func check(_ cond: Bool, _ name: String) {
    if cond { print("PASS \(name)") } else { print("FAIL \(name)"); failures += 1 }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) {
    if a == b { print("PASS \(name)") } else { print("FAIL \(name)\n  got:      \(a)\n  expected: \(b)"); failures += 1 }
}
func sorted(_ xs: [String]) -> [String] { xs.sorted(by: ComicArchiveIndex.naturalPathLess) }

// MARK: 自然排序
eq(sorted(["page10.jpg", "page2.jpg", "page1.jpg"]), ["page1.jpg", "page2.jpg", "page10.jpg"], "numeric runs")
eq(sorted(["10.jpg", "9.jpg", "100.jpg", "1.jpg"]), ["1.jpg", "9.jpg", "10.jpg", "100.jpg"], "bare numbers")
eq(sorted(["img_001.png", "img_01.png", "img_1.png"]), ["img_1.png", "img_01.png", "img_001.png"], "leading zeros tie-break")
eq(sorted(["B.jpg", "a.jpg", "C.jpg"]), ["a.jpg", "B.jpg", "C.jpg"], "case-insensitive")
eq(sorted(["第１０话", "第２话", "第1话"]), ["第1话", "第２话", "第１０话"], "full-width digits")
eq(sorted(["a1b10", "a1b2", "a2"]), ["a1b2", "a1b10", "a2"], "multiple numeric runs")
eq(sorted(["v2/001.jpg", "v10/001.jpg", "v1/002.jpg", "v1/001.jpg"]),
   ["v1/001.jpg", "v1/002.jpg", "v2/001.jpg", "v10/001.jpg"], "path component-wise")
eq(sorted(["12345678901234567890.jpg", "2.jpg"]), ["2.jpg", "12345678901234567890.jpg"], "huge number no overflow")
check(ComicArchiveIndex.naturalCompare("x", "x") == .orderedSame, "equal is same")

// MARK: 过滤
check(ComicArchiveIndex.isComicImageEntry("001.jpg"), "jpg ok")
check(ComicArchiveIndex.isComicImageEntry("ch1/002.JPEG"), "upper JPEG ok")
for ext in ["png", "webp", "gif", "heic", "heif"] {
    check(ComicArchiveIndex.isComicImageEntry("p.\(ext)"), "\(ext) ok")
}
check(!ComicArchiveIndex.isComicImageEntry("__MACOSX/ch1/._001.jpg"), "__MACOSX skipped")
check(!ComicArchiveIndex.isComicImageEntry("ch1/._001.jpg"), "AppleDouble skipped")
check(!ComicArchiveIndex.isComicImageEntry(".DS_Store"), "DS_Store skipped")
check(!ComicArchiveIndex.isComicImageEntry(".hidden/001.jpg"), "hidden dir skipped")
check(!ComicArchiveIndex.isComicImageEntry("ch1/Thumbs.db"), "Thumbs.db skipped")
check(!ComicArchiveIndex.isComicImageEntry("ComicInfo.xml"), "xml skipped")
check(!ComicArchiveIndex.isComicImageEntry("readme.txt"), "txt skipped")
check(!ComicArchiveIndex.isComicImageEntry("ch1/"), "directory entry skipped")
check(!ComicArchiveIndex.isComicImageEntry("../evil.jpg"), "traversal rejected")
check(!ComicArchiveIndex.isComicImageEntry("/abs.jpg"), "absolute rejected")
check(!ComicArchiveIndex.isComicImageEntry("a\\b.jpg"), "backslash rejected")
check(!ComicArchiveIndex.isComicImageEntry("jpg"), "no extension")
check(!ComicArchiveIndex.isComicImageEntry(".jpg"), "dotfile named .jpg")

// MARK: 分章
let flat = ComicArchiveIndex.buildChapters(entryPaths: ["10.jpg", "2.jpg", "1.jpg", "ComicInfo.xml", "__MACOSX/._1.jpg"],
                                           fallbackTitle: "我的漫画")
eq(flat, [ComicChapterGroup(title: "我的漫画", entries: ["1.jpg", "2.jpg", "10.jpg"])], "flat -> one chapter")

let wrapped = ComicArchiveIndex.buildChapters(entryPaths: ["Book/2.jpg", "Book/1.jpg", "Book/"], fallbackTitle: "X")
eq(wrapped, [ComicChapterGroup(title: "X", entries: ["Book/1.jpg", "Book/2.jpg"])], "single wrapper dir -> one chapter")

let folders = ComicArchiveIndex.buildChapters(entryPaths: [
    "Series/第10话/01.jpg", "Series/第2话/02.jpg", "Series/第2话/01.jpg",
    "Series/第1话/sub/01.jpg", "Series/第1话/00.jpg", "Series/cover.jpg",
    "__MACOSX/Series/第1话/._00.jpg", "Series/.DS_Store",
], fallbackTitle: "X")
eq(folders.map(\.title), ["卷首", "第1话", "第2话", "第10话"], "top-level folders as chapters, natural order, loose first")
eq(folders.first(where: { $0.title == "第1话" })?.entries ?? [],
   ["Series/第1话/00.jpg", "Series/第1话/sub/01.jpg"], "nested files stay in chapter, file before subdir by name")
eq(folders.first(where: { $0.title == "第2话" })?.entries ?? [],
   ["Series/第2话/01.jpg", "Series/第2话/02.jpg"], "pages sorted within chapter")
eq(ComicArchiveIndex.buildChapters(entryPaths: ["a.txt", "__MACOSX/x.jpg"], fallbackTitle: "X"), [], "no images -> empty")
eq(ComicArchiveIndex.buildChapters(entryPaths: ["1.jpg"], fallbackTitle: "  "),
   [ComicChapterGroup(title: "全一话", entries: ["1.jpg"])], "blank fallback title")

// MARK: 中央目录探测（合成 ZIP）
func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16((v >> 16) & 0xFFFF) }
/// 生成 stored（不压缩）ZIP；flags 逐条指定（bit0 = 加密）
func makeZip(_ files: [(name: String, data: [UInt8], flags: Int)]) -> Data {
    // 逐段追加（长 + 链会让类型检查超时）
    var out: [UInt8] = []
    var central: [UInt8] = []
    let localSig: [UInt8] = [0x50, 0x4B, 0x03, 0x04]
    let centralSig: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
    let endSig: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
    for f in files {
        let name: [UInt8] = Array(f.name.utf8)
        let offset: Int = out.count
        let size: Int = f.data.count
        let local: [[UInt8]] = [localSig, le16(20), le16(f.flags), le16(0), le16(0), le16(0),
                                le32(0), le32(size), le32(size), le16(name.count), le16(0), name, f.data]
        for part in local { out.append(contentsOf: part) }
        let entry: [[UInt8]] = [centralSig, le16(20), le16(20), le16(f.flags), le16(0), le16(0), le16(0),
                                le32(0), le32(size), le32(size), le16(name.count), le16(0), le16(0),
                                le16(0), le16(0), le32(0), le32(offset), name]
        for part in entry { central.append(contentsOf: part) }
    }
    let cdOffset: Int = out.count
    out.append(contentsOf: central)
    let eocd: [[UInt8]] = [endSig, le16(0), le16(0), le16(files.count), le16(files.count),
                           le32(central.count), le32(cdOffset), le16(0)]
    for part in eocd { out.append(contentsOf: part) }
    return Data(out)
}
func probe(_ data: Data) -> ZipDirectoryProbe? {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cah-\(UUID().uuidString).zip")
    try? data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return (try? ZipCentralDirectoryProbe.probe(url: url)) ?? nil
}
let plain = makeZip([("1.jpg", [1, 2, 3], 0), ("ch/2.png", [4, 5], 0)])
eq(probe(plain), ZipDirectoryProbe(totalEntries: 2, encryptedEntries: 0, isZip64: false), "plain zip probe")
let enc = makeZip([("1.jpg", [1, 2, 3], 0), ("2.jpg", [9], 1)])
eq(probe(enc)?.encryptedEntries, 1, "encrypted entry detected")
check(probe(Data("not a zip at all, just some text bytes".utf8)) == nil, "non-zip -> nil")
check(probe(plain.prefix(plain.count - 30)) == nil, "truncated (EOCD cut) -> nil")
var badCD = [UInt8](plain)
// 把中央目录第一个签名改坏 → 结构不完整
if let r = Data(badCD).range(of: Data([0x50, 0x4B, 0x01, 0x02])) { badCD[r.lowerBound + 2] = 0x00 }
check(probe(Data(badCD)) == nil, "corrupt central directory -> nil")
let trailing = plain + Data(le16(0)) // EOCD 后多出字节：仍应在尾部 64K 内找到
eq(probe(trailing)?.totalEntries, 2, "trailing bytes after EOCD tolerated")
check(ComicArchiveError.encrypted.errorDescription?.contains("加密") == true, "encrypted message")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
