import SwiftUI
import UIKit
import Combine
#if canImport(PDFKit)
import PDFKit
#endif

// MARK: - 章节模型

/// 内容整体在滚动坐标系中的矩形（minY=滚动偏移负值，height=内容高），供预加载判定
struct ScrollContentKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// 视口高度（ScrollView 自身 frame），供底部预加载阈值计算
struct ScrollViewportKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// iOS 18 滚动几何快照（显式 Equatable，避免元组在 onScrollGeometryChange
/// 的 Equatable 约束下编译失败）。
private struct ScrollGeometryValue: Equatable {
    let minY: Double
    let maxY: Double
    let contentHeight: Double

    static let zero = ScrollGeometryValue(minY: 0, maxY: 0, contentHeight: 0)
}

/// iOS 18 滚动几何触发器。
///
/// PreferenceKey + GeometryReader 的滚动偏移跟踪在某些 SwiftUI 版本/场景下会失效
/// （坐标空间语义差异导致 minY 始终为 0），这正是「滑到底仍不换章」反复修复仍失败的根。
/// iOS 18 的 onScrollGeometryChange 是官方推荐的一等方案，这里作为主触发；
/// iOS 17 仍由 PreferenceKey 路径兜底（evaluatePreload 会回退到 contentRect）。
private struct ScrollGeometryTriggerModifier: ViewModifier {
    let proxy: ScrollViewProxy
    @Binding var lastScrollGeo: ScrollGeometryValue
    let evaluate: @MainActor (ScrollViewProxy) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                // 跟踪 (visibleRect.minY, visibleRect.maxY, contentSize.height)：
                // - 滚动时 visibleRect 变化 → 触发滑到底/回顶；
                // - 内容增长（追加短章）时 contentSize.height 变化 → 触发连续填充。
                // 用结构体而非 Bool：返回 Bool 时 action 只在翻转时触发一次，
                // 短章填不满一屏时会卡在 true 不再触发。
                .onScrollGeometryChange(for: ScrollGeometryValue.self) { geo in
                    ScrollGeometryValue(
                        minY: geo.visibleRect.minY,
                        maxY: geo.visibleRect.maxY,
                        contentHeight: geo.contentSize.height
                    )
                } action: { _, newValue in
                    lastScrollGeo = newValue
                    evaluate(proxy)
                }
        } else {
            content
        }
    }
}

/// 滚动模式各章节段在内容坐标系（readerContent）中的矩形：chapterIndex → frame。
/// 坐标系挂在内容 VStack 上，与滚动偏移无关，只在布局变化时更新（不会每帧触发）。
struct SegmentFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 滚动模式阅读进度跟踪（审计 #9）。
///
/// 引用类型、非 ObservableObject：滚动中频繁写入不会触发阅读页 body 重算。
final class ScrollProgressTracker {
    /// 各章节段的 frame（内容坐标系）
    var segmentFrames: [Int: CGRect] = [:]
    /// 切章 / 前插章节后的过渡期内不判定（视口跳动的中间帧会误判为上一章）
    var suppressUntil = Date.distantPast
    /// 用户是否真正滚动过（首屏不覆盖已保存的页偏移）
    var hasScrolled = false
    /// 最近一次写入 PagePositionStore 的偏移（节流用）
    var lastSavedOffset = -1
}

struct ReaderChapter: Identifiable {
    var id = UUID()
    let title: String
    var text: String?      // 本地章节正文（网络章节为 nil，按需抓取）
    var url: String?       // 网络章节地址规则（已绝对化，保留 legado `,{选项}`）
    var isVolume: Bool = false  // 是否为卷标题（ruleToc.isVolume）
    var image: UIImage? = nil      // 扫描版 PDF 页渲染图（无文本页用图片展示）
    var isImagePage: Bool = false  // 是否需以图片展示（扫描 / 矢量页，page.string 为空）
    /// 备选章节地址（403 / 404 时依次重试）
    var altUrls: [String] = []
    /// 滚动模式段：加载失败原因（非 nil 时显示错误与「重试」，不当正文）
    var loadError: String? = nil
    /// 替换规则之前的章节名（网络书；替换规则变化后据此重新生成 title）
    var rawTitle: String? = nil

    /// 换标题（保留 id，避免列表 / 段整体重建）
    func retitled(_ newTitle: String) -> ReaderChapter {
        ReaderChapter(id: id, title: newTitle, text: text, url: url, isVolume: isVolume,
                      image: image, isImagePage: isImagePage, altUrls: altUrls,
                      loadError: loadError, rawTitle: rawTitle)
    }
}

/// 数组安全下标：切章 / 异步回调里索引可能越界，避免崩溃
extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - 阅读器主视图

/// 三种阅读模式统一入口：
/// - 本地 TXT：直接读文件、按章节标题切分
/// - 本地 EPUB：经 EPUBReader 抽取章节正文
/// - 规则阅读：用书源 ruleToc / ruleContent 抓取目录与正文（CSS / XPath）
///
/// 连续阅读：正文按「已加载章节段」渲染，滚动到底部自动衔接下一章、
/// 滚动到顶部自动衔接上一章（插入后保持视口），无需手动点章节按钮。
struct BookReaderView: View {
    /// 当前阅读的书。@State：换源 / 切回原书源会替换 sourceId、bookUrl 与进度，阅读器原地刷新。
    @State private var book: Book

    /// 书架长按「缓存」进入：目录加载完后自动打开下载面板（一次性）
    @State private var pendingOpenDownload: Bool

    init(book: Book, openDownloadOnLoad: Bool = false) {
        _book = State(initialValue: book)
        _pendingOpenDownload = State(initialValue: openDownloadOnLoad)
    }

    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var settings: ReaderSettings
    /// 听书控制器（系统朗读，逐段读、自动连章）
    /// 全局听书会话（后台听书 / 边听边浏览）：朗读控制器不再归阅读页所有，退出阅读页不停止朗读
    @ObservedObject private var listening = ListeningSession.shared
    @ObservedObject private var tts: SpeechController = ListeningSession.shared.speech
    /// 本阅读页在会话上的挂接令牌（disappear 时只摘自己的挂接）
    @State private var listenToken: UUID? = nil
    /// 本阅读页是否已计入会话的可见阅读页（onAppear / onDisappear 成对）
    @State private var countedVisible = false
    /// 听书「跟读 / 自由浏览」状态
    @State private var follow = ListeningFollowTracker()
    /// 分页模式：自由浏览时用户翻到的页（章 + 页文本坐标范围），朗读追上来时自动恢复跟读
    @State private var browsePage: (chapter: Int, range: NSRange)? = nil
    /// 滚动模式「回到朗读处」：滚到正在朗读的段
    @State private var scrollFollowTrigger = 0
    /// 滚动模式各段位置登记（听书从视口顶部第一段开始 / 跟读判断朗读段是否已在上三分之一）
    @State private var paragraphFrames = ScrollParagraphRegistry()
    /// 滚动模式自由浏览：静置 5 秒自动回到朗读处的计时
    @State private var autoResumeTask: Task<Void, Never>? = nil
    /// 听书跟页（分页模式）：当前朗读段落的章内偏移与令牌
    @State private var ttsFollowOffset: Int? = nil
    @State private var ttsFollowToken = 0
    /// 错误页必须能主动退出：沉浸模式会隐藏导航栏，仅靠系统返回按钮会「卡死」。
    @Environment(\.dismiss) private var dismiss

    /// 漫画 / 图片书源正文（ruleContent 返回的是图片地址列表）
    @State private var comicPages: [URL] = []
    @State private var comicHeaders: [String: String] = [:]
    /// 章节页地址：漫画图片下载时的 Referer 兜底（图床白名单认源站，不认图片自己的域名）
    @State private var comicReferer: String?

    @State private var chapters: [ReaderChapter] = []
    /// 已连续加载的章节段（首尾由 firstLoadedIndex / lastLoadedIndex 定位）
    @State private var segments: [ReaderChapter] = []
    @State private var firstLoadedIndex = 0
    @State private var lastLoadedIndex = 0
    @State private var currentIndex = 0
    @State private var isLoading = true
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var showChapterList = false
    /// 目录倒序（仅本次阅读会话）
    @State private var chapterListReversed = false
    /// 当前打开的设置面板（界面 / 设置）；nil = 未打开
    @State private var activePanel: ReaderSettingsPanel.Kind? = nil
    /// 顶栏书名 → 书籍详情（只读）
    @State private var showBookDetail = false
    /// 顶栏 ⋯「打开原网页」
    @State private var webPage: ReaderWebPage? = nil
    /// 音量键翻页（实验；仅左右翻页模式）
    @State private var volumePager = VolumeKeyPager()
    /// 程序翻页令牌（音量键）
    @State private var turnToken = 0
    @State private var turnForward = true
    /// 替换净化总开关（顶栏 ⋯ 快捷开关）
    @ObservedObject private var replaceStore = ReplaceRuleStore.shared
    @State private var didLoad = false
    /// 显式切章时 +1，触发滚动到顶部（章节追加/前插不触发，避免打断阅读）
    @State private var scrollToTopTrigger = 0
    /// 哨兵武装：切章后短暂关闭，防止刚切到新章就自动衔接邻章
    @State private var sentinelsArmed = false
    /// 顶部预加载门控：曾向下滚动超过该阈值（pt）才允许回顶时预加载上一章，
    /// 排除初始态与刚切章时的误触发
    @State private var furthestTopOffset: CGFloat = 0
    /// 前插后抑制顶部预加载，直到用户再次向下滚动超过阈值（防前插过渡帧误触发）
    @State private var suppressTopSentinel = false
    /// 视口高度（由 ScrollView 背景几何测量，供底部预加载阈值使用）
    @State private var viewportHeight: CGFloat = 0
    /// 最近一次测得的内容整体矩形（minY 反映滚动偏移、height 即内容高）。
    /// 单独存下来是为了：哨兵「武装」晚于首帧布局时，仍能基于已有几何补做一次判定，
    /// 否则短章（内容不足一屏）在武装前就已完成布局，之后再无偏好变化可触发，永远不衔接下一章。
    @State private var contentRect: CGRect = .zero
    /// iOS 18 onScrollGeometryChange 测得的 (visibleRect.minY, visibleRect.maxY, contentSize.height)。
    /// 三元组在「滚动」与「内容增长」时都会变化，因此既能触发滑到底、也能触发短章连续填充。
    /// 为 (0,0,0) 时表示当前未启用（iOS 17 回退到 contentRect/viewportHeight）。
    @State private var lastScrollGeo: ScrollGeometryValue = .zero

    // MARK: - 翻页（左右翻页模式）

    /// 页级分页器（Core Text 按屏分页）：跨设置变化共享缓存，随设置/尺寸实时重排
    @State private var paginator = ChapterPaginator()
    /// 网络章正文缓存（chapterIndex → text）。分页与页面渲染以此为准；
    /// 本地章正文仍走 chapters[].text。文本到达后写入，驱动 PagedReaderView 重排定位。
    @State private var chapterTexts: [Int: String] = [:]
    /// 网络章加载失败原因（chapterIndex → 错误）。失败不写 chapterTexts / chapters[].text，
    /// 分页模式显示「重试」占位页，滚动模式显示「重试」段（审计 #8）。
    @State private var chapterErrors: [Int: String] = [:]
    /// 滚动模式正在重试的章节
    @State private var retryingChapters: Set<Int> = []
    /// 当前书的后台章节加载器：一本书一个 RuleEngine / JSContext（审计 #1 / #19）
    @State private var loader: ChapterLoader? = nil
    /// 阅读菜单（顶栏 + 底栏）显隐：默认收起，点中央呼出 / 收起（legado 默认行为）。运行时状态，不持久化。
    @State private var menuVisible = false
    /// 排版重排令牌：任一阅读设置变化时自增，驱动 PagedReaderView 强制重排
    /// （改字号/字距/行距/背景/日夜间 → 当前页立即重新分页，不再「仅往后翻页才生效」）。
    @State private var reflowToken = 0
    /// 首次进入分页模式时的章内字符偏移（恢复退出前页面；nil → 章首页）
    @State private var restorePageOffset: Int? = nil
    /// 最近一次翻页完成时的章内页偏移，用于退出时保存页位置。
    /// 滚动模式下由 updateScrollProgress 按「顶部可见章节 + 章内大致字符偏移」更新（审计 #9）。
    @State private var lastPageOffset: Int = 0
    /// 滚动模式进度跟踪（可见章节段 frame 等；引用类型，写入不触发重绘）
    @State private var scrollTracker = ScrollProgressTracker()
    /// 替换规则变化后重新应用的代号（新一轮开始时丢弃旧一轮的结果）
    @State private var replaceGeneration = 0

    // MARK: - 下载（在线 TXT 导出）

    @State private var showDownload = false
    @State private var showDownloadShare = false
    @State private var downloadURL: URL? = nil
    @State private var downloadProgress: (done: Int, total: Int) = (0, 0)
    @State private var isDownloading = false
    @State private var downloadMessage: String? = nil
    @State private var dlStart: Int = 0
    @State private var dlEnd: Int = 0
    @State private var dlAll: Bool = true
    /// 下载任务句柄：关闭下载面板 / 退出阅读器时取消（审计 #22）
    @State private var downloadTask: Task<Void, Never>? = nil
    /// 下载轮次：取消后旧任务的收尾结果不覆盖新一轮的状态
    @State private var downloadRunID = 0
    /// 本书章节缓存占用（下载面板展示）
    @State private var cacheUsageText: String? = nil

    /// 扫描版 PDF：整本文档句柄（仅 PDF 书籍在加载时打开一次），用于惰性渲染扫描页为图片。
    #if canImport(PDFKit)
    @State private var pdfDocument: PDFDocument? = nil
    #endif
    /// 扫描页渲染结果缓存：key = 章节下标（= PDF 页下标），随已加载窗口裁剪，控制内存。
    @State private var pageImages: [Int: UIImage] = [:]
    /// 正文规则产出播放地址时，运行时切到视频阅读器。
    /// legado 判定「视频」依据的是 chapterContent 的 URL 形态，而非 bookSourceType 字段；
    /// 第三方视频站书源常缺该字段，仅靠书源元数据会永远进不了播放器。
    @State private var forceVideoPlayback = false

    // MARK: 换源
    @State private var showSourceSwitch = false
    /// 换源 / 自动切源后的非阻塞提示（带「撤销」）
    @State private var switchBanner: SourceSwitchBanner? = nil
    /// 本次打开阅读器是否已尝试过自动切源（每次会话最多一次，避免来回切）
    @State private var autoSwitchTried = false
    /// 加载提示文案（自动切源时显示进度）
    @State private var loadingText = "正在加载…"
    /// 目录加载失败、已降级为「单章」：此时不记录章节标题 / 章节数，也不覆盖已保存的章节下标
    @State private var tocDegraded = false
    /// 切回原书源后待对齐的进度（切换期间在新书源读到的章节）
    @State private var pendingRealign: ChapterProgressHint? = nil
    // MARK: Phase 3 阅读扩展：书签 / 全文搜索 / 长按段落
    /// 目录 sheet 当前分页（目录 / 书签）
    @State private var tocTab: ReaderTocTab = .toc
    @State private var showTextSearch = false
    /// 书内搜索状态（关掉面板再打开仍保留上次关键词与结果）
    @StateObject private var textSearch = BookTextSearchModel()
    /// 分页模式长按段落 → 操作菜单
    @State private var paragraphTarget: ReaderParagraphTarget? = nil
    /// 滚动模式「跳到某处」的目标段 id 与令牌
    @State private var scrollJumpTarget: String? = nil
    @State private var scrollJumpToken = 0
    /// 轻提示（已添加书签等）
    @State private var readerToast: String? = nil
    /// 视频页起播集（视频换源后为按集名对齐到的那一集）
    @State private var videoStartIndex = 0

    /// 连续加载的章节段上限，防止超长阅读会话内存无限增长
    private let maxSegments = 25

    /// 替换规则（增删改 / 启停 / 总开关）变化通知，防抖 400ms。
    /// 防抖同时保证 ReplaceRuleStore 的执行快照已在 persist() 里更新完（@Published 在 willSet 发出）。
    private static let replaceRulesChanged: AnyPublisher<Void, Never> = Publishers.Merge(
        ReplaceRuleStore.shared.$rules.dropFirst().map { _ in () },
        ReplaceRuleStore.shared.$isGloballyEnabled.dropFirst().map { _ in () }
    )
    .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
    .eraseToAnyPublisher()

    /// 排版相关设置指纹：任一排版/背景设置变化 → 指纹变化 → 触发 PagedReaderView 重建（实时联动）。
    /// 仅纳入影响版面布局的设置，排除翻页模式/动画/沉浸（不重排，避免无谓重建）。
    private var layoutFingerprint: String {
        "\(settings.fontFamily.rawValue)|\(settings.customFontName)|\(settings.fontSize)|\(settings.letterSpacing)|\(settings.lineSpacing)|\(settings.justified)|\(settings.theme.rawValue)|\(settings.isNight)|\(settings.showChapterHeader)"
    }

    /// 书源匹配改用规范化 URL，避免末尾斜杠 / 空白 / 大小写差异导致书源「找不到」。
    private func matchedSource() -> BookSource? {
        guard let sid = book.sourceId, !sid.isEmpty else { return nil }
        let key = BookSource.normalizedURL(sid)
        return sourceStore.sources.first { BookSource.normalizedURL($0.bookSourceUrl) == key }
    }

    var body: some View {
        // 本地漫画包（CBZ / ZIP）：独立图片阅读器，按需从压缩包读页，不走文本引擎
        if book.format == .cbz {
            return AnyView(ComicArchiveReaderView(book: book))
        }
        // 有声书源：独立音频播放器（后台播放 / 锁屏控制 / 自动下一集）
        if let audioSource = matchedSource(), audioSource.bookSourceType == .audio {
            return AnyView(AudioPlayerView(book: book, source: audioSource))
        }
        // 视频书源：整页走独立视频阅读器，不触碰文本引擎
        // （文本阅读器对 ruleContent 结果一律走文本清洗，会把播放地址当正文）
        // isVideoLike 同时覆盖缺失 bookSourceType 的第三方视频站书源。
        if let videoSource = matchedSource(), !videoSource.isComicLike,
           forceVideoPlayback || videoSource.isVideoLike {
            return AnyView(
                VideoReaderView(book: book, source: videoSource, startIndex: videoStartIndex,
                                onSourceSwitched: { prepared in adoptVideoSourceSwitch(prepared) })
                    // 换源后书源 / 详情页地址变了：以新身份重建视频页（重新拉目录、从对齐的集起播）
                    .id("\(book.sourceId ?? "")|\(book.bookUrl ?? "")")
            )
        }
        return AnyView(bodyContent)
    }

    @ViewBuilder
    private var bodyContent: some View {
        NavigationStack {
            readerScreen
        }
        // 外层（书架 push / 迷你条 fullScreenCover）的导航栏同样隐藏：菜单由自绘顶栏承担，唯一出口是顶栏「返回」
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
    }

    /// 阅读页 = 正文 + 菜单层 + 弹出层 + 生命周期 + 变化监听。
    /// 拆成几段泛型函数：body 原本的一长串修饰符已触及类型检查上限。
    private var readerScreen: some View {
        let layered = chromeLayers(mainContent)
        let presented = presentations(layered)
        let observed = lifecycleHandlers(presented)
        let extras = extrasLayer(observed)
        return changeHandlers(extras)
    }

    @ViewBuilder
    private var mainContent: some View {
        if isLoading {
            ProgressView(loadingText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = errorMessage {
            errorContent(error)
        } else if !comicPages.isEmpty {
            ComicPagesView(pages: comicPages,
                           headers: comicHeaders,
                           title: currentChapter?.title ?? book.displayTitle,
                           referer: comicReferer,
                           onTap: { handleMenuTap() })
        } else {
            // 正文区：按翻页模式渲染。滚动模式的「点中央呼出菜单」由这里的 SpatialTapGesture 处理；
            // 页面模式（PagedReaderView）由原生 UITapGestureRecognizer 处理（SwiftUI 手势会被翻页手势吞掉）。
            GeometryReader { geo in
                readerContent
                    .simultaneousGesture(
                        SpatialTapGesture().onEnded { value in
                            handleScrollTap(at: value.location, in: geo.size)
                        }
                    )
            }
        }
    }

    private func errorContent(_ error: String) -> some View {
        VStack(spacing: 18) {
            ContentUnavailableView {
                Label("读取失败", systemImage: "exclamation.triangle")
            } description: {
                Text(error)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 12) {
                Button("重试") { load() }
                    .buttonStyle(.borderedProminent)
                if canSwitchSource {
                    Button("换源") { showSourceSwitch = true }
                        .buttonStyle(.bordered)
                }
            }
            .padding(.bottom, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 菜单层：顶栏 / 底栏以 overlay 叠在正文上（呼出、收起不改变正文尺寸 → 不重新分页）；
    /// 设置面板与听书悬浮条走底部 safeAreaInset（正文上移，面板不遮挡 → 实时预览可见）。
    private func chromeLayers<V: View>(_ content: V) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(settings.effectiveBackground)
            .safeAreaInset(edge: .bottom) { bottomInset }
            .overlay(alignment: .top) { topChrome }
            .overlay(alignment: .bottom) { bottomChrome }
            .overlay(alignment: .top) { sourceSwitchBannerView }
            .animation(.easeInOut(duration: 0.2), value: menuVisible)
            .toolbar(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .navigationBarBackButtonHidden(true)
            // 状态栏阅读中恒隐藏：显隐状态栏在无刘海机型上会改变安全区 → 每次呼出菜单都要重新分页
            .statusBarHidden(true)
    }

    private func presentations<V: View>(_ content: V) -> some View {
        content
            .sheet(isPresented: $showSourceSwitch) {
                SourceSwitchView(book: progressSnapshot(), pageOffset: lastPageOffset) { prepared in
                    Task { @MainActor in
                        let switched = await adoptSourceSwitch(prepared, automatic: false)
                        load(preloaded: switched)
                    }
                }
                .environmentObject(sourceStore)
            }
            .sheet(isPresented: $showChapterList) { chapterListSheet }
            // 关闭下载面板（取消 / 下滑）即取消在跑的下载（审计 #22）
            .sheet(isPresented: $showDownload, onDismiss: { cancelDownload() }) { downloadSheet }
            .sheet(isPresented: $showDownloadShare) {
                if let url = downloadURL {
                    ShareSheet(items: [url])
                }
            }
            .sheet(isPresented: $showBookDetail) {
                NavigationStack {
                    BookDetailView(book: progressSnapshot(), fromReader: true)
                }
                .environmentObject(bookStore)
                .environmentObject(sourceStore)
            }
            .sheet(item: $webPage) { page in
                SourceBrowserView(title: page.title, initialURL: page.url)
            }
    }

    private func lifecycleHandlers<V: View>(_ content: V) -> some View {
        content
            // 替换规则变化：已加载章节按新规则重新生成显示文本（审计 #26）
            .onReceive(Self.replaceRulesChanged) { _ in reapplyReplaceRules() }
            .onAppear {
                if !countedVisible {
                    countedVisible = true
                    listening.readerAppeared()
                }
                // 避免 sheet dismiss 等原因导致重复加载、进度被重置
                if !didLoad {
                    didLoad = true
                    load()
                }
                updateVolumePager()
            }
            .onDisappear {
                // 退出阅读器：取消在跑的下载（审计 #22）
                downloadTask?.cancel()
                saveCurrentPagePosition()
                // 不再停止朗读：退出阅读页后由会话继续（后台听书 + 迷你条），并把朗读位置落盘
                if countedVisible {
                    countedVisible = false
                    listening.readerDisappeared(token: listenToken)
                }
                listenToken = nil
                autoResumeTask?.cancel()
                autoResumeTask = nil
                volumePager.stop()
            }
            // 屏幕常亮 / 自定义亮度：进入应用，离开恢复
            .readerSessionEffects()
            // 听书菜单「自定义…」定时
            .modifier(SpeechCustomSleepAlert(tts: tts))
    }

    private func changeHandlers<V: View>(_ content: V) -> some View {
        content
            // 排版设置变化（字号/字距/行距/背景/日夜间/字体等）→ 记录当前页字符 offset →
            // 自增重排令牌。令牌驱动 PagedReaderView 的 .id() **全量重建**，确保在当前页**立即**生效。
            .onChange(of: layoutFingerprint) { _, _ in
                if settings.pageMode == .page {
                    restorePageOffset = lastPageOffset
                }
                reflowToken += 1
            }
            .onChange(of: tts.paragraphIndex) { _, _ in followSpeechInPagedMode() }
            .onChange(of: tts.paragraphs.count) { _, _ in followSpeechInPagedMode() }
            // 长段落按字跟页：控制器节流发布段内朗读位置（不走 @Published，避免整页重算）
            .onReceive(tts.speakingOffsetSubject) { offset in followSpeechInPagedMode(bodyOffset: offset) }
            .onChange(of: settings.pageMode) { _, mode in pageModeChanged(mode) }
            .onChange(of: volumePagerWanted) { _, _ in updateVolumePager() }
    }

    @MainActor
    private func pageModeChanged(_ mode: ReaderSettings.PageMode) {
        if mode == .page {
            // 滚动模式下跟踪到的位置先落盘（审计 #9），保证分页模式定位到同一章同一处
            if scrollTracker.hasScrolled {
                PagePositionStore.shared.save(bookId: book.id, chapter: currentIndex, offset: lastPageOffset)
            }
            // 进入分页模式：恢复退出前页位置（章内字符偏移），并预取当前章正文避免空白。
            restorePageOffset = PagePositionStore.shared.offset(bookId: book.id, chapter: currentIndex)
            // 同步 lastPageOffset：PagedReaderView 重建（排版设置变化）时以此定位当前页
            lastPageOffset = restorePageOffset ?? 0
            let idx = currentIndex
            if chapters.indices.contains(idx), chapters[idx].text == nil, !chapters[idx].isImagePage {
                Task { _ = await ensureChapterText(idx) }
            }
        } else {
            // 切回滚动模式：以当前章节重建滚动窗口，避免 segments 过时
            switchTo(index: currentIndex)
        }
    }

    // MARK: - 正文渲染（分段连续 + 滚动几何预加载）

    /// 阅读正文容器：按翻页模式在「连续滚动」与「左右翻页」之间切换。
    ///
    /// 注意：不再用 AnyView 擦除两个分支——两分支同为 AnyView 时 SwiftUI 无法区分，
    /// 会保留旧子树（表现为「选了左右翻页仍是滚动」）。改为 @ViewBuilder 直接返回
    /// 具体视图类型，切换即生效。分页分支用 UIPageViewController（真卷页/滑动）。
    @ViewBuilder
    private var readerContent: some View {
        if settings.pageMode == .page {
            PagedReaderView(
                settings: settings,
                chapters: chapters,
                texts: chapterTexts,
                failures: chapterErrors,
                selection: $currentIndex,
                paginator: paginator,
                // 进入分页模式时 makeUIViewController 可能早于 onChange 执行，
                // 故把页 offset 读取内联兜底（restorePageOffset 为 nil 时从存储实时查）
                initialPageOffset: restorePageOffset ?? PagePositionStore.shared.offset(bookId: book.id, chapter: currentIndex),
                onNeedsText: { idx in await ensureChapterText(idx) },
                onRetry: { idx in retryPagedChapter(idx) },
                onPageChange: { chapterIdx, pageIdx, offset in
                    handlePagedPageChange(chapterIdx, pageIdx, offset)
                },
                pageImage: { gi in
                    // 扫描页：直接渲染为图片视图（hosted 分页视图无法感知 pageImages 变化，
                    // 故不走 pageImageView 的异步补渲染，改为同步 renderPageImage）
                    #if canImport(PDFKit)
                    if let img = renderPageImage(for: gi) {
                        return AnyView(Image(uiImage: img).resizable().scaledToFit().frame(maxWidth: .infinity))
                    }
                    #endif
                    return AnyView(
                        Text("（本页为扫描图片，无法渲染）")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    )
                },
                // 设置变化 → 强制重排（改字号/字距/行距/背景/日夜间当前页立即重排）
                reflowToken: reflowToken,
                // 听书跟页：朗读到哪页翻到哪页
                followOffset: ttsFollowOffset,
                followToken: ttsFollowToken,
                // 用户手动翻页（非跟读翻页）：决定继续跟读还是进入自由浏览
                onUserPageTurn: { chapterIdx, range in handleUserPageTurn(chapterIdx, range) },
                // 点中央呼出 / 收起菜单；菜单或面板打开时点任意处只收起，不翻页
                onCenterTap: { handleMenuTap() },
                menuVisible: menuVisible || activePanel != nil,
                // 音量键翻页
                turnToken: turnToken,
                turnForward: turnForward,
                // 长按正文 → 从这里朗读 / 加书签 / 复制
                onLongPress: { chapterIdx, pageOffset in handlePageLongPress(chapterIdx, pageOffset) }
            )
            // UIPageViewController 的 transitionStyle 仅在 init 时生效：
            // 排版设置变化（reflowToken）或动画切换（pageAnimation）时以 .id 强制重建。
            // 关键：排版设置变化必须走**全量重建**（等价于「退出返回」的全新 makeUIViewController），
            // 而非依赖 updateUIViewController 的重排时序——后者在设置面板打开时并不可靠，
            // 表现为「改字号/字距/行距/背景/日夜间在当前页不实时联动，仅退出返回才变」。
            .id("\(reflowToken)|\(settings.pageAnimation)")
        } else {
            scrollContent
        }
    }

    private var scrollContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .frame(height: 1)
                        .id("topAnchor")

                    ForEach(Array(segments.enumerated()), id: \.element.id) { offset, segment in
                        let chapterIndex = firstLoadedIndex + offset
                        VStack(alignment: .leading, spacing: 0) {
                            if settings.showChapterHeader {
                                Text(segment.title)
                                    .font(settings.textFont)
                                    .tracking(CGFloat(settings.letterSpacing))
                                    .foregroundStyle(settings.effectiveForeground)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity)
                                    .padding(.bottom, settings.lineSpacing * 2)
                            }
                            if segment.isImagePage {
                                pageImageView(chapterIndex: chapterIndex)
                            } else if let loadError = segment.loadError {
                                // 加载失败：显示原因与重试，不把错误当正文（审计 #8）
                                VStack(spacing: 12) {
                                    Text("本章加载失败")
                                        .font(.headline)
                                        .foregroundStyle(settings.effectiveForeground)
                                    Text(loadError)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                    if retryingChapters.contains(chapterIndex) {
                                        ProgressView()
                                    } else {
                                        Button("重试") { retrySegment(chapterIndex) }
                                            .buttonStyle(.borderedProminent)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 200)
                            } else {
                                // 逐段渲染：长按段落 → 从这里朗读 / 加书签 / 复制（Phase 3）。
                                // 听书中同一视图只高亮朗读行（不再换成另一套逐段视图）：版面不变，
                                // 开始听书、跨章、停止时正文都不跳动，段落位置登记也只有一套坐标。
                                let shown = segment.text?.isEmpty == false ? segment.text! : "（本章无内容）"
                                segmentParagraphs(shown, chapterIndex: chapterIndex,
                                                  highlightLine: spokenLineStart(chapter: chapterIndex, text: shown))
                            }
                            // 本章末尾锚点：上一章前插后用于保持视口
                            Color.clear
                                .frame(height: 1)
                                .id("segEnd-\(chapterIndex)")
                        }
                        // 段在内容坐标系中的位置：用于判定顶部可见章节与章内偏移（审计 #9）
                        .background(
                            GeometryReader { segGeo in
                                Color.clear.preference(
                                    key: SegmentFramesKey.self,
                                    value: [chapterIndex: segGeo.frame(in: .named("readerContent"))]
                                )
                            }
                        )
                        .id("segTop-\(chapterIndex)")
                    }

                    // 底部哨兵：仅作为内容末端标记与滚动余量。
                    // 注意：VStack 非惰性容器，onAppear 在首帧即触发（此时哨兵尚未武装、且只会触发一次），
                    // 因此不再依赖 onAppear 触发加载，统一由 evaluatePreload 的几何判定驱动。
                    Color.clear
                        .frame(height: 1)
                        .id("bottomSentinel")

                    if isLoadingMore {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                }
                .coordinateSpace(name: "readerContent")
                .onPreferenceChange(SegmentFramesKey.self) { frames in
                    scrollTracker.segmentFrames = frames
                    updateScrollProgress()
                }
                .padding(.horizontal, 20)
                // 测量内容整体在滚动坐标系中的矩形：minY 反映滚动偏移、height 即内容高。
                // 用 PreferenceKey 反馈（iOS 13+ 通用方案），规避 onScrollGeometryChange 的 iOS 18 限制，
                // 在内容动态增长（前后插章）时依然逐帧稳定，彻底解决“无缝换章”反复失效的问题。
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: ScrollContentKey.self,
                            value: geo.frame(in: .named("readerScroll"))
                        )
                    }
                )
            }
            .coordinateSpace(name: "readerScroll")
            // 测量视口高度（ScrollView 自身 frame），供底部预加载阈值计算
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: ScrollViewportKey.self, value: geo.size.height)
                }
            )
            .onPreferenceChange(ScrollViewportKey.self) { h in
                guard h > 0 else { return }
                viewportHeight = h
                // 视口高度常晚于内容首帧到达（首帧为 0）：补做一次判定，
                // 否则首屏就落在底部时无人触发。
                evaluatePreload(proxy: proxy)
            }
            .onPreferenceChange(ScrollContentKey.self) { rect in
                guard rect.height > 0 else { return }
                contentRect = rect
                if lastScrollGeo == .zero { updateScrollProgress() }
                // furthestTopOffset / suppressTopSentinel 的维护统一在 evaluatePreload
                // 内完成（同时覆盖 iOS 18 onScrollGeometryChange 与 iOS 17 PreferenceKey），
                // 此处仅传递几何数据。
                evaluatePreload(proxy: proxy)
            }
            // 哨兵武装完成的瞬间补做一次判定：
            // 短章/内容不足一屏时，武装前布局已结束、之后不再有偏好变化，
            // 必须在此主动衔接，否则表现为「滑到底也不换章」。
            .onChange(of: sentinelsArmed) { _, armed in
                if armed { evaluatePreload(proxy: proxy) }
            }
            // 跟读：朗读段 / 朗读章 / 已加载章节范围变化 → 朗读段不在视口上三分之一时平滑滚过去
            // （自由浏览中不把正文拽回朗读处；跨章时朗读章已追加在下方，直接滚过去，不回顶重排）
            .onChange(of: scrollFollowKey) { _, _ in followSpeechInScrollMode(proxy, force: false) }
            // 比屏幕还高的长段：按段内朗读位置（约每 40 字发布一次）跟到当前句，不让朗读句滚出屏幕
            .onReceive(tts.speakingOffsetSubject) { offset in
                followSpeechInScrollMode(proxy, force: false, speakingOffset: offset)
            }
            // 「回到朗读处」/ 自动恢复：无论在不在上三分之一都对齐一次
            .onChange(of: scrollFollowTrigger) { _, _ in followSpeechInScrollMode(proxy, force: true) }
            // 用户拖动正文（程序 scrollTo 不算）→ 自由浏览；减速 / 松手顺延 5 秒自动恢复
            .modifier(UserScrollDetector(enabled: listeningHere, onUserScroll: {
                follow.userScrolled()
                scheduleAutoResume()
            }, onInteraction: {
                follow.userInteracted()
                scheduleAutoResume()
            }))
            .onChange(of: scrollToTopTrigger) { _, _ in
                withAnimation { proxy.scrollTo("topAnchor", anchor: .top) }
            }
            // 书签 / 搜索结果跳转：滚到目标段
            .modifier(ReaderScrollJumpModifier(token: scrollJumpToken, target: scrollJumpTarget, proxy: proxy))
            // iOS 18 主触发：onScrollGeometryChange（滚动与内容增长都会触发）。
            // iOS 17 由上方 onPreferenceChange 兜底。
            .modifier(ScrollGeometryTriggerModifier(
                proxy: proxy,
                lastScrollGeo: $lastScrollGeo,
                evaluate: { [self] proxy in
                    self.updateScrollProgress()
                    self.evaluatePreload(proxy: proxy)
                }
            ))
        }
    }

    // MARK: - 左右翻页模式（UIPageViewController：真卷页 / 滑动 / 无动画）

    /// 翻页完成回调：同步进度、保存页位置（章 + 字符偏移），并预取相邻章节正文，避免翻页空白。
    @MainActor
    private func handlePagedPageChange(_ chapterIdx: Int, _ pageIdx: Int, _ offset: Int) {
        guard chapters.indices.contains(chapterIdx) else { return }
        currentIndex = chapterIdx
        lastPageOffset = offset
        recordProgress(chapterIdx)
        // 页位置持久化：下次进入回到退出前页面
        PagePositionStore.shared.save(bookId: book.id, chapter: chapterIdx, offset: offset)
        // 预取相邻两章正文（缓存命中即跳过，仅在缺失时抓取）
        for j in [chapterIdx - 1, chapterIdx + 1] where chapters.indices.contains(j) {
            let ch = chapters[j]
            // 已失败的相邻章不自动反复重试（等用户在占位页点「重试」）
            if ch.text == nil, !ch.isImagePage, chapterTexts[j] == nil, chapterErrors[j] == nil {
                Task { _ = await ensureChapterText(j) }
            }
        }
    }

    /// 确保指定全局章节已取到正文（缓存优先，否则抓取），返回正文文本。
    /// 结果统一写入 chapterTexts，供 PagedReaderView 分页与页面渲染取用。
    @MainActor
    private func ensureChapterText(_ globalIndex: Int) async -> String {
        guard chapters.indices.contains(globalIndex) else { return "" }
        let chapter = chapters[globalIndex]
        if let text = chapter.text, !text.isEmpty {
            if chapterTexts[globalIndex] != text { chapterTexts[globalIndex] = text }
            return text
        }
        guard chapter.isImagePage == false else { return "" }
        // 失败返回空串（不缓存）；听书 textProvider 遇空串会跳到下一章，行为与旧版一致
        let text = await fetchContentText(for: globalIndex) ?? ""
        if !text.isEmpty { chapterTexts[globalIndex] = text }
        return text
    }

    private var currentChapter: ReaderChapter? {
        chapters[safe: currentIndex]
    }

    /// 退出阅读时保存页位置（章 + 当前页字符偏移），下次进入恢复到退出前页面
    /// 滚动模式：lastPageOffset 由 updateScrollProgress 随顶部可见章节一起更新，章与偏移始终配对，
    /// 不会把旧章的偏移存到新章上（审计 #9）。
    @MainActor
    private func saveCurrentPagePosition() {
        if settings.pageMode == .scroll {
            updateScrollProgress()
        }
        PagePositionStore.shared.save(bookId: book.id, chapter: currentIndex, offset: lastPageOffset)
    }

    // MARK: - 听书

    /// 滚动模式听书：朗读段所在行的行起点（该章正在朗读时），用于高亮与跟读定位；注入的标题段返回 nil
    private func spokenLineStart(chapter: Int, text: String) -> Int? {
        guard listeningHere, tts.chapterIndex == chapter, !tts.paragraphs.isEmpty,
              !(tts.titleInjected && tts.paragraphIndex == 0) else { return nil }
        return BookTextSearch.paragraphStart(in: text, at: tts.currentOffset)
    }

    /// 分页 pageText 中章节标题头的长度（pageText = title + "\n\n" + body）
    private func ttsHeaderLength(_ index: Int) -> Int {
        guard settings.showChapterHeader, let title = chapters[safe: index]?.title, !title.isEmpty else { return 0 }
        return (title as NSString).length + 2
    }

    /// 这本书正在本会话朗读（全局会话可能在朗读另一本书）
    private var listeningHere: Bool {
        tts.isActive && listening.book?.id == book.id
    }

    /// 朗读位置（页文本坐标：标题头 + 正文偏移）
    private func spokenPageOffset(bodyOffset: Int? = nil) -> Int {
        ttsHeaderLength(tts.chapterIndex) + (bodyOffset ?? tts.speakingOffset)
    }

    /// 分页模式听书：跟读时把正在朗读的位置（精确到字）交给 PagedReaderView 翻页；同页不会重复翻。
    /// 自由浏览时不翻页；朗读推进到用户正在看的那页时自动恢复跟读。
    @MainActor
    private func followSpeechInPagedMode(bodyOffset: Int? = nil) {
        guard listeningHere, settings.pageMode == .page else { return }
        let spoken = spokenPageOffset(bodyOffset: bodyOffset)
        if !follow.isFollowing {
            let resumed = follow.speechAdvanced(
                viewChapter: browsePage?.chapter ?? currentIndex, visibleRange: browsePage?.range,
                spokenChapter: tts.chapterIndex, spokenOffset: spoken)
            guard resumed else { return }
            browsePage = nil
        }
        guard tts.chapterIndex == currentIndex else { return }
        ttsFollowOffset = spoken
        ttsFollowToken += 1
    }

    /// 分页模式用户翻页完成：可见页包含朗读位置 → 跟读，否则 → 自由浏览
    @MainActor
    private func handleUserPageTurn(_ chapterIdx: Int, _ range: NSRange) {
        guard listeningHere else { return }
        let browsing = follow.userTurnedPage(chapter: chapterIdx, pageRange: range,
                                             spokenChapter: tts.chapterIndex,
                                             spokenOffset: spokenPageOffset())
        browsePage = browsing ? (chapterIdx, range) : nil
    }

    /// 用户主动跳章（目录 / 工具栏上一章、下一章）：跳到的不是朗读章 → 自由浏览
    @MainActor
    private func userJump(to index: Int) {
        guard chapters.indices.contains(index) else { return }
        if listeningHere {
            follow.userJumped(toChapter: index, spokenChapter: tts.chapterIndex)
            browsePage = nil
        }
        if settings.pageMode == .page { goToChapter(index) } else { switchTo(index: index) }
    }

    /// 会话切章（朗读读到下一章 / 播放条切章）：跟读时阅读页跟过去，自由浏览时不动
    @MainActor
    private func speechChapterChanged(_ index: Int) {
        guard follow.isFollowing, chapters.indices.contains(index) else { return }
        if settings.pageMode == .scroll {
            followSpeechChapterInScrollMode(index)
            return
        }
        guard index != currentIndex else { return }
        goToChapter(index)
    }

    // MARK: 滚动模式听书

    /// 跟读滚动的触发键：朗读章 / 段 / 段数（换章后正文到位）/ 已加载章节范围（朗读章追加进来）
    private var scrollFollowKey: String {
        guard listeningHere, settings.pageMode == .scroll else { return "" }
        return "\(tts.chapterIndex)|\(tts.paragraphIndex)|\(tts.paragraphs.count)|\(firstLoadedIndex)|\(lastLoadedIndex)|\(segments.count)"
    }

    /// 视口在内容坐标系中的顶边与高度（iOS 18 onScrollGeometryChange 优先，iOS 17 回退 PreferenceKey 几何）
    private func scrollViewport() -> (top: Double, height: Double)? {
        if lastScrollGeo != .zero, lastScrollGeo.maxY > lastScrollGeo.minY {
            return (lastScrollGeo.minY, lastScrollGeo.maxY - lastScrollGeo.minY)
        }
        if contentRect.height > 0, viewportHeight > 0 {
            return (Double(-contentRect.minY), Double(viewportHeight))
        }
        return nil
    }

    /// 视口顶部第一段可见正文 → (章, 正文偏移)。没有段落位置（图片页 / 加载失败页 / 首帧）时返回 nil。
    private func topVisibleScrollPosition() -> (chapter: Int, offset: Int)? {
        guard settings.pageMode == .scroll, !segments.isEmpty, lastLoadedIndex >= firstLoadedIndex,
              let viewport = scrollViewport() else { return nil }
        let frames = paragraphFrames.frames(in: firstLoadedIndex...lastLoadedIndex)
        guard let hit = ScrollListeningPosition.topVisible(frames, viewportTop: viewport.top,
                                                           viewportHeight: viewport.height),
              chapters.indices.contains(hit.chapter) else { return nil }
        return hit
    }

    /// 滚动模式听书起点：视口顶部第一段（精确到段 / 句）；取不到段落位置时回退到按滚动比例估算的位置
    private func scrollListeningStart() -> (chapter: Int, offset: Int) {
        if let hit = topVisibleScrollPosition() { return hit }
        updateScrollProgress()
        return (currentIndex, visibleBodyOffset())
    }

    /// 跟读滚动：朗读段不在视口上三分之一时平滑滚到上三分之一（force：回到朗读处，总是对齐）
    @MainActor
    private func followSpeechInScrollMode(_ proxy: ScrollViewProxy, force: Bool, speakingOffset: Int? = nil) {
        guard listeningHere, settings.pageMode == .scroll, force || follow.isFollowing,
              !tts.paragraphs.isEmpty, tts.chapterIndex >= firstLoadedIndex, tts.chapterIndex <= lastLoadedIndex
        else { return }
        let chapter = tts.chapterIndex
        // 注入的标题段（朗读章名）：对齐到章首（标题行）；否则对齐到朗读段所在行
        let text = displayedText(chapter)
        let lineStart: Int?
        if tts.titleInjected && tts.paragraphIndex == 0 {
            lineStart = nil
        } else {
            lineStart = text.isEmpty ? nil : BookTextSearch.paragraphStart(in: text, at: tts.currentOffset)
        }
        let id = lineStart.map { ReaderParagraphsText.anchorID(chapter: chapter, offset: $0) } ?? "segTop-\(chapter)"
        Task { @MainActor in
            // 等本帧布局（刚追加朗读章 / 刚换章正文到位）后再读段落位置
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard listeningHere, force || follow.isFollowing, tts.chapterIndex == chapter else { return }
            let frame = lineStart.flatMap { paragraphFrames.frame(.text, chapter: chapter, offset: $0) }
            // 长段（高于视口）：按段内朗读字符比例估算当前句的 y，句子不在视口 15%–70% 时滚到 30% 处
            if let frame, let start = lineStart, let viewport = scrollViewport(),
               ScrollListeningPosition.isTallParagraph(height: frame.height, viewportHeight: viewport.height) {
                let length = max(1, (frame.text as NSString).length)
                let spoken = speakingOffset ?? tts.speakingOffset
                let ratio = Double(max(0, spoken - start)) / Double(length)
                let anchor: Double?
                if force {
                    let a = ScrollListeningPosition.tallParagraphAnchor(
                        minY: frame.minY, height: frame.height, viewportTop: viewport.top,
                        viewportHeight: viewport.height, ratio: ratio)
                    // 强制对齐时句子已在带内也对齐一次（回到朗读处）
                    anchor = a ?? max(0, min(1, (ratio * frame.height - 0.3 * viewport.height)
                                                 / (frame.height - viewport.height)))
                } else {
                    anchor = ScrollListeningPosition.tallParagraphAnchor(
                        minY: frame.minY, height: frame.height, viewportTop: viewport.top,
                        viewportHeight: viewport.height, ratio: ratio)
                }
                guard let anchor else { return }
                withAnimation(.easeInOut(duration: 0.45)) {
                    proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: anchor))
                }
                return
            }
            // 段内位置更新只服务长段；普通段由段落切换触发跟读
            if speakingOffset != nil { return }
            if !force, let viewport = scrollViewport(),
               !ScrollListeningPosition.needsFollowScroll(paragraphMinY: frame?.minY,
                                                          viewportTop: viewport.top,
                                                          viewportHeight: viewport.height) {
                return
            }
            withAnimation(.easeInOut(duration: 0.45)) {
                proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: ScrollListeningPosition.followAnchorY))
            }
        }
    }

    /// 滚动模式朗读跨章（跟读中）：朗读章已在已加载范围 → 不动（跟读键会滚过去）；
    /// 正好是下一章 → 追加到下方，平滑滚过去；否则（跳得远 / 段数已满）回退为切章。
    @MainActor
    private func followSpeechChapterInScrollMode(_ index: Int) {
        if index >= firstLoadedIndex, index <= lastLoadedIndex, !segments.isEmpty { return }
        if index == lastLoadedIndex + 1, segments.count < maxSegments {
            appendSegmentForSpeech(index)
            return
        }
        switchTo(index: index)
    }

    /// 为朗读追加下一章正文段（不依赖底部哨兵；朗读已取到的正文直接复用）
    @MainActor
    private func appendSegmentForSpeech(_ index: Int) {
        guard chapters.indices.contains(index), index == lastLoadedIndex + 1 else { return }
        // 底部预加载正在追加的就是这一章：等它完成，跟读键会在范围变化时滚过去
        if isLoadingMore { return }
        let chapter = chapters[index]
        if chapter.isImagePage {
            appendSegment(chapter: chapter, text: nil)
            return
        }
        if let text = chapter.text ?? chapterTexts[index], !text.isEmpty {
            appendSegment(chapter: chapter, text: text)
            return
        }
        isLoadingMore = true
        Task { @MainActor in
            let text = await fetchContentText(for: index)
            if lastLoadedIndex == index - 1 {
                appendSegment(chapter: chapter, text: text,
                              loadError: text == nil ? (chapterErrors[index] ?? "加载失败") : nil)
            }
            isLoadingMore = false
        }
    }

    /// 自由浏览（滚动拖动引起）静置 5 秒后自动回到朗读处；用户仍在操作（菜单 / 面板 / 弹窗 / 目录 / 搜索）时顺延
    @MainActor
    private func scheduleAutoResume() {
        autoResumeTask?.cancel()
        autoResumeTask = nil
        guard listeningHere, settings.pageMode == .scroll,
              let remaining = follow.autoResumeRemaining() else { return }
        autoResumeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64((remaining + 0.05) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard listeningHere, settings.pageMode == .scroll, !follow.isFollowing else { return }
            guard follow.shouldAutoResume() else {
                scheduleAutoResume()
                return
            }
            let busy = menuVisible || activePanel != nil || paragraphTarget != nil
                || showChapterList || showTextSearch || showSourceSwitch || showBookDetail
            // 暂停中不把正文拽走：用户可能在静看；恢复播放后再静置 5 秒才回去
            if busy || !tts.isPlaying {
                follow.userInteracted()
                scheduleAutoResume()
                return
            }
            snapBackToSpeech()
        }
    }

    /// 听书用正文：nil 表示加载失败（控制器暂停在该章，可点播放重试）；空串表示本章无可读文本
    @MainActor
    private func listeningText(_ index: Int) async -> String? {
        guard chapters.indices.contains(index) else { return "" }
        let chapter = chapters[index]
        if let text = chapter.text, !text.isEmpty {
            if chapterTexts[index] != text { chapterTexts[index] = text }
            return text
        }
        if chapter.isImagePage { return "" }
        if let cached = chapterTexts[index], !cached.isEmpty { return cached }
        let text = await fetchContentText(for: index)
        if let text, !text.isEmpty { chapterTexts[index] = text }
        return text
    }

    /// 阅读章节 → 会话章节快照（阅读页关闭后会话据此自己取正文）
    private func listeningChapters() -> [ListeningChapter] {
        chapters.map {
            ListeningChapter(title: $0.title, rawTitle: $0.rawTitle, url: $0.url, altUrls: $0.altUrls,
                             text: $0.text, isImagePage: $0.isImagePage)
        }
    }

    /// 把阅读页挂到听书会话上（仅当会话正在朗读这本书；目录加载完成后调用）
    @MainActor
    private func attachToListening() {
        guard listening.isTracking(bookId: book.id), !chapters.isEmpty else { return }
        listenToken = listening.attachReader(
            bookId: book.id, chapters: listeningChapters(), loader: readerLoader(),
            provider: { index in await listeningText(index) },
            onChapterChange: { index in speechChapterChanged(index) }
        )
    }

    /// 只在正在朗读的就是这本书时停止（换源 / 撤销换源）
    @MainActor
    private func stopListeningIfHere() {
        if listeningHere { listening.stop() }
        listenToken = nil
        follow.begin()
        browsePage = nil
    }

    /// 当前可见位置的正文偏移（分页：当前页首字；滚动：按滚动比例估算的位置）
    private func visibleBodyOffset() -> Int {
        max(0, lastPageOffset - ttsHeaderLength(currentIndex))
    }

    /// 从当前阅读位置开始朗读；本书已在听书时再次点按即停止。另一本书在听时由会话先停掉它。
    @MainActor
    private func startListening() {
        if listeningHere {
            listening.stop()
            return
        }
        if settings.pageMode == .scroll {
            // 滚动模式：从视口顶部第一段可见正文开始（不是章首）
            let start = scrollListeningStart()
            beginListening(chapter: start.chapter, bodyOffset: start.offset)
            return
        }
        beginListening(chapter: currentIndex, bodyOffset: visibleBodyOffset())
    }

    @MainActor
    private func beginListening(chapter: Int, bodyOffset: Int) {
        guard chapters.indices.contains(chapter) else { return }
        follow.begin()
        browsePage = nil
        autoResumeTask?.cancel()
        autoResumeTask = nil
        listening.start(book: progressSnapshot(), chapters: listeningChapters(), loader: readerLoader(),
                        chapter: chapter, fromOffset: bodyOffset > 0 ? bodyOffset : nil)
        attachToListening()
    }

    /// 「回到朗读处」：恢复跟读，阅读页跳到正在朗读的章 / 页 / 段
    @MainActor
    private func snapBackToSpeech() {
        follow.snapBack()
        browsePage = nil
        autoResumeTask?.cancel()
        autoResumeTask = nil
        let spokenChapter = tts.chapterIndex
        guard chapters.indices.contains(spokenChapter) else { return }
        if settings.pageMode == .page {
            if spokenChapter != currentIndex { goToChapter(spokenChapter) }
            Task { @MainActor in
                // 朗读章正文可能是会话后台取的，阅读页缓存里还没有：取到后再按字翻页
                _ = await ensureChapterText(spokenChapter)
                followSpeechInPagedMode()
            }
        } else if spokenChapter >= firstLoadedIndex, spokenChapter <= lastLoadedIndex, !segments.isEmpty {
            // 朗读章已在已加载范围（同章或相邻章）：直接平滑滚过去，不回顶重排
            scrollFollowTrigger += 1
        } else {
            switchTo(index: spokenChapter)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 450_000_000)   // 等切章后的回顶与段落渲染
                scrollFollowTrigger += 1
            }
        }
    }

    /// 「从此处续播」：朗读改从当前可见位置开始（同一本书，不打断定时停止）
    @MainActor
    private func resumeListeningHere() {
        follow.resumeHere()
        if settings.pageMode == .scroll {
            let start = scrollListeningStart()
            beginListening(chapter: start.chapter, bodyOffset: start.offset)
            return
        }
        beginListening(chapter: currentIndex, bodyOffset: visibleBodyOffset())
    }

    /// 自由浏览时显示在底栏播放控件上方的两个按钮（菜单打开时）
    private var listeningBrowseButtons: some View {
        HStack(spacing: 10) {
            let direction = ListeningFollowTracker.direction(
                viewChapter: currentIndex, viewOffset: lastPageOffset,
                spokenChapter: tts.chapterIndex, spokenOffset: spokenPageOffset())
            Button {
                snapBackToSpeech()
            } label: {
                Label("回到朗读处", systemImage: direction == .behind ? "arrow.up.circle" : "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            Button {
                resumeListeningHere()
            } label: {
                Label("从此处续播", systemImage: "play.circle")
                    .frame(maxWidth: .infinity)
            }
        }
        .font(.subheadline.weight(.medium))
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    // MARK: - 章节目录

    private var chapterListSheet: some View {
        NavigationStack {
            Group {
                if tocTab == .toc {
                    tocList
                } else {
                    BookmarkListView(bookId: book.id, chapterTitles: chapters.map(\.title)) { mark in
                        showChapterList = false
                        jumpToBookmark(mark)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { tocToolbar }
        }
    }

    @ToolbarContentBuilder
    private var tocToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("目录 / 书签", selection: $tocTab) {
                Text("目录 \(chapters.count)").tag(ReaderTocTab.toc)
                Text("书签").tag(ReaderTocTab.bookmarks)
            }
            .pickerStyle(.segmented)
            .fixedSize()
        }
        ToolbarItem(placement: .navigationBarLeading) {
            if tocTab == .toc {
                Button {
                    chapterListReversed.toggle()
                } label: {
                    Label(chapterListReversed ? "正序" : "倒序", systemImage: "arrow.up.arrow.down")
                }
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button("完成") { showChapterList = false }
        }
    }

    private var tocList: some View {
        ScrollViewReader { proxy in
            List(chapterListOrder, id: \.self) { index in
                let chapter = chapters[index]
                Button {
                    userJump(to: index)
                    showChapterList = false
                } label: {
                    HStack {
                        Text(chapter.title)
                            .foregroundStyle(currentIndex == index ? settings.effectiveForeground : .primary)
                        Spacer()
                        if currentIndex == index {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                        }
                    }
                }
                .id(index)
            }
            // 打开即定位到当前章（居中）；倒序切换后重新定位
            .onAppear { scrollChapterList(proxy) }
            .onChange(of: chapterListReversed) { _, _ in scrollChapterList(proxy) }
        }
    }

    private var chapterListOrder: [Int] {
        chapterListReversed ? Array(chapters.indices.reversed()) : Array(chapters.indices)
    }

    private func scrollChapterList(_ proxy: ScrollViewProxy) {
        guard chapters.indices.contains(currentIndex) else { return }
        let target = currentIndex
        // List 首帧还没布局完，延后一拍再滚，否则大目录偶发不动
        DispatchQueue.main.async {
            proxy.scrollTo(target, anchor: .center)
        }
    }

    // MARK: - 阅读设置

    // 阅读设置现由同层级浮层 ReaderSettingsPanel 呈现（见 body 的 ZStack 分支），
    // 可在阅读界面实时预览效果；原 Form sheet 已移除。

    // MARK: - 下载（在线 TXT 导出）

    private var downloadSheet: some View {
        NavigationStack {
            Form {
                Section("下载范围") {
                    Toggle("全本下载", isOn: $dlAll)
                    if !dlAll {
                        Stepper(value: $dlStart, in: 0...(max(dlEnd, 0))) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("起始章：第 \(dlStart + 1) 章")
                                    .font(.subheadline)
                                Text(chapters[safe: dlStart]?.title ?? "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Stepper(value: $dlEnd, in: dlStart...(max(chapters.count - 1, 0))) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("结束章：第 \(dlEnd + 1) 章")
                                    .font(.subheadline)
                                Text(chapters[safe: dlEnd]?.title ?? "")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                Section("说明") {
                    Text("共 \(chapters.count) 章。本地书籍直接合并文本；在线书籍优先读取章节缓存，未缓存的逐章抓取，边下边写入 TXT。加载失败的章节会跳过并列出。关闭本面板即取消下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if book.supportsRuleReading {
                    Section("章节缓存") {
                        Text(cacheUsageText ?? "正在统计…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("清除本书章节缓存", role: .destructive) { clearBookCache() }
                            .disabled(isDownloading)
                    }
                }

                if let downloadMessage {
                    Section {
                        Text(downloadMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        if downloadURL != nil {
                            Button("分享已下载的章节") {
                                showDownload = false
                                showDownloadShare = true
                            }
                        }
                    }
                }

                if isDownloading {
                    Section {
                        HStack {
                            ProgressView()
                            Text("已下载 \(downloadProgress.done) / \(downloadProgress.total)")
                        }
                    }
                }

                Section {
                    Button {
                        let s = dlAll ? 0 : dlStart
                        let e = dlAll ? max(chapters.count - 1, 0) : dlEnd
                        startDownload(start: s, end: e)
                    } label: {
                        Text(isDownloading ? "下载中…" : "开始下载 TXT")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(chapters.isEmpty || isDownloading)
                }
            }
            .navigationTitle("下载 TXT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { showDownload = false }
                }
            }
            .onAppear {
                if !isDownloading { downloadMessage = nil }
                refreshCacheUsage()
                dlStart = 0
                dlEnd = max(chapters.count - 1, 0)
                dlAll = true
            }
        }
    }

    /// 按章节范围导出 TXT（审计 #22）：后台逐章取正文（本地书用内存文本、在线书优先磁盘缓存），
    /// 边取边写临时文件，不写进视图 @State；关闭面板即取消；进度节流；失败章节跳过并汇总。
    @MainActor
    private func startDownload(start: Int, end: Int) {
        guard !isDownloading, chapters.indices.contains(start), chapters.indices.contains(end), start <= end else { return }
        let isNetwork = book.supportsRuleReading
        let items: [BookDownloader.Item] = (start...end).map { i in
            let ch = chapters[i]
            let text: String?
            if isNetwork {
                if let t = ch.text, !t.isEmpty { text = t }
                else if let t = chapterTexts[i], !t.isEmpty { text = t }
                else { text = nil }
            } else {
                text = ch.isImagePage ? nil : (ch.text ?? "")
            }
            return BookDownloader.Item(index: i, title: ch.title, text: text, url: ch.url,
                                       altUrls: ch.altUrls, nextUrl: chapters[safe: i + 1]?.url,
                                       isImagePage: ch.isImagePage)
        }
        let loader = isNetwork ? readerLoader() : nil
        downloadTask?.cancel()
        downloadRunID += 1
        let runID = downloadRunID
        isDownloading = true
        downloadProgress = (0, items.count)
        downloadMessage = nil
        downloadURL = nil
        let bookTitle = book.displayTitle
        let author = book.author
        let fileName = book.title
        downloadTask = Task { @MainActor in
            let outcome = await BookDownloader.run(
                bookTitle: bookTitle, author: author, fileName: fileName,
                items: items, loader: loader,
                progress: { done, total in
                    Task { @MainActor in
                        if runID == downloadRunID, isDownloading { downloadProgress = (done, total) }
                    }
                }
            )
            finishDownload(outcome, runID: runID)
        }
    }

    @MainActor
    private func finishDownload(_ outcome: BookDownloader.Outcome, runID: Int) {
        guard runID == downloadRunID else { return }   // 已被取消 / 新一轮覆盖
        isDownloading = false
        downloadTask = nil
        refreshCacheUsage()
        if outcome.cancelled { return }
        downloadURL = outcome.fileURL
        guard outcome.fileURL != nil else {
            downloadMessage = "下载失败：所选 \(outcome.failed.count) 章都没有取到正文，请检查网络或书源后重试。"
            return
        }
        if outcome.failed.isEmpty {
            showDownload = false
            showDownloadShare = true
        } else {
            let failed = outcome.failed
            let sample = failed.prefix(5).joined(separator: "、")
            downloadMessage = "已写入 \(outcome.written) 章；\(failed.count) 章加载失败、未写入 TXT：\(sample)\(failed.count > 5 ? " 等" : "")。可稍后重新下载（已成功的章节会走缓存）。"
        }
    }

    /// 关闭下载面板 / 退出阅读器：取消在跑的下载（半成品文件由 BookDownloader 删除）
    @MainActor
    private func cancelDownload() {
        guard let task = downloadTask else { return }
        task.cancel()
        downloadTask = nil
        downloadRunID += 1
        isDownloading = false
        downloadProgress = (0, 0)
    }

    /// 统计本书章节缓存占用（后台）
    @MainActor
    private func refreshCacheUsage() {
        guard book.supportsRuleReading else { return }
        let target = book
        Task { @MainActor in
            let usage = await Task.detached(priority: .utility) { ChapterCache.shared.usage(book: target) }.value
            let size = ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file)
            cacheUsageText = usage.chapters == 0 ? "本书暂无章节缓存" : "已缓存 \(usage.chapters) 章，共 \(size)"
        }
    }

    /// 清除本书章节磁盘缓存（已在内存中的章节不受影响，下次打开会重新联网抓取）
    @MainActor
    private func clearBookCache() {
        let target = book
        cacheUsageText = "正在清除…"
        Task { @MainActor in
            await Task.detached(priority: .utility) { ChapterCache.shared.clear(book: target) }.value
            refreshCacheUsage()
        }
    }

    // MARK: - 章节切换与连续加载

    /// 统一跳章入口：滚动模式走 switchTo；左右翻页模式仅更新 currentIndex，
    /// PagedReaderView 经 selection 绑定自动定位到目标页并预取正文。
    private func goToChapter(_ index: Int) {
        guard chapters.indices.contains(index) else { return }
        if settings.pageMode == .page {
            if index != currentIndex {
                // 跳章后从新章首页开始：旧章的页偏移不能沿用到新章（审计 #9）
                lastPageOffset = 0
                restorePageOffset = nil
            }
            currentIndex = index
            recordProgress(index)
            let ch = chapters[index]
            if ch.text == nil, !ch.isImagePage, chapterTexts[index] == nil {
                Task { _ = await ensureChapterText(index) }
            }
        } else {
            switchTo(index: index)
        }
    }

    /// 显式切章（目录 / 上下一章按钮）：重置为单段并回到顶部
    private func switchTo(index: Int) {
        guard chapters.indices.contains(index) else { return }
        let chapter = chapters[index]
        currentIndex = index
        firstLoadedIndex = index
        lastLoadedIndex = index
        // 显式切章回到章首：页偏移归零，不把旧章的偏移带到新章（审计 #9）
        lastPageOffset = 0
        restorePageOffset = nil
        scrollTracker.segmentFrames = [:]
        scrollTracker.suppressUntil = Date().addingTimeInterval(0.6)
        scrollTracker.hasScrolled = false
        scrollTracker.lastSavedOffset = -1
        if let text = chapter.text {
            segments = [ReaderChapter(title: chapter.title, text: text, url: chapter.url, isImagePage: chapter.isImagePage)]
            isLoadingMore = false
        } else if chapter.isImagePage {
            // 本地扫描 / 矢量页：图片由正文区按需渲染，不抓取文本
            segments = [ReaderChapter(title: chapter.title, text: nil, url: chapter.url, isImagePage: true)]
            isLoadingMore = false
        } else {
            // 网络章节：先清空旧正文，按需抓取
            segments = []
            isLoadingMore = true
            Task { @MainActor in
                let text = await fetchContentText(for: index)
                // 期间用户可能已切到其他章，丢弃过期结果
                if currentIndex == index, lastLoadedIndex == index {
                    segments = [segment(for: chapter, index: index, text: text)]
                }
                isLoadingMore = false
            }
        }
        scrollToTopTrigger += 1
        // 显式切章后重置顶部哨兵的滚动历史与抑制，避免刚切章就误衔接邻章
        furthestTopOffset = 0
        suppressTopSentinel = false
        rearmSentinels()
        recordProgress(index)
    }

    /// 滚动模式阅读进度（审计 #9）：以视口顶部下方一点为探测线，找到探测线所在的章节段，
    /// 按其在段内的比例估算章内字符偏移（与分页模式 pageText 同一坐标：含「标题 + 两个换行」）。
    /// - 顶部可见章节变化时才推进 currentIndex / 书签（预加载下一章不算读到）；
    /// - lastPageOffset 与 currentIndex 同步更新，退出 / 切分页时存的是同一章的偏移；
    /// - 节流写入 PagePositionStore（偏移变化 ≥ 120 字或换章时）。
    @MainActor
    private func updateScrollProgress() {
        guard settings.pageMode == .scroll, !segments.isEmpty, !isLoading else { return }
        let tracker = scrollTracker
        guard Date() >= tracker.suppressUntil else { return }
        let top: CGFloat
        if lastScrollGeo != .zero {
            top = CGFloat(lastScrollGeo.minY)
        } else if contentRect.height > 0 {
            top = -contentRect.minY
        } else {
            return
        }
        let probe = max(0, top) + 24
        let loaded = tracker.segmentFrames.filter { $0.key >= firstLoadedIndex && $0.key <= lastLoadedIndex }
        guard !loaded.isEmpty else { return }
        // 起点在探测线之上的最后一段；都在下方（理论上不会）时取第一段
        let above = loaded.filter { $0.value.minY <= probe }
        let picked = above.max(by: { $0.value.minY < $1.value.minY })
            ?? loaded.min(by: { $0.value.minY < $1.value.minY })
        guard let picked, chapters.indices.contains(picked.key) else { return }
        let chapterIdx = picked.key
        let rect = picked.value
        if top > 20 { tracker.hasScrolled = true }

        var offset = 0
        if rect.height > 1, let seg = segments[safe: chapterIdx - firstLoadedIndex],
           !seg.isImagePage, seg.loadError == nil, let text = seg.text, !text.isEmpty {
            var length = (text as NSString).length
            if settings.showChapterHeader, !seg.title.isEmpty {
                length += (seg.title as NSString).length + 2   // pageText = title + "\n\n" + body
            }
            let fraction = min(max(Double((probe - rect.minY) / rect.height), 0), 1)
            offset = min(Int(fraction * Double(length)), max(length - 1, 0))
        }

        if chapterIdx != currentIndex {
            currentIndex = chapterIdx
            recordProgress(chapterIdx)
            lastPageOffset = offset
            restorePageOffset = offset
            tracker.lastSavedOffset = offset
            PagePositionStore.shared.save(bookId: book.id, chapter: chapterIdx, offset: offset)
        } else if tracker.hasScrolled, abs(offset - tracker.lastSavedOffset) >= 120 || (offset == 0 && tracker.lastSavedOffset != 0) {
            lastPageOffset = offset
            restorePageOffset = offset
            tracker.lastSavedOffset = offset
            PagePositionStore.shared.save(bookId: book.id, chapter: chapterIdx, offset: offset)
        }
    }

    /// 统一的预加载判定（唯一触发入口）。
    /// - 底部：距内容末端 200pt 内即衔接下一章；内容不足一屏（短章）时同样成立，
    ///   因此连续几个短章会被依次追加直至填满视口（追加后内容变高→再次判定）。
    /// - 顶部：需曾向下滚动 >200pt、未被前插抑制、且确实存在上一章。
    /// 之所以不再用「哨兵 onAppear」，是因为 VStack 会在首帧为所有子视图调用 onAppear，
    /// 那一刻哨兵尚未武装、且之后不再重复调用 —— 正是「滑到底仍不换章」的成因。
    /// 优先使用 iOS 18 的 onScrollGeometryChange 几何（滚动与内容增长都会触发），
    /// 回退到 iOS 17 的 PreferenceKey 几何。
    private func evaluatePreload(proxy: ScrollViewProxy) {
        guard sentinelsArmed, !isLoadingMore else { return }
        let nearBottom: Bool
        let nearTop: Bool
        // 滚动偏移量（距内容顶端的距离），两种几何路径各自换算后统一维护到
        // furthestTopOffset，使「曾向下滚动过」的判定不依赖任一特定触发源。
        let offset: CGFloat
        if lastScrollGeo != .zero {
            guard lastScrollGeo.contentHeight > 0 else { return }
            // visibleRect 已含 safe area 内缩：maxY 即可视区域底边在内容坐标系中的位置，
            // minY 即顶边；scroll offset = -minY（minY 为负时表示已向下滚动）。
            // visibleRect 在内容坐标系中：向下滚动时 minY 为正（旧实现取负号，
            // 导致 iOS 18 上 furthestTopOffset 恒为 0、回顶永远不衔接上一章）
            offset = max(0, lastScrollGeo.minY)
            nearBottom = lastScrollGeo.maxY >= lastScrollGeo.contentHeight - 200
            nearTop = lastScrollGeo.minY <= 200
        } else {
            guard contentRect.height > 0, viewportHeight > 0 else { return }
            offset = max(0, -contentRect.minY)
            nearBottom = offset + viewportHeight >= contentRect.height - 200
            nearTop = offset <= 200
        }
        // 向下滚动超过阈值后解除前插抑制，允许后续回顶预加载；
        // 此处统一维护，避免仅依赖 onPreferenceChange（iOS 18 上可能不可靠）。
        furthestTopOffset = max(furthestTopOffset, offset)
        if offset > 200 { suppressTopSentinel = false }
        if nearBottom, lastLoadedIndex + 1 < chapters.count, segments.count < maxSegments {
            // 只预加载正文，不推进书签：进度由 updateScrollProgress 按「顶部可见章节」决定（审计 #9）
            loadNextSegment()
            return
        }
        if nearTop, firstLoadedIndex > 0,
           !suppressTopSentinel, furthestTopOffset > 200 {
            suppressTopSentinel = true
            loadPrevSegment(proxy: proxy)
        }
    }

    /// 滚动到底部：衔接下一章（只追加正文段，不改变当前章 / 进度）
    private func loadNextSegment() {
        guard sentinelsArmed, !isLoadingMore else { return }
        let next = lastLoadedIndex + 1
        guard chapters.indices.contains(next), segments.count < maxSegments else { return }
        isLoadingMore = true
        let chapter = chapters[next]
        if chapter.isImagePage {
            // 扫描 / 矢量页：图片由正文区按需渲染，不抓取文本
            appendSegment(chapter: chapter, text: nil)
            isLoadingMore = false
            return
        }
        if let text = chapter.text {
            appendSegment(chapter: chapter, text: text)
            isLoadingMore = false
        } else {
            Task { @MainActor in
                let text = await fetchContentText(for: next)
                // 期间用户可能已切章（segments 被重置），按首尾索引校验
                if lastLoadedIndex == next - 1 {
                    appendSegment(chapter: chapter, text: text,
                                  loadError: text == nil ? (chapterErrors[next] ?? "加载失败") : nil)
                }
                isLoadingMore = false
            }
        }
    }

    /// 滚动到顶部：衔接上一章，插入后保持视口
    private func loadPrevSegment(proxy: ScrollViewProxy) {
        guard sentinelsArmed, !isLoadingMore else { return }
        let prev = firstLoadedIndex - 1
        guard chapters.indices.contains(prev), segments.count < maxSegments else { return }
        isLoadingMore = true
        let chapter = chapters[prev]
        if chapter.isImagePage {
            // 扫描 / 矢量页：图片由正文区按需渲染，不抓取文本
            finishPrepend(chapter: chapter, text: nil, proxy: proxy)
            isLoadingMore = false
            return
        }
        if let text = chapter.text {
            finishPrepend(chapter: chapter, text: text, proxy: proxy)
            isLoadingMore = false
        } else {
            Task { @MainActor in
                let text = await fetchContentText(for: prev)
                if firstLoadedIndex == prev + 1 {
                    finishPrepend(chapter: chapter, text: text, proxy: proxy,
                                  loadError: text == nil ? (chapterErrors[prev] ?? "加载失败") : nil)
                }
                isLoadingMore = false
            }
        }
    }

    /// 追加下一章段。预加载不等于读到了：currentIndex / 进度只在它成为顶部可见章节时
    /// 由 updateScrollProgress 推进（审计 #9）。
    private func appendSegment(chapter: ReaderChapter, text: String?, loadError: String? = nil) {
        segments.append(ReaderChapter(title: chapter.title, text: text, url: chapter.url, image: nil,
                                      isImagePage: chapter.isImagePage, loadError: loadError))
        lastLoadedIndex += 1
        trimPageCache()
    }

    private func finishPrepend(chapter: ReaderChapter, text: String?, proxy: ScrollViewProxy,
                               loadError: String? = nil) {
        segments.insert(ReaderChapter(title: chapter.title, text: text, url: chapter.url, image: nil,
                                      isImagePage: chapter.isImagePage, loadError: loadError), at: 0)
        firstLoadedIndex -= 1
        // 前插的上一章在视口上方，视口仍停在原章：不改 currentIndex / 进度（审计 #9），
        // 过渡帧（插入后、scrollTo 前）不做可见章节判定
        scrollTracker.suppressUntil = Date().addingTimeInterval(0.5)
        trimPageCache()
        // 前插后内容顶端暂落在视口下方，抑制顶部预加载，直到用户再次向下
        // 滚动超过阈值后由 evaluatePreload 统一解除（覆盖 onScrollGeometryChange
        // 与 PreferenceKey 两条几何路径）。
        suppressTopSentinel = true
        // 视口保持：滚到新章节末尾，使原有阅读位置基本不变
        proxy.scrollTo("segEnd-\(firstLoadedIndex)", anchor: .bottom)
    }

    /// 裁剪扫描页图片缓存：只保留当前已加载窗口 [firstLoadedIndex, lastLoadedIndex]
    /// 内的页，控制内存（避免整本扫描 PDF 全量解码进内存）。
    private func trimPageCache() {
        let lo = firstLoadedIndex
        let hi = lastLoadedIndex
        for key in pageImages.keys where key < lo || key > hi {
            pageImages.removeValue(forKey: key)
        }
    }

    // MARK: - 扫描页渲染

    /// 惰性渲染某一 PDF 页为 UIImage（带尺寸上限，@2x/@3x 屏自动高清）。
    /// 仅在正文的图片页进入视口时调用，渲染结果进入 pageImages 缓存。
    #if canImport(PDFKit)
    private func renderPageImage(for index: Int) -> UIImage? {
        guard let doc = pdfDocument, let page = doc.page(at: index) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let maxDim: CGFloat = 1400
        let scale = min(1.0, maxDim / max(bounds.width, bounds.height))
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            UIColor.white.setFill()
            guard let ctx = UIGraphicsGetCurrentContext() else { return }
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: scale, y: -scale)
            page.draw(with: .mediaBox, to: ctx)
        }
    }
    #endif

    /// 确保指定章节（扫描页）的图片已渲染并进入缓存；缺失才渲染。
    private func ensurePageImage(index: Int) {
        guard pageImages[index] == nil else { return }
        #if canImport(PDFKit)
        if let img = renderPageImage(for: index) {
            pageImages[index] = img
        }
        #endif
    }

    /// 扫描 / 矢量页的图片视图：优先显示已渲染缓存；未渲染时按需渲染或给出降级提示。
    @ViewBuilder
    private func pageImageView(chapterIndex: Int) -> some View {
        if let img = pageImages[chapterIndex] {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
        } else if pdfDocument != nil {
            ProgressView("渲染扫描页…")
                .frame(maxWidth: .infinity, minHeight: 200)
                .onAppear { ensurePageImage(index: chapterIndex) }
        } else {
            Text("（本页为扫描图片，无法渲染）")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }

    /// 切章后短暂解除哨兵武装，避免刚切到新章就自动衔接邻章。
    /// 武装完成时会由 onChange(of: sentinelsArmed) 补做一次几何判定，
    /// 因此这里可以把等待时间压到 250ms —— 既不误触发，又不会让用户滑到底后空等。
    private func rearmSentinels() {
        sentinelsArmed = false
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await MainActor.run { sentinelsArmed = true }
        }
    }

    // MARK: - 加载入口

    /// - Parameter preloaded: 换源时已拉好的新目录（不再重复抓取）
    private func load(preloaded: [ReaderChapter]? = nil) {
        isLoading = true
        errorMessage = nil
        loadingText = "正在加载…"
        Task { @MainActor in
            do {
                let result: [ReaderChapter]
                if let preloaded {
                    tocDegraded = false
                    result = preloaded
                } else if book.supportsRuleReading {
                    result = try await fetchRuleChaptersWithRecovery()
                } else if let url = bookStore.fileURL(for: book) {
                    tocDegraded = false
                    result = try await fetchLocalChapters(at: url)
                } else {
                    throw RuleError.emptyResult
                }
                // 切回原书源：把切换期间在另一书源读到的章节按标题对齐回来（确认到同一章才采用）
                if let hint = pendingRealign {
                    pendingRealign = nil
                    if !tocDegraded, !result.isEmpty {
                        let aligned = ChapterTitleMatcher.align(
                            oldTitle: hint.title, oldIndex: hint.index, oldTotal: hint.total,
                            newTitles: result.map { $0.rawTitle ?? $0.title },
                            isVolume: result.map(\.isVolume))
                        if aligned.confirmed, aligned.index != book.lastChapterIndex {
                            book.lastChapterIndex = aligned.index
                        }
                    }
                }
                // 恢复上次阅读进度（越界时回退到首章）
                var savedIndex = min(max(book.lastChapterIndex, 0), max(result.count - 1, 0))
                // 这本书正在朗读（点迷你条 / 从书架重新进入）：从朗读到的章开始
                let resumeSpoken = listening.isTracking(bookId: book.id) && result.indices.contains(tts.chapterIndex)
                if resumeSpoken { savedIndex = tts.chapterIndex }
                let restored = result[safe: savedIndex]
                await MainActor.run {
                    chapters = result
                    // 目录重新加载：旧的正文 / 失败记录按下标失效
                    chapterTexts = [:]
                    chapterErrors = [:]
                    currentIndex = savedIndex
                    firstLoadedIndex = savedIndex
                    lastLoadedIndex = savedIndex
                    // 滚动进度跟踪重置：首屏不覆盖已保存的页偏移（用户真正滚动后才更新，审计 #9）
                    scrollTracker.segmentFrames = [:]
                    scrollTracker.hasScrolled = false
                    scrollTracker.lastSavedOffset = -1
                    scrollTracker.suppressUntil = Date().addingTimeInterval(0.6)
                    // 恢复退出前页位置（章内字符偏移）；无记录则从章首页开始。
                    // 正在朗读这本书：定位到朗读处（页文本坐标 = 标题头 + 正文偏移）
                    if resumeSpoken, !tts.paragraphs.isEmpty {
                        restorePageOffset = ttsHeaderLength(savedIndex) + tts.speakingOffset
                    } else {
                        restorePageOffset = PagePositionStore.shared.offset(bookId: book.id, chapter: savedIndex)
                    }
                    // 同步 lastPageOffset：PagedReaderView 重建（排版设置变化）时以此定位当前页
                    lastPageOffset = restorePageOffset ?? 0
                    #if canImport(PDFKit)
                    if book.format == .pdf, let url = bookStore.fileURL(for: book) {
                        pdfDocument = PDFDocument(url: url)
                    }
                    #endif
                    if let restored, let text = restored.text {
                        segments = [ReaderChapter(title: restored.title, text: text, url: restored.url)]
                        isLoadingMore = false
                    } else if let restored, restored.isImagePage {
                        // 扫描 / 矢量页：图片由正文区按需渲染，不抓取文本
                        segments = [ReaderChapter(title: restored.title, text: nil, url: restored.url, isImagePage: true)]
                        isLoadingMore = false
                    } else {
                        segments = []
                        isLoadingMore = true
                    }
                    isLoading = false
                    // 目录就绪：正在听这本书时把阅读页挂到会话上（正文经阅读页取、切章转给阅读页跟页）
                    attachToListening()
                    // 目录正常：记下当前章标题与章节数（换源时按章节名对齐进度）
                    if !tocDegraded { recordProgress(savedIndex) }
                    // 书架长按「缓存 / 下载」进入：目录就绪后弹下载面板（一次性）
                    if pendingOpenDownload, !result.isEmpty {
                        pendingOpenDownload = false
                        showDownload = true
                    }
                    scrollToTopTrigger += 1
                    furthestTopOffset = 0
                    suppressTopSentinel = false
                    rearmSentinels()
                }
                // 网络章节需单独抓取正文
                if book.supportsRuleReading, let restored, restored.text == nil {
                    let text = await fetchContentText(for: savedIndex)
                    await MainActor.run {
                        // 同步写入 chapterTexts，供分页模式复用（避免切分页时重复抓取）
                        if let text, !text.isEmpty { chapterTexts[savedIndex] = text }
                        if currentIndex == savedIndex, lastLoadedIndex == savedIndex {
                            segments = [segment(for: restored, index: savedIndex, text: text)]
                        }
                        isLoadingMore = false
                    }
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isLoading = false
                }
            }
        }
    }

    // MARK: - 换源

    /// 网络书（有书源）才能换源；本地书没有书源可换
    private var canSwitchSource: Bool {
        !(book.sourceId?.isEmpty ?? true) && book.bookUrl?.isEmpty == false
    }

    /// 当前阅读进度快照（换源以此对齐）。目录降级为单章时进度不可信，改用书架上保存的进度。
    @MainActor
    private func progressSnapshot() -> Book {
        var snap = book
        if !tocDegraded, let ch = chapters[safe: currentIndex] {
            snap.lastChapterIndex = currentIndex
            snap.lastChapterTitle = ch.rawTitle ?? ch.title
            snap.totalChapterCount = chapters.count
        } else if let stored = bookStore.book(id: book.id) {
            snap.lastChapterIndex = stored.lastChapterIndex
            snap.lastChapterTitle = stored.lastChapterTitle
            snap.totalChapterCount = stored.totalChapterCount
        }
        return snap
    }

    /// 写阅读进度（下标 + 章节原始标题 + 章节数）。目录降级时不写，避免把真实进度覆盖成第 0 章。
    @MainActor
    private func recordProgress(_ index: Int) {
        guard !(book.supportsRuleReading && tocDegraded) else { return }
        if book.supportsRuleReading, let ch = chapters[safe: index] {
            bookStore.updateProgress(bookID: book.id, chapterIndex: index,
                                     chapterTitle: ch.rawTitle ?? ch.title,
                                     totalChapters: chapters.count,
                                     latestChapterTitle: chapters.last?.title)
        } else {
            bookStore.updateProgress(bookID: book.id, chapterIndex: index)
        }
    }

    /// 规则阅读目录 + 失效书源自动切源。
    /// 触发条件：书源被删除 / 被禁用，或目录加载失败且判定为书源自身失效（离线 / 代理类网络错误不算）。
    /// 找不到可用替代时维持原行为：被禁用的书源照常读，被删除的报错（错误页可手动「换源」）。
    @MainActor
    private func fetchRuleChaptersWithRecovery() async throws -> [ReaderChapter] {
        let source = matchedSource()
        if source == nil || source?.enabled == false {
            let reason = source == nil ? "原书源已删除" : "原书源已被禁用"
            if let switched = await attemptAutoSourceSwitch(reason: reason, current: source) {
                return switched
            }
            if source == nil {
                tocDegraded = true
                throw RuleError.unsupportedMode("书源不存在或已删除，可点「换源」改用其它书源继续阅读")
            }
        }
        let fetched = try await fetchRuleChapters()
        if let tocError = fetched.tocError, let source, canAutoSwitch(source),
           await SourceSwitchService.shouldAutoSwitch(after: tocError, source: source) {
            if let switched = await attemptAutoSourceSwitch(reason: "原书源目录加载失败", current: source) {
                return switched
            }
        }
        tocDegraded = fetched.tocError != nil
        return fetched.chapters
    }

    private func canAutoSwitch(_ source: BookSource?) -> Bool {
        guard !autoSwitchTried, !book.autoSwitchOptOut else { return false }
        if let source {
            let kind = SourceSwitchService.kind(of: source)
            if kind == .video || kind == .audio { return false }
        }
        return true
    }

    /// 后台寻找同名同作者的健康书源并切换；成功返回新目录，失败返回 nil（每次会话最多尝试一次）
    @MainActor
    private func attemptAutoSourceSwitch(reason: String, current: BookSource?) async -> [ReaderChapter]? {
        guard canAutoSwitch(current) else { return nil }
        autoSwitchTried = true
        loadingText = "\(reason)\n正在自动寻找可用书源…"
        let snapshot = progressSnapshot()
        let offset = PagePositionStore.shared.offset(bookId: book.id, chapter: snapshot.lastChapterIndex)
        let prepared = await SourceSwitchService.recover(
            book: snapshot, sources: sourceStore.sources, current: current,
            shelf: bookStore.books, pageOffset: offset
        ) { done, total in
            loadingText = "\(reason)\n正在自动换源（\(done)/\(total) 个书源）…"
        }
        guard let prepared else {
            loadingText = "正在加载…"
            return nil
        }
        return await adoptSourceSwitch(prepared, automatic: true, reason: reason)
    }

    /// 落盘换源结果并重置阅读器内与旧书源相关的状态，返回新目录（交给 load(preloaded:) 展示）
    @MainActor
    private func adoptSourceSwitch(_ prepared: PreparedSourceSwitch, automatic: Bool,
                                   reason: String? = nil) async -> [ReaderChapter] {
        // 旧书源的朗读 / 下载 / 漫画 / 视频状态全部作废（朗读只停这本书的，别的书在听不受影响）
        stopListeningIfHere()
        downloadTask?.cancel()
        comicPages = []
        comicReferer = nil
        forceVideoPlayback = false
        let applied = bookStore.applySourceSwitch(prepared)
        book = applied
        loader = nil
        tocDegraded = false
        autoSwitchTried = true
        let name = applied.originName ?? prepared.source.bookSourceName
        let chapterTitle = prepared.entries[safe: prepared.alignment.index]?.title ?? ""
        let detail: String
        switch prepared.alignment.method {
        case .exact, .pureName, .fuzzy, .number:
            detail = "已定位到「\(chapterTitle)」"
        case .ratio, .empty:
            detail = "未能按章节名确认，按进度比例定位到「\(chapterTitle)」"
        }
        switchBanner = SourceSwitchBanner(
            title: automatic ? "\(reason ?? "原书源失效")，已自动切换到「\(name)」" : "已换源到「\(name)」",
            detail: detail, automatic: automatic
        )
        return await mapTocEntries(prepared.entries, source: prepared.source)
    }

    /// 切回上一个书源（撤销换源）
    @MainActor
    private func revertSourceSwitch() {
        let snapshot = progressSnapshot()
        guard let reverted = bookStore.revertSourceSwitch(snapshot) else { return }
        stopListeningIfHere()
        downloadTask?.cancel()
        comicPages = []
        comicReferer = nil
        forceVideoPlayback = false
        // 换源期间读到的章节：原书源目录加载后按标题对齐回来
        pendingRealign = ChapterProgressHint(title: snapshot.lastChapterTitle,
                                             index: snapshot.lastChapterIndex,
                                             total: snapshot.totalChapterCount)
        book = reverted
        loader = nil
        // 用户主动撤销：本次不再自动切源
        autoSwitchTried = true
        switchBanner = nil
        load()
    }

    @ViewBuilder
    private var sourceSwitchBannerView: some View {
        if let banner = switchBanner {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: banner.automatic ? "exclamationmark.arrow.triangle.2.circlepath"
                                                   : "arrow.triangle.2.circlepath")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(banner.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text(banner.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button("撤销") { revertSourceSwitch() }
                    .font(.subheadline.weight(.semibold))
                Button {
                    switchBanner = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .task(id: banner.id) {
                // 非阻塞：8 秒后自动收起，「切回原书源」仍可在右上角菜单里找到
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if switchBanner?.id == banner.id {
                    withAnimation { switchBanner = nil }
                }
            }
        }
    }

    // MARK: - 本地阅读器

    /// 本地书籍章节提取：按格式分发给 LocalBookReader（txt / epub / pdf / docx / mobi / azw3）。
    ///
    /// 读文件、拆章与整本替换净化全部在后台执行（不占主线程，大 TXT + 多条正则规则时界面不卡）：
    /// - 规则只取一次快照（ReplaceRuleStore.Applier），整本用同一组规则、同一顺序；
    /// - 各章之间互不依赖，按 CPU 核数并行处理，结果按原下标写回，章节顺序与串行结果完全一致；
    /// - 规则超时仍按 timeoutMillisecond 跳过并标红（与单章路径相同）。
    private func fetchLocalChapters(at url: URL) async throws -> [ReaderChapter] {
        let format = book.format
        let displayTitle = book.displayTitle
        let bookName = book.title
        return try await Task.detached(priority: .userInitiated) { () -> [ReaderChapter] in
            let raw = try await LocalBookReader.chapters(format: format, title: displayTitle, at: url)
            return Self.applyReplaceRules(to: raw, bookName: bookName)
        }.value
    }

    /// 整本替换净化（后台线程调用；保持章节顺序）
    nonisolated static func applyReplaceRules(to raw: [ReaderChapter], bookName: String) -> [ReaderChapter] {
        let applier = ReplaceRuleStore.shared.applier(bookName: bookName)
        guard !applier.isEmpty, !raw.isEmpty else { return raw }
        func process(_ chapter: ReaderChapter) -> ReaderChapter {
            var copy = ReaderChapter(
                title: applier.title(chapter.title),
                text: chapter.text, url: chapter.url, isVolume: chapter.isVolume,
                image: chapter.image, isImagePage: chapter.isImagePage
            )
            if let text = chapter.text, !text.isEmpty {
                copy.text = applier.content(text)
            }
            return copy
        }
        if raw.count < 4 { return raw.map(process) }
        var output = raw
        let lock = NSLock()
        output.withUnsafeMutableBufferPointer { buffer in
            let base = buffer
            DispatchQueue.concurrentPerform(iterations: raw.count) { i in
                let processed = process(raw[i])
                lock.lock()
                base[i] = processed
                lock.unlock()
            }
        }
        return output
    }

    // MARK: - 规则阅读器

    /// 当前书的后台加载器（按需创建；书源被删除时返回 nil）
    @MainActor
    private func readerLoader() -> ChapterLoader? {
        if let loader { return loader }
        guard let source = matchedSource() else { return nil }
        let created = ChapterLoader(book: book, source: source)
        loader = created
        return created
    }

    /// 规则阅读器目录（对应 legado 的 ruleBookInfo.tocUrl → ruleToc 链路）。
    ///
    /// 抓取、规则解析、JS 全部在 ChapterLoader 的后台队列执行（审计 #1），这里只等结果。
    /// 目录规则缺失 / 解析失败 / 解析为空时，降级为「单章」而不是抛错卡在错误页：
    /// 漫画、影视、单页书源常见这种形态，书籍详情页本身就能当正文页继续走 ruleContent。
    @MainActor
    private func fetchRuleChapters() async throws -> (chapters: [ReaderChapter], tocError: Error?) {
        guard let source = matchedSource() else {
            throw RuleError.unsupportedMode("书源不存在或已删除（sourceId=\(book.sourceId ?? "nil")）")
        }
        guard let bookUrlStr = book.bookUrl, !bookUrlStr.isEmpty else {
            throw RuleError.unsupportedMode("书籍缺少 bookUrl")
        }
        // 每次（重新）加载目录都换新的加载器：书源可能刚被编辑过
        let newLoader = ChapterLoader(book: book, source: source)
        loader = newLoader
        let single = [ReaderChapter(title: book.displayTitle, text: nil,
                                    url: ChapterLoader.absolutize(bookUrlStr, base: source.bookSourceUrl))]
        let entries: [TocEntry]
        do {
            entries = try await newLoader.loadToc()
        } catch {
            print("[BookReader] 目录抓取失败，降级为单章：\(error.localizedDescription)")
            return (single, error)
        }
        // 书源没有目录规则（漫画 / 影视 / 单页书源常见）：单章是正常形态，不算失败
        if entries.isEmpty { return (single, nil) }
        return (await mapTocEntries(entries, source: source), nil)
    }

    /// 目录项 → 阅读章节（「作用于章节标题」的替换规则对网络书同样生效，审计 #13）
    private func mapTocEntries(_ entries: [TocEntry], source: BookSource) async -> [ReaderChapter] {
        // 几千章的标题替换放后台
        let bookName = book.title
        let sourceName = source.bookSourceName
        let sourceUrl = source.bookSourceUrl
        return await Task.detached(priority: .userInitiated) { () -> [ReaderChapter] in
            let store = ReplaceRuleStore.shared
            return entries.map { entry in
                ReaderChapter(
                    title: store.applyTitle(entry.title, bookName: bookName,
                                            sourceName: sourceName, sourceUrl: sourceUrl),
                    text: nil, url: entry.url, isVolume: entry.isVolume, altUrls: entry.altUrls,
                    rawTitle: entry.title
                )
            }
        }.value
    }

    /// 抓取指定网络章节正文（ChapterLoader 后台执行，结果回主线程写状态）。
    /// - Returns: 正文；**nil 表示加载失败**——原因写入 chapterErrors[index]，正文不进任何缓存，
    ///   以便之后自动 / 手动重试（审计 #8：旧实现把「加载失败：…」当正文永久缓存）。
    ///   漫画 / 视频章节返回空串（由 comicPages / forceVideoPlayback 接管显示）。
    @MainActor
    private func fetchContentText(for index: Int) async -> String? {
        guard chapters.indices.contains(index) else { return "" }
        let chapter = chapters[index]
        if let text = chapter.text, !text.isEmpty { return text }
        guard let url = chapter.url, !url.isEmpty else { return chapter.text ?? "" }
        guard let loader = readerLoader() else {
            chapterErrors[index] = "书源不存在或已删除"
            return nil
        }
        chapterErrors[index] = nil
        // 带上章节下标：ChapterLoader 先查磁盘缓存，联网成功后写缓存（审计 #26）
        let result = await loader.loadContent(
            index: index, title: chapter.title, url: url, altUrls: chapter.altUrls,
            nextChapterUrl: chapters[safe: index + 1]?.url
        )
        // 期间目录可能已重新加载：章节地址变了就丢弃结果
        let stillSame = chapters.indices.contains(index) && chapters[index].url == url
        switch result {
        case .text(let text):
            if stillSame {
                chapters[index].text = text
                chapterTexts[index] = text
            }
            comicPages = []
            comicReferer = nil
            return text
        case .comic(let images, let headers, let referer):
            comicPages = images
            comicHeaders = headers
            comicReferer = referer
            return ""
        case .video:
            forceVideoPlayback = true
            return ""
        case .failure(let message):
            if stillSame { chapterErrors[index] = message }
            return nil
        }
    }

    /// 网络章正文对应的段：成功给正文，失败给带错误信息的占位段（滚动模式显示「重试」）
    private func segment(for chapter: ReaderChapter, index: Int, text: String?) -> ReaderChapter {
        if let text {
            return ReaderChapter(title: chapter.title, text: text, url: chapter.url, isImagePage: chapter.isImagePage)
        }
        return ReaderChapter(title: chapter.title, text: nil, url: chapter.url,
                             loadError: chapterErrors[index] ?? "加载失败")
    }

    /// 滚动模式：重试某个加载失败的章节段
    @MainActor
    private func retrySegment(_ chapterIndex: Int) {
        guard !retryingChapters.contains(chapterIndex) else { return }
        retryingChapters.insert(chapterIndex)
        chapterErrors[chapterIndex] = nil
        Task { @MainActor in
            let text = await fetchContentText(for: chapterIndex)
            retryingChapters.remove(chapterIndex)
            let offset = chapterIndex - firstLoadedIndex
            guard segments.indices.contains(offset), let chapter = chapters[safe: chapterIndex] else { return }
            let old = segments[offset]
            var updated = segment(for: chapter, index: chapterIndex, text: text)
            if text != nil { updated.loadError = nil }
            // 保留原段 id，避免 ForEach 整段重建打断滚动
            updated.id = old.id
            segments[offset] = updated
        }
    }

    // MARK: - 替换规则变化（审计 #26）

    /// 替换规则变化后，已加载章节立即按新规则重新生成显示文本：
    /// - 网络书：用磁盘缓存的原文重新应用规则（没有缓存的章重新抓取），标题按 rawTitle 重算；
    /// - 本地书：重新解析本地文件并应用规则（本地文件就是原文）。
    /// 分页模式清空分页缓存并整体重排，停在当前章的同一偏移附近。
    @MainActor
    private func reapplyReplaceRules() {
        guard !chapters.isEmpty, !isLoading, errorMessage == nil else { return }
        replaceGeneration += 1
        let generation = replaceGeneration
        if book.supportsRuleReading {
            reapplyNetworkRules(generation)
        } else if let url = bookStore.fileURL(for: book) {
            reapplyLocalRules(at: url, generation)
        }
    }

    @MainActor
    private func reapplyNetworkRules(_ generation: Int) {
        guard let loader = readerLoader() else { return }
        let snapshot = chapters
        Task { @MainActor in
            // ① 章节名
            let rawTitles = snapshot.map { $0.rawTitle }
            let newTitles = await Task.detached(priority: .userInitiated) { () -> [String?] in
                rawTitles.map { raw in raw.map { loader.displayTitle(fromRaw: $0) } }
            }.value
            guard generation == replaceGeneration, chapters.count == snapshot.count else { return }
            for i in chapters.indices {
                if let title = newTitles[i], title != chapters[i].title, chapters[i].url == snapshot[i].url {
                    chapters[i] = chapters[i].retitled(title)
                }
            }
            for k in segments.indices {
                if let ch = chapters[safe: firstLoadedIndex + k], segments[k].title != ch.title {
                    segments[k] = segments[k].retitled(ch.title)
                }
            }

            // ② 正文：当前章优先，其余已加载章依次处理
            var targets = Set(chapterTexts.keys)
            for i in chapters.indices where chapters[i].text != nil { targets.insert(i) }
            if !segments.isEmpty {
                for i in firstLoadedIndex...(firstLoadedIndex + segments.count - 1) { targets.insert(i) }
            }
            let ordered = targets.filter { chapters.indices.contains($0) }
                .sorted { abs($0 - currentIndex) < abs($1 - currentIndex) }
            for idx in ordered {
                guard generation == replaceGeneration, chapters.indices.contains(idx) else { return }
                let ch = chapters[idx]
                guard !ch.isImagePage, let url = ch.url, !url.isEmpty else { continue }
                let display = await loader.redisplay(index: idx, url: url)
                guard generation == replaceGeneration, chapters.indices.contains(idx),
                      chapters[idx].url == url else { return }
                let segOffset = idx - firstLoadedIndex
                let inSegments = segments.indices.contains(segOffset)
                if let display {
                    chapters[idx].text = display
                    chapterTexts[idx] = display
                    if inSegments, segments[segOffset].loadError == nil {
                        segments[segOffset] = ReaderChapter(id: segments[segOffset].id, title: chapters[idx].title,
                                                            text: display, url: url)
                    }
                } else {
                    // 没有原文缓存（例如缓存被清除）：丢掉旧显示文本，需要时重新抓取
                    chapters[idx].text = nil
                    chapterTexts[idx] = nil
                    if inSegments, segments[segOffset].loadError == nil {
                        let text = await fetchContentText(for: idx)
                        guard generation == replaceGeneration else { return }
                        let offset = idx - firstLoadedIndex
                        if segments.indices.contains(offset), let chapter = chapters[safe: idx] {
                            var updated = segment(for: chapter, index: idx, text: text)
                            updated.id = segments[offset].id
                            segments[offset] = updated
                        }
                    } else if idx == currentIndex {
                        _ = await ensureChapterText(idx)
                    }
                }
            }
            guard generation == replaceGeneration else { return }
            reflowAfterTextChange()
        }
    }

    @MainActor
    private func reapplyLocalRules(at url: URL, _ generation: Int) {
        Task { @MainActor in
            guard let result = try? await fetchLocalChapters(at: url) else { return }
            guard generation == replaceGeneration, result.count == chapters.count else { return }
            var updated = result
            for i in updated.indices { updated[i].id = chapters[i].id }
            chapters = updated
            for k in segments.indices {
                guard let ch = chapters[safe: firstLoadedIndex + k] else { continue }
                let old = segments[k]
                segments[k] = ReaderChapter(id: old.id, title: ch.title, text: ch.isImagePage ? nil : ch.text,
                                            url: ch.url, isImagePage: ch.isImagePage, loadError: old.loadError)
            }
            for key in Array(chapterTexts.keys) {
                if let text = chapters[safe: key]?.text, !text.isEmpty { chapterTexts[key] = text }
            }
            reflowAfterTextChange()
        }
    }

    /// 正文变化后的重排：分页缓存按「章下标 + 文本长度」命中，替换后长度可能不变，必须清空；
    /// 分页模式整体重建并停在当前偏移附近。
    @MainActor
    private func reflowAfterTextChange() {
        paginator.invalidate()
        if settings.pageMode == .page {
            restorePageOffset = lastPageOffset
            reflowToken += 1
        }
    }

    /// 分页模式：重试某个加载失败的章节
    @MainActor
    private func retryPagedChapter(_ chapterIndex: Int) {
        chapterErrors[chapterIndex] = nil
        Task { _ = await ensureChapterText(chapterIndex) }
    }
}

// MARK: - 阅读菜单（Phase 2：顶栏 / 底栏 / 听书悬浮条 / 设置面板）

extension BookReaderView {
    // MARK: 显隐

    /// 顶栏：菜单打开，或加载中 / 读取失败（保证始终有「返回」可点）
    private var topBarVisible: Bool {
        activePanel == nil && (menuVisible || isLoading || errorMessage != nil)
    }

    /// 点中央（或菜单 / 面板打开时点任意处）：面板打开先收面板，否则切换菜单
    @MainActor
    private func handleMenuTap() {
        if activePanel != nil {
            activePanel = nil
            return
        }
        menuVisible.toggle()
    }

    /// 滚动模式点按：菜单 / 面板打开时点任意处收起；否则只有中央区域呼出菜单
    @MainActor
    private func handleScrollTap(at location: CGPoint, in size: CGSize) {
        guard settings.pageMode == .scroll else { return }
        if menuVisible || activePanel != nil {
            handleMenuTap()
            return
        }
        if abs(location.x - size.width / 2) < size.width / 6 &&
            abs(location.y - size.height / 2) < size.height / 3 {
            menuVisible = true
        }
    }

    @MainActor
    private func openPanel(_ kind: ReaderSettingsPanel.Kind) {
        menuVisible = false
        activePanel = kind
    }

    /// 菜单跟随阅读主题的明暗（夜间用深色材质）
    private var chromeScheme: ColorScheme { settings.isNight ? .dark : .light }

    // MARK: 顶栏

    @ViewBuilder
    private var topChrome: some View {
        if topBarVisible {
            ReaderTopBar(
                title: book.displayTitle,
                subtitle: topSubtitle,
                onBack: { dismiss() },   // 阅读位置由 .onDisappear 统一保存
                onTitleTap: isLoading ? nil : { showBookDetail = true }
            ) {
                topTrailing
            }
            .environment(\.colorScheme, chromeScheme)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var topSubtitle: String? {
        if isLoading { return nil }
        if let title = currentChapter?.title, !title.isEmpty { return title }
        return book.supportsRuleReading ? book.originName : nil
    }

    @ViewBuilder
    private var topTrailing: some View {
        if canSwitchSource {
            ReaderTopIcon(systemImage: "arrow.triangle.2.circlepath", label: "换源") {
                showSourceSwitch = true
            }
        }
        Menu {
            moreMenuContent
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body.weight(.medium))
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("更多")
    }

    /// 顶栏 ⋯：刷新本章 / 下载 / 切回原书源 / 替换净化开关 / 打开原网页
    @ViewBuilder
    private var moreMenuContent: some View {
        Button {
            addBookmarkHere()
        } label: {
            Label("添加书签", systemImage: "bookmark")
        }
        .disabled(chapters.isEmpty || isLoading || !comicPages.isEmpty)
        Button {
            menuVisible = false
            showTextSearch = true
        } label: {
            Label("搜索全文", systemImage: "text.magnifyingglass")
        }
        .disabled(chapters.isEmpty || isLoading || !comicPages.isEmpty)
        if book.supportsRuleReading {
            Button {
                refreshCurrentChapter()
            } label: {
                Label("刷新本章", systemImage: "arrow.clockwise")
            }
            .disabled(currentChapter?.url?.isEmpty != false || isLoading)
        }
        Button {
            menuVisible = false
            showDownload = true
        } label: {
            Label("下载 / 缓存", systemImage: "square.and.arrow.down")
        }
        .disabled(chapters.isEmpty)
        if let rec = book.sourceSwitch, rec.sourceId?.isEmpty == false {
            Button {
                revertSourceSwitch()
            } label: {
                Label("切回原书源「\(rec.originName ?? "上一个书源")」", systemImage: "arrow.uturn.backward")
            }
        }
        Toggle(isOn: $replaceStore.isGloballyEnabled) {
            Label("替换净化", systemImage: "wand.and.stars")
        }
        if let page = originalWebPage {
            Button {
                webPage = page
            } label: {
                Label("打开原网页", systemImage: "safari")
            }
        }
    }

    /// 原网页：当前章地址（去掉 legado `,{选项}`），没有则书籍详情页地址；本地书没有
    private var originalWebPage: ReaderWebPage? {
        if let raw = currentChapter?.url, let url = Self.webURL(from: raw) {
            return ReaderWebPage(title: currentChapter?.title ?? book.displayTitle, url: url)
        }
        if let raw = book.bookUrl, let url = Self.webURL(from: raw) {
            return ReaderWebPage(title: book.displayTitle, url: url)
        }
        return nil
    }

    static func webURL(from raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let options = text.range(of: ",{") { text = String(text[..<options.lowerBound]) }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// 刷新本章：丢掉本章内存正文与磁盘缓存，重新从书源抓取
    @MainActor
    private func refreshCurrentChapter() {
        let index = currentIndex
        guard chapters.indices.contains(index), let url = chapters[index].url, !url.isEmpty else { return }
        menuVisible = false
        ChapterCache.shared.remove(book: book, index: index)
        chapters[index].text = nil
        chapterTexts[index] = nil
        chapterErrors[index] = nil
        paginator.invalidate()
        if settings.pageMode == .page {
            restorePageOffset = lastPageOffset
            Task { @MainActor in
                _ = await ensureChapterText(index)
                reflowAfterTextChange()
            }
        } else {
            retrySegment(index)
        }
    }

    // MARK: 底部（设置面板 / 听书悬浮条 / 菜单底栏）

    /// 底部 inset：设置面板（实时预览）或听书悬浮条。悬浮条在菜单打开时只隐去不撤位，
    /// 避免每次呼出菜单都改变正文尺寸（分页模式会重排）。
    @ViewBuilder
    private var bottomInset: some View {
        if let panel = activePanel {
            ReaderSettingsPanel(settings: settings, kind: panel, onClose: { activePanel = nil })
                .id(panel)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        } else if listeningHere, !isLoading, errorMessage == nil {
            listeningFloatingRow
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
                .opacity(menuVisible ? 0 : 1)
                .allowsHitTesting(!menuVisible)
        }
    }

    @ViewBuilder
    private var bottomChrome: some View {
        if menuVisible, activePanel == nil, !isLoading, errorMessage == nil {
            VStack(spacing: 8) {
                HStack {
                    Spacer()
                    ReaderFloatingChip(title: settings.isNight ? "日间" : "夜间",
                                       systemImage: settings.isNight ? "sun.max" : "moon") {
                        settings.isNight.toggle()
                        settings.save()
                    }
                }
                .padding(.horizontal, 12)
                readerBottomBar
            }
            .environment(\.colorScheme, chromeScheme)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var readerBottomBar: some View {
        ReaderBottomBar(
            header: { bottomBarListeningHeader },
            slider: chapterSlider
        ) {
            bottomButtons
        }
    }

    private var chapterSlider: ReaderChapterSlider? {
        guard !chapters.isEmpty else { return nil }
        return ReaderChapterSlider(
            index: currentIndex,
            count: chapters.count,
            titleFor: { chapters[safe: $0]?.title ?? "" },
            onPrevious: { userJump(to: currentIndex - 1) },
            onNext: { userJump(to: currentIndex + 1) },
            onCommit: { userJump(to: $0) }
        )
    }

    /// 菜单打开且正在听这本书：完整播放控件并入底栏顶部（自由浏览时上方再加两个跟读按钮）
    @ViewBuilder
    private var bottomBarListeningHeader: some View {
        if listeningHere {
            VStack(spacing: 8) {
                if !follow.isFollowing {
                    listeningBrowseButtons
                }
                SpeechPlayerBar(tts: tts, foreground: settings.effectiveForeground, embedded: true)
                Divider()
            }
        }
    }

    @ViewBuilder
    private var bottomButtons: some View {
        ReaderBarButton(title: "目录", systemImage: "list.bullet") {
            menuVisible = false
            showChapterList = true
        }
        .disabled(chapters.isEmpty)
        if comicPages.isEmpty {
            // 点按开始 / 停止朗读；长按 → 语速 / 音色 / 定时（legado：长按朗读进朗读设置）
            ReaderBarButton(title: "朗读", systemImage: "headphones", isOn: listeningHere) {
                startListening()
            }
            .disabled(chapters.isEmpty)
            .contextMenu {
                SpeechOptionsMenuContent(tts: tts)
            }
            ReaderBarButton(title: "界面", systemImage: "textformat.size") {
                openPanel(.appearance)
            }
        }
        ReaderBarButton(title: "设置", systemImage: "gearshape") {
            openPanel(.behaviour)
        }
    }

    /// 菜单收起时的单行听书条：跟读时 = 章名 + 段落进度（点 → 呼出菜单看完整控件）；
    /// 自由浏览时 = 「回到朗读处」「从此处续播」。右侧恒为 播放/暂停 + 停止。
    private var listeningFloatingRow: some View {
        HStack(spacing: 8) {
            if follow.isFollowing {
                Button {
                    menuVisible = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "headphones")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tts.chapterTitle(tts.chapterIndex))
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(listeningStatusText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("打开听书控件")
            } else {
                let direction = ListeningFollowTracker.direction(
                    viewChapter: currentIndex, viewOffset: lastPageOffset,
                    spokenChapter: tts.chapterIndex, spokenOffset: spokenPageOffset())
                Button {
                    snapBackToSpeech()
                } label: {
                    Label("回到朗读处", systemImage: direction == .behind ? "arrow.up.circle" : "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button {
                    resumeListeningHere()
                } label: {
                    Label("从此处续播", systemImage: "play.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer(minLength: 0)
            }
            Button {
                tts.togglePlayPause()
            } label: {
                Image(systemName: tts.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel(tts.isPlaying ? "暂停" : "播放")
            Button {
                listening.stop()
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 30, height: 36)
            }
            .accessibilityLabel("停止听书")
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(settings.effectiveForeground)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, chromeScheme)
    }

    private var listeningStatusText: String {
        if let failure = tts.loadFailure { return failure }
        if tts.isLoading { return "正在加载章节…" }
        guard !tts.paragraphs.isEmpty else { return tts.isPlaying ? "朗读中" : "已暂停" }
        let sleep = tts.sleepAtChapterEnd ? " · 本章结束停" : (tts.hasSleepTimer ? " · 定时中" : "")
        return "\(tts.isPlaying ? "朗读中" : "已暂停") · \(tts.paragraphIndex + 1)/\(tts.paragraphs.count)\(sleep)"
    }

    // MARK: 音量键翻页

    /// 只在左右翻页、开关打开、正文页、本书没在朗读时接管音量键
    private var volumePagerWanted: Bool {
        settings.volumeKeyPaging && settings.pageMode == .page && countedVisible
            && !listeningHere && !isLoading && errorMessage == nil && comicPages.isEmpty
    }

    @MainActor
    private func updateVolumePager() {
        if volumePagerWanted {
            volumePager.onTurn = { forward in
                turnForward = forward
                turnToken += 1
            }
            volumePager.start()
        } else {
            volumePager.stop()
        }
    }
}

// MARK: - Phase 3 阅读扩展：书签 / 书内全文搜索 / 长按段落朗读

extension BookReaderView {
    /// 弹出层与提示：全文搜索 sheet、分页模式长按段落菜单、轻提示。
    /// 单独一段泛型函数，不往 presentations / chromeLayers 里加修饰符（类型检查上限）。
    func extrasLayer<V: View>(_ content: V) -> some View {
        content
            .sheet(isPresented: $showTextSearch) { textSearchSheet }
            .confirmationDialog("段落", isPresented: paragraphDialogShown,
                                titleVisibility: .hidden, presenting: paragraphTarget) { target in
                paragraphDialogButtons(target)
            }
            .overlay(alignment: .bottom) { toastView }
    }

    private var paragraphDialogShown: Binding<Bool> {
        Binding(get: { paragraphTarget != nil }, set: { if !$0 { paragraphTarget = nil } })
    }

    @ViewBuilder
    private func paragraphDialogButtons(_ target: ReaderParagraphTarget) -> some View {
        Button("从这里朗读") { handleParagraphAction(.listen, chapter: target.chapter, offset: target.bodyOffset, text: target.text) }
        Button("在此添加书签") { handleParagraphAction(.bookmark, chapter: target.chapter, offset: target.bodyOffset, text: target.text) }
        Button("复制本段") { handleParagraphAction(.copy, chapter: target.chapter, offset: target.bodyOffset, text: target.text) }
        Button("取消", role: .cancel) {}
    }

    @ViewBuilder
    private var toastView: some View {
        if let text = readerToast {
            ReaderToast(text: text)
                .allowsHitTesting(false)
        }
    }

    private var textSearchSheet: some View {
        BookTextSearchView(
            model: textSearch,
            chapterTitles: chapters.map(\.title),
            canFetch: book.supportsRuleReading,
            textFor: { index, fetch in await searchableText(index, fetch: fetch) },
            onJump: { hit in jumpToPosition(chapter: hit.chapter, bodyOffset: hit.offset) }
        )
    }

    // MARK: 正文（滚动模式逐段）

    func segmentParagraphs(_ text: String, chapterIndex: Int, highlightLine: Int? = nil) -> some View {
        ReaderParagraphsText(
            chapter: chapterIndex,
            text: text,
            font: settings.textFont,
            tracking: CGFloat(settings.letterSpacing),
            lineSpacing: settings.lineSpacing,
            color: settings.effectiveForeground,
            frames: paragraphFrames,
            highlightLine: highlightLine,
            onAction: { action, offset, line in
                handleParagraphAction(action, chapter: chapterIndex, offset: offset, text: line)
            }
        )
        .equatable()
    }

    // MARK: 长按段落

    /// 分页模式长按：页文本偏移 → 正文偏移 → 所在段落，弹操作菜单
    @MainActor
    func handlePageLongPress(_ chapterIdx: Int, _ pageOffset: Int) {
        guard chapters.indices.contains(chapterIdx), activePanel == nil, !menuVisible else { return }
        let text = displayedText(chapterIdx)
        guard !text.isEmpty else { return }
        let body = max(0, pageOffset - ttsHeaderLength(chapterIdx))
        let start = BookTextSearch.paragraphStart(in: text, at: body)
        let paragraph = BookTextSearch.lines(text).first(where: { $0.offset == start })?.text ?? ""
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        paragraphTarget = ReaderParagraphTarget(chapter: chapterIdx, bodyOffset: start, text: paragraph)
    }

    @MainActor
    func handleParagraphAction(_ action: ReaderParagraphAction, chapter: Int, offset: Int, text: String) {
        paragraphTarget = nil
        switch action {
        case .listen:
            // 与「从此处续播」同一路径：同一本书不打断定时停止，跟读状态重置为跟读
            beginListening(chapter: chapter, bodyOffset: offset)
        case .bookmark:
            addBookmark(chapter: chapter, bodyOffset: offset)
        case .copy:
            UIPasteboard.general.string = text
            showToast("已复制本段")
        }
    }

    // MARK: 书签

    /// 顶栏 ⋯「添加书签」：当前页（分页）/ 当前阅读位置（滚动，按滚动比例估算）
    @MainActor
    func addBookmarkHere() {
        menuVisible = false
        if settings.pageMode == .scroll { updateScrollProgress() }
        addBookmark(chapter: currentIndex, bodyOffset: visibleBodyOffset())
    }

    @MainActor
    func addBookmark(chapter: Int, bodyOffset: Int) {
        guard let ch = chapters[safe: chapter] else { return }
        let text = displayedText(chapter)
        let excerpt = text.isEmpty ? "" : BookTextSearch.excerpt(of: text, at: bodyOffset)
        BookmarkStore.shared.add(bookId: book.id, chapterIndex: chapter, chapterTitle: ch.title,
                                 offset: bodyOffset, excerpt: excerpt)
        showToast("已添加书签")
    }

    @MainActor
    func jumpToBookmark(_ mark: Bookmark) {
        guard let chapter = BookmarkStore.resolveChapter(mark, titles: chapters.map(\.title)) else { return }
        // 章名对不上（换源 / 目录变化后退回了下标）时偏移不可信，落到章首
        let sameChapter = chapters[safe: chapter]?.title == mark.chapterTitle
        jumpToPosition(chapter: chapter, bodyOffset: sameChapter ? mark.offset : 0)
    }

    // MARK: 跳转到章内位置

    /// 跳到某章正文偏移处（书签 / 搜索结果）。分页：重建翻页器定位到含该偏移的页；滚动：滚到所在段。
    @MainActor
    func jumpToPosition(chapter: Int, bodyOffset: Int) {
        guard chapters.indices.contains(chapter) else { return }
        menuVisible = false
        if listeningHere {
            follow.userJumped(toChapter: chapter, spokenChapter: tts.chapterIndex)
            browsePage = nil
        }
        let pageOffset = ttsHeaderLength(chapter) + max(0, bodyOffset)
        if settings.pageMode == .page {
            Task { @MainActor in
                _ = await ensureChapterText(chapter)
                currentIndex = chapter
                lastPageOffset = pageOffset
                restorePageOffset = pageOffset
                recordProgress(chapter)
                PagePositionStore.shared.save(bookId: book.id, chapter: chapter, offset: pageOffset)
                // .id 变化 → 全新翻页器，以 initialPageOffset 定位（与排版设置变化同一路径）
                reflowToken += 1
            }
        } else {
            switchTo(index: chapter)
            Task { @MainActor in
                // 等切章后的回顶与正文渲染（网络章先取正文）
                _ = await ensureChapterText(chapter)
                try? await Task.sleep(nanoseconds: 450_000_000)
                scrollJumpTarget = scrollAnchor(chapter: chapter, bodyOffset: bodyOffset)
                scrollJumpToken += 1
            }
        }
    }

    /// 滚动模式定位 id：听书逐段渲染的章用 tts 段 id，否则用逐段正文的段起点 id
    private func scrollAnchor(chapter: Int, bodyOffset: Int) -> String {
        let start = BookTextSearch.paragraphStart(in: displayedText(chapter), at: bodyOffset)
        return ReaderParagraphsText.anchorID(chapter: chapter, offset: start)
    }

    // MARK: 搜索取文

    /// 某章当前显示用正文（已应用替换规则）；未加载返回空串
    private func displayedText(_ index: Int) -> String {
        if let t = chapterTexts[index], !t.isEmpty { return t }
        if let t = chapters[safe: index]?.text, !t.isEmpty { return t }
        return ""
    }

    /// 全文搜索取文：内存 → 磁盘缓存（按当前替换规则重新生成）→（勾选时）联网抓取。
    /// 不写阅读器状态，避免搜索几千章时反复刷新正文视图。
    @MainActor
    func searchableText(_ index: Int, fetch: Bool) async -> String? {
        guard let chapter = chapters[safe: index], !chapter.isImagePage else { return nil }
        let shown = displayedText(index)
        if !shown.isEmpty { return shown }
        guard let url = chapter.url, !url.isEmpty, let loader = readerLoader() else { return nil }
        if let cached = await loader.redisplay(index: index, url: url) { return cached }
        guard fetch else { return nil }
        let result = await loader.loadContent(index: index, title: chapter.title, url: url,
                                              altUrls: chapter.altUrls,
                                              nextChapterUrl: chapters[safe: index + 1]?.url)
        if case .text(let text) = result { return text }
        return nil
    }

    // MARK: 视频换源

    /// 视频页换源：落盘换源结果，以新书源重建视频页（新书源仍是视频源时继续走 VideoReaderView）
    @MainActor
    func adoptVideoSourceSwitch(_ prepared: PreparedSourceSwitch) {
        let applied = bookStore.applySourceSwitch(prepared)
        loader = nil
        forceVideoPlayback = false
        didLoad = false
        videoStartIndex = applied.lastChapterIndex
        book = applied
    }

    // MARK: 轻提示

    @MainActor
    func showToast(_ text: String) {
        withAnimation { readerToast = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if readerToast == text { withAnimation { readerToast = nil } }
        }
    }
}

/// 「打开原网页」目标
struct ReaderWebPage: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
}

// MARK: - 预览

struct BookReaderView_Previews: PreviewProvider {
    static var previews: some View {
        BookReaderView(book: Book(
            id: "1",
            title: "示例书",
            author: "作者",
            format: .txt,
            fileRelativePath: nil,
            remoteURL: nil,
            addedAt: Date()
        ))
            .environmentObject(BookSourceStore())
            .environmentObject(BookStore())
            .environmentObject(ReaderSettings.shared)
    }
}

// MARK: - 换源辅助类型

/// 换源 / 自动切源提示条
struct SourceSwitchBanner: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let detail: String
    let automatic: Bool
}

/// 待对齐的阅读进度（切回原书源时使用）
struct ChapterProgressHint: Equatable {
    let title: String?
    let index: Int
    let total: Int?
}

// MARK: - 听书：用户滚动检测

/// 听书时检测「用户拖动正文」（程序 scrollTo 不算）：iOS 18 用 onScrollPhaseChange，iOS 17 用拖动手势兜底
private struct UserScrollDetector: ViewModifier {
    let enabled: Bool
    /// 用户开始拖动正文 → 自由浏览
    let onUserScroll: () -> Void
    /// 用户仍在与正文交互（减速结束、松手）→ 顺延自动恢复
    let onInteraction: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { oldPhase, phase in
                guard enabled else { return }
                if phase == .interacting {
                    onUserScroll()
                } else if oldPhase == .interacting || oldPhase == .decelerating {
                    // 拖动 / 惯性结束：从这一刻起算静置时间（程序 scrollTo 的 .animating 不算）
                    onInteraction()
                }
            }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { _ in
                        if enabled { onUserScroll() }
                    }
                    .onEnded { _ in
                        if enabled { onInteraction() }
                    }
            )
        }
    }
}
