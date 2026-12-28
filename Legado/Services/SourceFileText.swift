import Foundation

/// 本地书源文件读取（书源管理「本地文件」与「导入书源」页共用）
enum SourceFileText {
    /// 读取本地书源文件文本，按 UTF-8 → UTF-16 → GB18030 顺序尝试解码，
    /// 兼容中文书源常见的 GBK/GB18030 编码文件。
    static func read(from url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let candidates: [String.Encoding] = [.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian]
        for enc in candidates {
            if let s = String(data: data, encoding: enc),
               !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return s
            }
        }
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        if let s = String(data: data, encoding: gb18030),
           !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return s
        }
        throw NSError(
            domain: "SourceImport",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "文件编码无法识别（需 UTF-8 / UTF-16 / GB18030）"]
        )
    }
}
