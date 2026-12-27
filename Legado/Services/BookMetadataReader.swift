import Foundation
#if canImport(PDFKit)
import PDFKit
#endif

/// 本地书籍元数据的读取端：读文件开头 / EPUB OPF / PDF 属性，交给 BookMetadataParser 合并。
/// 只读少量字节，可在后台线程调用（导入、一次性迁移、「从文件重新识别」）。
enum BookMetadataReader {
    /// TXT 只看开头这么多字节
    static let headBytes = 4096

    static func read(fileURL: URL, format: BookFormat, fileName: String) -> BookMetadataParser.Meta {
        switch format {
        case .txt:
            return BookMetadataParser.resolve(fileName: fileName, textHead: textHead(of: fileURL))
        case .epub:
            let m = EPUBReader.metadata(from: fileURL)
            return BookMetadataParser.resolve(fileName: fileName, embeddedTitle: m.title, embeddedAuthor: m.author)
        case .pdf:
            let m = pdfAttributes(fileURL)
            return BookMetadataParser.resolve(fileName: fileName, weakEmbeddedTitle: m.title, weakEmbeddedAuthor: m.author)
        case .cbz:
            // ComicInfo.xml 由 ComicArchiveStore.inspect 读取；这里只按文件名
            return BookMetadataParser.resolve(fileName: fileName)
        case .docx, .doc, .mobi, .azw3:
            return BookMetadataParser.resolve(fileName: fileName)
        }
    }

    static func textHead(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: headBytes), !data.isEmpty else { return nil }
        return BookMetadataParser.decodeHead(data)
    }

    private static func pdfAttributes(_ url: URL) -> (title: String?, author: String?) {
        #if canImport(PDFKit)
        guard let doc = PDFDocument(url: url), let attrs = doc.documentAttributes else { return (nil, nil) }
        let title = attrs[PDFDocumentAttribute.titleAttribute] as? String
        let author = attrs[PDFDocumentAttribute.authorAttribute] as? String
        return (title, author)
        #else
        return (nil, nil)
        #endif
    }
}
