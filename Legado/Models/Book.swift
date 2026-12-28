import Foundation

/// 书籍格式
enum BookFormat: String, Codable, CaseIterable {
    case txt
    case epub
    case pdf
    case docx
    case mobi
    case azw3
    case doc
    /// 本地漫画包（.cbz / 含图片的 .zip），走 ComicArchiveReaderView，不做文本解析
    case cbz

    /// 是否能导出为 TXT（.doc 二进制与图片漫画包不行）
    var isTextExportable: Bool { self != .doc && self != .cbz }
}

/// 换源记录：切换前的书源信息，用于「切回原书源」（撤销）。
/// 字段全部可选 / 有默认值，配合 Book 的宽松解码保证旧数据可读。
struct SourceSwitchRecord: Codable, Equatable {
    var sourceId: String?
    var bookUrl: String?
    var originName: String?
    var chapterIndex: Int = 0
    var chapterTitle: String?
    var totalChapterCount: Int?
    /// 切换前当前章的页内字符偏移（分页模式定位用）
    var pageOffset: Int?
    var switchedAt: Date = Date()
    /// 是否为失效书源自动切换
    var automatic: Bool = false

    enum CodingKeys: String, CodingKey {
        case sourceId, bookUrl, originName, chapterIndex, chapterTitle
        case totalChapterCount, pageOffset, switchedAt, automatic
    }

    init(sourceId: String?, bookUrl: String?, originName: String?, chapterIndex: Int,
         chapterTitle: String?, totalChapterCount: Int?, pageOffset: Int?,
         switchedAt: Date = Date(), automatic: Bool = false) {
        self.sourceId = sourceId
        self.bookUrl = bookUrl
        self.originName = originName
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.totalChapterCount = totalChapterCount
        self.pageOffset = pageOffset
        self.switchedAt = switchedAt
        self.automatic = automatic
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceId = try? c.decodeIfPresent(String.self, forKey: .sourceId)
        bookUrl = try? c.decodeIfPresent(String.self, forKey: .bookUrl)
        originName = try? c.decodeIfPresent(String.self, forKey: .originName)
        chapterIndex = (try? c.decodeIfPresent(Int.self, forKey: .chapterIndex)) ?? 0
        chapterTitle = try? c.decodeIfPresent(String.self, forKey: .chapterTitle)
        totalChapterCount = try? c.decodeIfPresent(Int.self, forKey: .totalChapterCount)
        pageOffset = try? c.decodeIfPresent(Int.self, forKey: .pageOffset)
        switchedAt = (try? c.decodeIfPresent(Date.self, forKey: .switchedAt)) ?? Date()
        automatic = (try? c.decodeIfPresent(Bool.self, forKey: .automatic)) ?? false
    }
}

/// 书架书籍实体（对应 legado 的本地书籍 + 远程下载书籍）
///
/// 自定义 Decodable：新增字段（阅读进度）在旧版 bookshelf.json 中不存在，
/// 合成 Decodable 不会使用默认值、缺键即失败，会导致书架被清空。
struct Book: Identifiable, Codable, Equatable {
    var id: String
    var title: String
    var author: String
    var format: BookFormat
    /// 相对 App Documents 的路径，形如 "Books/xxx.txt"
    var fileRelativePath: String?
    /// 远程来源链接（下载入库时保留以便溯源）
    var remoteURL: String?
    var addedAt: Date
    var fileSize: Int64?
    /// 书源名称快照（book.originName，JS 规则可用；加入书架时从书源复制）
    var originName: String?
    /// 封面远程地址（可选）：由封面服务从网络抓取后回填，便于下次直接复用、离线缓存
    var coverRemoteURL: String?

    /// 规则阅读专用：书籍所在书源的 bookSourceUrl（为空表示本地书籍）
    var sourceId: String?
    /// 规则阅读专用：书籍在书源站点上的原始 URL（目录/正文抓取的起点）
    var bookUrl: String?

    /// 阅读进度：最近阅读的章节下标（跨会话恢复）
    var lastChapterIndex: Int = 0
    /// 阅读进度：最近阅读时间
    var lastReadAt: Date?
    /// 阅读进度：当前章标题（替换规则之前的原始标题；换源时按标题对齐进度）
    var lastChapterTitle: String?
    /// 当前书源目录章节数（换源时按比例回退对齐）
    var totalChapterCount: Int?
    /// 最初加入书架时的书源（多次换源后仍保留，便于溯源）
    var originalSourceId: String?
    /// 最近一次换源前的书源（「切回原书源」用）；从未换源为 nil
    var sourceSwitch: SourceSwitchRecord?
    /// 用户撤销过自动换源：该书不再自动切源（手动换源后清除）
    var autoSwitchOptOut: Bool = false
    /// 当前书源目录的最后一章标题（书架「最新」显示；搜索/发现加入时取列表的最新章，阅读时按目录刷新）
    var latestChapterTitle: String?
    /// 书架分组（ShelfGroupStore 里的分组 id）；nil = 未分组
    var groupId: String?
    /// 下拉检查更新发现的新章节数（> 0 书架显示更新标记；从书架打开阅读后清零）
    var newChapterCount: Int = 0
    /// 封面来源：embedded（EPUB/CBZ 内嵌）/ source（书源搜索）/ rule（封面规则）/ douban /
    /// remote（书源给的原始地址）/ manual（「换封面」手选）/ photo（相册）。manual / photo 不会被自动覆盖
    var coverOrigin: String?
    /// 最近一次自动获取封面失败的时间（3 天内不再自动重试）；成功或手动换封面后清空
    var coverFetchFailedAt: Date?
    /// 本地书导入时的原始文件名（含扩展名）；展示书名是从它清洗出来的（去注记 / 作者）
    var originalFileName: String?

    /// 用户手动指定的封面（自动获取不覆盖）
    var coverLocked: Bool { coverOrigin == "manual" || coverOrigin == "photo" }

    var hasUpdate: Bool { newChapterCount > 0 }

    var displayTitle: String { title.isEmpty ? "未命名" : title }

    /// 是否走规则阅读（需要书源 + 书籍 URL）
    var supportsRuleReading: Bool {
        (sourceId?.isEmpty ?? true) == false && (bookUrl?.isEmpty ?? true) == false
    }

    enum CodingKeys: String, CodingKey {
        case id, title, author, format
    case fileRelativePath, remoteURL, addedAt, fileSize
    case sourceId, bookUrl, originName
    case coverRemoteURL
    case lastChapterIndex, lastReadAt
    case lastChapterTitle, totalChapterCount, originalSourceId, sourceSwitch, autoSwitchOptOut
    case latestChapterTitle
    case groupId, newChapterCount
    case coverOrigin, coverFetchFailedAt
    case originalFileName
}

    /// 显式成员初始化器（自定义 init(from:) 后合成成员初始化器被抑制，需手动补回）
    init(id: String = UUID().uuidString,
         title: String = "",
         author: String = "未知",
         format: BookFormat = .txt,
         fileRelativePath: String? = nil,
         remoteURL: String? = nil,
         addedAt: Date = Date(),
         fileSize: Int64? = nil,
         sourceId: String? = nil,
         bookUrl: String? = nil,
         originName: String? = nil,
         coverRemoteURL: String? = nil,
         lastChapterIndex: Int = 0,
         lastReadAt: Date? = nil) {
        self.id = id
        self.title = title
        self.author = author
        self.format = format
        self.fileRelativePath = fileRelativePath
        self.remoteURL = remoteURL
        self.addedAt = addedAt
        self.fileSize = fileSize
        self.sourceId = sourceId
        self.bookUrl = bookUrl
        self.originName = originName
        self.coverRemoteURL = coverRemoteURL
        self.lastChapterIndex = lastChapterIndex
        self.lastReadAt = lastReadAt
    }

    /// 宽松解码：旧数据缺字段时用默认值兜底，保证升级不丢书架
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? UUID().uuidString
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        author = (try? c.decodeIfPresent(String.self, forKey: .author)) ?? "未知"
        if let raw = try? c.decodeIfPresent(String.self, forKey: .format),
           let f = BookFormat(rawValue: raw) {
            format = f
        } else {
            format = .txt
        }
        fileRelativePath = try? c.decodeIfPresent(String.self, forKey: .fileRelativePath)
        remoteURL = try? c.decodeIfPresent(String.self, forKey: .remoteURL)
        addedAt = (try? c.decodeIfPresent(Date.self, forKey: .addedAt)) ?? Date()
        if let i = try? c.decodeIfPresent(Int64.self, forKey: .fileSize) {
            fileSize = i
        } else if let i = try? c.decodeIfPresent(Int.self, forKey: .fileSize) {
            fileSize = Int64(i)
        } else {
            fileSize = nil
        }
        sourceId = try? c.decodeIfPresent(String.self, forKey: .sourceId)
        bookUrl = try? c.decodeIfPresent(String.self, forKey: .bookUrl)
        originName = try? c.decodeIfPresent(String.self, forKey: .originName)
        coverRemoteURL = try? c.decodeIfPresent(String.self, forKey: .coverRemoteURL)
        lastChapterIndex = (try? c.decodeIfPresent(Int.self, forKey: .lastChapterIndex)) ?? 0
        lastReadAt = try? c.decodeIfPresent(Date.self, forKey: .lastReadAt)
        lastChapterTitle = try? c.decodeIfPresent(String.self, forKey: .lastChapterTitle)
        totalChapterCount = try? c.decodeIfPresent(Int.self, forKey: .totalChapterCount)
        originalSourceId = try? c.decodeIfPresent(String.self, forKey: .originalSourceId)
        sourceSwitch = (try? c.decodeIfPresent(SourceSwitchRecord.self, forKey: .sourceSwitch)) ?? nil
        autoSwitchOptOut = (try? c.decodeIfPresent(Bool.self, forKey: .autoSwitchOptOut)) ?? false
        latestChapterTitle = try? c.decodeIfPresent(String.self, forKey: .latestChapterTitle)
        groupId = try? c.decodeIfPresent(String.self, forKey: .groupId)
        newChapterCount = (try? c.decodeIfPresent(Int.self, forKey: .newChapterCount)) ?? 0
        coverOrigin = try? c.decodeIfPresent(String.self, forKey: .coverOrigin)
        coverFetchFailedAt = try? c.decodeIfPresent(Date.self, forKey: .coverFetchFailedAt)
        originalFileName = try? c.decodeIfPresent(String.self, forKey: .originalFileName)
    }

    /// 本地书（有本地文件、不走书源）
    var isLocalFile: Bool { fileRelativePath?.isEmpty == false && !supportsRuleReading }
}
