import SwiftUI
import UIKit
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
    let book: Book

    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var settings: ReaderSettings
    /// 听书控制器（系统朗读，逐段读、自动连章）
    @StateObject private var tts = SpeechController()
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
    @State private var showSettings = false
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
    /// 沉浸模式下的控制层显隐（单击中央切换）。注意：这是运行时状态，非持久化设置。
    @State private var immersiveChromeVisible = false
    /// 排版重排令牌：任一阅读设置变化时自增，驱动 PagedReaderView 强制重排
    /// （改字号/字距/行距/背景/日夜间 → 当前页立即重新分页，不再「仅往后翻页才生效」）。
    @State private var reflowToken = 0
    /// 首次进入分页模式时的章内字符偏移（恢复退出前页面；nil → 章首页）
    @State private var restorePageOffset: Int? = nil
    /// 最近一次翻页完成时的章内页偏移，用于退出时保存页位置
    @State private var lastPageOffset: Int = 0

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

    /// 连续加载的章节段上限，防止超长阅读会话内存无限增长
    private let maxSegments = 25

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
        // 视频书源：整页走独立视频阅读器，不触碰文本引擎
        // （文本阅读器对 ruleContent 结果一律走文本清洗，会把播放地址当正文）
        // isVideoLike 同时覆盖缺失 bookSourceType 的第三方视频站书源。
        if let videoSource = matchedSource(), !videoSource.isComicLike,
           forceVideoPlayback || videoSource.isVideoLike {
            return AnyView(VideoReaderView(book: book, source: videoSource))
        }
        return AnyView(bodyContent)
    }

    @ViewBuilder
    private var bodyContent: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("正在加载…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = errorMessage {
                    VStack(spacing: 18) {
                        ContentUnavailableView {
                            Label("读取失败", systemImage: "exclamation.triangle")
                        } description: {
                            Text(error)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Button("重试") { load() }
                            .buttonStyle(.borderedProminent)
                            .padding(.bottom, 40)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !comicPages.isEmpty {
                    ComicPagesView(pages: comicPages,
                                   headers: comicHeaders,
                                   title: currentChapter?.title ?? book.displayTitle,
                                   referer: comicReferer)
                } else {
                    // 正文区：按翻页模式渲染。沉浸模式下用 GeometryReader 包裹以获取尺寸，
                    // 通过 SpatialTapGesture 识别「单击中央」切换控制层显隐（沉浸式交互）。
                    GeometryReader { geo in
                        readerContent
                            .simultaneousGesture(
                                SpatialTapGesture().onEnded { value in
                                    // 页面模式（PagedReaderView）的中央切换由原生 UITapGestureRecognizer 处理，
                                    // 因为 SwiftUI 手势会被 UIPageViewController 的 pan/卷页手势吞掉；
                                    // 滚动模式下才由这里的 SpatialTapGesture 处理。
                                    guard settings.isImmersive, settings.pageMode == .scroll else { return }
                                    let size = geo.size
                                    if abs(value.location.x - size.width / 2) < size.width / 6 &&
                                       abs(value.location.y - size.height / 2) < size.height / 3 {
                                        immersiveChromeVisible.toggle()
                                    }
                                }
                            )
                    }
                }
            }
            .background(settings.effectiveBackground)
            .safeAreaInset(edge: .bottom) {
                // 设置面板打开时以底部 inset 承载（正文自动上移，面板不遮挡正文 → live preview 可见）；
                // 否则显示阅读工具栏（沉浸时按 chrome 显隐）。听书时控制条常驻其上。
                VStack(spacing: 8) {
                    if tts.isActive {
                        SpeechPlayerBar(tts: tts, foreground: settings.effectiveForeground)
                            .padding(.horizontal, 12)
                    }
                    if showSettings {
                        ReaderSettingsPanel(settings: settings, onClose: { showSettings = false })
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                    } else if chromeVisible {
                        readerToolbar
                    }
                }
            }
            .sheet(isPresented: $showChapterList) { chapterListSheet }
            .sheet(isPresented: $showDownload) { downloadSheet }
            .sheet(isPresented: $showDownloadShare) {
                if let url = downloadURL {
                    ShareSheet(items: [url])
                }
            }
            .navigationTitle(currentChapter?.title ?? book.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            // 全阅读器只保留一个退出入口：隐藏系统返回按钮，由下面唯一的「返回」承担。
            // 加载 / 错误 / 漫画态 chromeVisible 强制为 true，保证该按钮始终可见可用。
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        dismiss()   // 阅读位置由 .onDisappear 统一保存
                    } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                }
            }
            .toolbar(chromeVisible ? .visible : .hidden, for: .navigationBar)
            .statusBarHidden(!chromeVisible)
            // 排版设置变化（字号/字距/行距/背景/日夜间/字体等）→ 记录当前页字符 offset →
            // 自增重排令牌。令牌驱动 PagedReaderView 的 .id() **全量重建**（等价于「退出返回」的
            // 全新 makeUIViewController），确保在当前页**立即**生效。
            // 注：用 onChange(排版指纹) 而非 onReceive(objectWillChange) —— 后者在属性**改前**触发，
            // 且对非排版设置（翻页模式/动画/沉浸）也误触发重建，故排除。
            .onChange(of: layoutFingerprint) { _, _ in
                if settings.pageMode == .page {
                    restorePageOffset = lastPageOffset
                }
                reflowToken += 1
            }
            // 沉浸「单击中央」切换控制层显隐（chromeVisible）会改变 safe area → 阅读区尺寸变化。
            // 与排版设置一致，纳入 .id 全量重建并定位当前页——否则依赖 viewDidLayoutSubviews 的
            // 尺寸回调（chrome 显隐动画下时序不可靠），页面内容不保持当前页。
            .onChange(of: immersiveChromeVisible) { _, _ in
                if settings.pageMode == .page {
                    restorePageOffset = lastPageOffset
                }
                reflowToken += 1
            }
            // 开关沉浸模式（settings.isImmersive）同样改变 chrome 显隐 → 尺寸变化：
            // 一并纳入 .id 重建（双保险），避免仅依赖 viewDidLayoutSubviews 时序。
            .onChange(of: settings.isImmersive) { _, _ in
                if settings.pageMode == .page {
                    restorePageOffset = lastPageOffset
                }
                reflowToken += 1
            }
            .onAppear {
                // 避免 sheet dismiss 等原因导致重复加载、进度被重置
                if !didLoad {
                    didLoad = true
                    load()
                }
            }
            .onDisappear {
                saveCurrentPagePosition()
                tts.stop()
            }
            .onChange(of: tts.paragraphIndex) { _, _ in followSpeechInPagedMode() }
            .onChange(of: tts.paragraphs.count) { _, _ in followSpeechInPagedMode() }
            // 长段落按字跟页：控制器节流发布段内朗读位置（不走 @Published，避免整页重算）
            .onReceive(tts.speakingOffsetSubject) { offset in followSpeechInPagedMode(bodyOffset: offset) }
            .onChange(of: settings.pageMode) { _, mode in
                if mode == .page {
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
                // 沉浸「单击中央」：页面模式下由原生 tap 手势触发
                onImmersiveTap: { immersiveChromeVisible.toggle() }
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
                            } else if tts.isActive, tts.chapterIndex == chapterIndex, !tts.paragraphs.isEmpty {
                                // 听书中：按段渲染，高亮正在朗读的段落，便于自动滚动跟读
                                ttsParagraphsView
                            } else {
                                Text(segment.text?.isEmpty == false ? segment.text! : "（本章无内容）")
                                    .font(settings.textFont)
                                    .tracking(CGFloat(settings.letterSpacing))
                                    .lineSpacing(settings.lineSpacing)
                                    .multilineTextAlignment(.leading)
                                    .foregroundStyle(settings.effectiveForeground)
                                    .textSelection(.enabled)
                            }
                            // 本章末尾锚点：上一章前插后用于保持视口
                            Color.clear
                                .frame(height: 1)
                                .id("segEnd-\(chapterIndex)")
                        }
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
            .onChange(of: tts.paragraphIndex) { _, index in
                guard tts.isActive, settings.pageMode == .scroll, tts.chapterIndex == currentIndex else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("tts-p-\(index)", anchor: .center)
                }
            }
            .onChange(of: scrollToTopTrigger) { _, _ in
                withAnimation { proxy.scrollTo("topAnchor", anchor: .top) }
            }
            // iOS 18 主触发：onScrollGeometryChange（滚动与内容增长都会触发）。
            // iOS 17 由上方 onPreferenceChange 兜底。
            .modifier(ScrollGeometryTriggerModifier(
                proxy: proxy,
                lastScrollGeo: $lastScrollGeo,
                evaluate: { [self] proxy in self.evaluatePreload(proxy: proxy) }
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
        bookStore.updateProgress(bookID: book.id, chapterIndex: chapterIdx)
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

    /// 控制层（导航栏 / 状态栏 / 底部工具栏）是否可见：
    /// 非沉浸恒可见；沉浸时由「单击中央」切换（immersiveChromeVisible）。
    private var chromeVisible: Bool {
        // 加载中 / 读取失败 / 漫画图片页强制显示导航栏：否则沉浸模式下控制层隐藏，
        // 这些页面既没有系统返回按钮也没有自定义按钮，用户会被卡在这一页。
        if isLoading || errorMessage != nil || !comicPages.isEmpty { return true }
        return !settings.isImmersive || immersiveChromeVisible
    }

    /// 退出阅读时保存页位置（章 + 当前页字符偏移），下次进入恢复到退出前页面
    @MainActor
    private func saveCurrentPagePosition() {
        PagePositionStore.shared.save(bookId: book.id, chapter: currentIndex, offset: lastPageOffset)
    }

    // MARK: - 工具栏（上一章 / 下一章）

    private var readerToolbar: some View {
        HStack(spacing: 4) {
            Button {
                if settings.pageMode == .page { goToChapter(currentIndex - 1) }
                else { switchTo(index: currentIndex - 1) }
            } label: {
                Image(systemName: "chevron.up")
                    .frame(width: 44, height: 44)
            }
            .disabled(currentIndex <= 0)
            .foregroundStyle(settings.effectiveForeground)

            Button {
                showChapterList = true
            } label: {
                Image(systemName: "list.bullet")
                Text(currentChapter?.title ?? "目录")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(settings.effectiveForeground)

            Button {
                if settings.pageMode == .page { goToChapter(currentIndex + 1) }
                else { switchTo(index: currentIndex + 1) }
            } label: {
                Image(systemName: "chevron.down")
                    .frame(width: 44, height: 44)
            }
            .disabled(chapters.isEmpty || currentIndex >= chapters.count - 1)
            .foregroundStyle(settings.effectiveForeground)

            Spacer(minLength: 8)

            Button {
                // 沉浸式开关：进入沉浸默认全屏干净；退出沉浸恢复控制层可见
                settings.isImmersive.toggle()
                settings.save()
                immersiveChromeVisible = false
            } label: {
                Image(systemName: settings.isImmersive ? "rectangle.inset.filled" : "rectangle")
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(settings.effectiveForeground)

            Button {
                startListening()
            } label: {
                Image(systemName: tts.isActive ? "headphones.circle.fill" : "headphones")
                    .frame(width: 44, height: 44)
            }
            .disabled(chapters.isEmpty)
            .foregroundStyle(settings.effectiveForeground)

            Button {
                showSettings = true
            } label: {
                Image(systemName: "a.circle")
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(settings.effectiveForeground)

            Button {
                showDownload = true
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(settings.effectiveForeground)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
    }

    // MARK: - 听书

    /// 滚动模式听书时的正文：逐段渲染并高亮当前段（每段带 id 供 scrollTo 定位）
    private var ttsParagraphsView: some View {
        VStack(alignment: .leading, spacing: settings.lineSpacing + 6) {
            ForEach(Array(tts.paragraphs.enumerated()), id: \.offset) { index, paragraph in
                if !(tts.titleInjected && index == 0) {
                    Text(paragraph)
                        .font(settings.textFont)
                        .tracking(CGFloat(settings.letterSpacing))
                        .lineSpacing(settings.lineSpacing)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(settings.effectiveForeground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.accentColor.opacity(index == tts.paragraphIndex ? 0.18 : 0))
                        )
                        .id("tts-p-\(index)")
                }
            }
        }
    }

    /// 分页 pageText 中章节标题头的长度（pageText = title + "\n\n" + body）
    private func ttsHeaderLength(_ index: Int) -> Int {
        guard settings.showChapterHeader, let title = chapters[safe: index]?.title, !title.isEmpty else { return 0 }
        return (title as NSString).length + 2
    }

    /// 分页模式听书：把正在朗读的位置（精确到字）交给 PagedReaderView 翻页；同页不会重复翻
    @MainActor
    private func followSpeechInPagedMode(bodyOffset: Int? = nil) {
        guard tts.isActive, settings.pageMode == .page, tts.chapterIndex == currentIndex else { return }
        ttsFollowOffset = ttsHeaderLength(currentIndex) + (bodyOffset ?? tts.speakingOffset)
        ttsFollowToken += 1
    }

    /// 从当前阅读位置开始朗读（分页：当前页首字；滚动：章首）；已在听书时再次点按即停止
    @MainActor
    private func startListening() {
        if tts.isActive {
            tts.stop()
            return
        }
        tts.bookTitle = book.displayTitle
        tts.chapterCount = chapters.count
        tts.chapterTitle = { index in chapters[safe: index]?.title ?? "" }
        tts.textProvider = { index in await ensureChapterText(index) }
        tts.onChapterChange = { index in
            if index != currentIndex { goToChapter(index) }
        }
        // 分页模式：当前页的章内偏移减去标题头 = 正文偏移；滚动模式无段落级可见位置，从章首读
        var startOffset: Int? = nil
        if settings.pageMode == .page {
            startOffset = max(0, lastPageOffset - ttsHeaderLength(currentIndex))
        }
        tts.start(chapter: currentIndex, fromOffset: startOffset)
    }

    // MARK: - 章节目录

    private var chapterListSheet: some View {
        NavigationStack {
            List(chapters.indices, id: \.self) { index in
                let chapter = chapters[index]
                Button {
                    goToChapter(index)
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
            }
            .navigationTitle("目录（\(chapters.count)章）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showChapterList = false }
                }
            }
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
                    Text("共 \(chapters.count) 章。本地书籍直接合并缓存文本；在线书籍将逐章抓取正文后合并为 TXT。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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
                dlStart = 0
                dlEnd = max(chapters.count - 1, 0)
                dlAll = true
            }
        }
    }

    /// 按章节范围合并导出 TXT（本地书走缓存文本、在线书逐章抓取），完成后调起分享面板
    private func startDownload(start: Int, end: Int) {
        guard chapters.indices.contains(start), chapters.indices.contains(end), start <= end else { return }
        isDownloading = true
        downloadProgress = (0, end - start + 1)
        downloadMessage = nil
        Task { @MainActor in
            var collected: [ReaderChapter] = []
            var failed: [String] = []
            for i in start...end {
                guard chapters.indices.contains(i) else { break }
                let ch = chapters[i]
                let text = await ensureChapterText(i)
                // 加载失败的章节不把错误写进 TXT（审计 #8），只记下章名
                if chapterErrors[i] != nil && text.isEmpty {
                    failed.append(ch.title)
                } else {
                    collected.append(ReaderChapter(title: ch.title, text: text, url: ch.url, isImagePage: ch.isImagePage))
                }
                downloadProgress.done += 1
            }
            let text = BookExporter.compose(title: book.displayTitle, author: book.author, chapters: collected)
            let tmp = BookExporter.writeTxtFile(named: book.title, text: text)
            downloadURL = tmp
            isDownloading = false
            if failed.isEmpty {
                showDownload = false
                showDownloadShare = true
            } else {
                let sample = failed.prefix(5).joined(separator: "、")
                downloadMessage = "\(failed.count) 章加载失败、未写入 TXT：\(sample)\(failed.count > 5 ? " 等" : "")。可稍后重新下载。"
            }
        }
    }

    // MARK: - 章节切换与连续加载

    /// 统一跳章入口：滚动模式走 switchTo；左右翻页模式仅更新 currentIndex，
    /// PagedReaderView 经 selection 绑定自动定位到目标页并预取正文。
    private func goToChapter(_ index: Int) {
        guard chapters.indices.contains(index) else { return }
        if settings.pageMode == .page {
            currentIndex = index
            bookStore.updateProgress(bookID: book.id, chapterIndex: index)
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
        bookStore.updateProgress(bookID: book.id, chapterIndex: index)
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
            offset = max(0, -lastScrollGeo.minY)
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
            // 首屏自动填充（用户尚未滚动过）只补正文、不推进书签，
            // 否则刚打开一个短章就会把进度悄悄改到后面几章。
            loadNextSegment(advanceProgress: furthestTopOffset > 1)
            return
        }
        if nearTop, firstLoadedIndex > 0,
           !suppressTopSentinel, furthestTopOffset > 200 {
            suppressTopSentinel = true
            loadPrevSegment(proxy: proxy)
        }
    }

    /// 滚动到底部：衔接下一章
    /// - Parameter advanceProgress: 是否把阅读进度推进到新章节（首屏填充时为 false）
    private func loadNextSegment(advanceProgress: Bool = true) {
        guard sentinelsArmed, !isLoadingMore else { return }
        let next = lastLoadedIndex + 1
        guard chapters.indices.contains(next), segments.count < maxSegments else { return }
        isLoadingMore = true
        let chapter = chapters[next]
        if chapter.isImagePage {
            // 扫描 / 矢量页：图片由正文区按需渲染，不抓取文本
            appendSegment(chapter: chapter, text: nil, advanceProgress: advanceProgress)
            isLoadingMore = false
            return
        }
        if let text = chapter.text {
            appendSegment(chapter: chapter, text: text, advanceProgress: advanceProgress)
            isLoadingMore = false
        } else {
            Task { @MainActor in
                let text = await fetchContentText(for: next)
                // 期间用户可能已切章（segments 被重置），按首尾索引校验
                if lastLoadedIndex == next - 1 {
                    appendSegment(chapter: chapter, text: text, advanceProgress: advanceProgress,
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

    private func appendSegment(chapter: ReaderChapter, text: String?, advanceProgress: Bool = true,
                               loadError: String? = nil) {
        segments.append(ReaderChapter(title: chapter.title, text: text, url: chapter.url, image: nil,
                                      isImagePage: chapter.isImagePage, loadError: loadError))
        lastLoadedIndex += 1
        trimPageCache()
        guard advanceProgress else { return }
        currentIndex = lastLoadedIndex
        bookStore.updateProgress(bookID: book.id, chapterIndex: lastLoadedIndex)
    }

    private func finishPrepend(chapter: ReaderChapter, text: String?, proxy: ScrollViewProxy,
                               loadError: String? = nil) {
        segments.insert(ReaderChapter(title: chapter.title, text: text, url: chapter.url, image: nil,
                                      isImagePage: chapter.isImagePage, loadError: loadError), at: 0)
        firstLoadedIndex -= 1
        currentIndex = firstLoadedIndex
        bookStore.updateProgress(bookID: book.id, chapterIndex: firstLoadedIndex)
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

    private func load() {
        isLoading = true
        errorMessage = nil
        Task { @MainActor in
            do {
                let result: [ReaderChapter]
                if book.supportsRuleReading {
                    result = try await fetchRuleChapters()
                } else if let url = bookStore.fileURL(for: book) {
                    result = try await fetchLocalChapters(at: url)
                } else {
                    throw RuleError.emptyResult
                }
                // 恢复上次阅读进度（越界时回退到首章）
                let savedIndex = min(max(book.lastChapterIndex, 0), max(result.count - 1, 0))
                let restored = result[safe: savedIndex]
                await MainActor.run {
                    chapters = result
                    // 目录重新加载：旧的正文 / 失败记录按下标失效
                    chapterTexts = [:]
                    chapterErrors = [:]
                    currentIndex = savedIndex
                    firstLoadedIndex = savedIndex
                    lastLoadedIndex = savedIndex
                    // 恢复退出前页位置（章内字符偏移）；无记录则从章首页开始
                    restorePageOffset = PagePositionStore.shared.offset(bookId: book.id, chapter: savedIndex)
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

    // MARK: - 本地阅读器

    /// 本地书籍章节提取：按格式分发给 LocalBookReader（txt / epub / pdf / docx / mobi / azw3）。
    private func fetchLocalChapters(at url: URL) async throws -> [ReaderChapter] {
        let raw = try await LocalBookReader.chapters(format: book.format, title: book.displayTitle, at: url)
        // 本地书同样走替换净化（正文 + 勾选「标题」的规则作用于章节名）
        let store = ReplaceRuleStore.shared
        let bookName = book.title
        return raw.map { chapter in
            var copy = ReaderChapter(
                title: store.applyTitle(chapter.title, bookName: bookName),
                text: chapter.text, url: chapter.url, isVolume: chapter.isVolume,
                image: chapter.image, isImagePage: chapter.isImagePage
            )
            if let text = chapter.text, !text.isEmpty {
                copy.text = store.applyContent(text, bookName: bookName)
            }
            return copy
        }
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
    private func fetchRuleChapters() async throws -> [ReaderChapter] {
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
            return single
        }
        if entries.isEmpty { return single }
        // 「作用于章节标题」的替换规则对网络书同样生效（审计 #13）；几千章的标题替换放后台
        let bookName = book.title
        let sourceName = source.bookSourceName
        let sourceUrl = source.bookSourceUrl
        return await Task.detached(priority: .userInitiated) { () -> [ReaderChapter] in
            let store = ReplaceRuleStore.shared
            return entries.map { entry in
                ReaderChapter(
                    title: store.applyTitle(entry.title, bookName: bookName,
                                            sourceName: sourceName, sourceUrl: sourceUrl),
                    text: nil, url: entry.url, isVolume: entry.isVolume, altUrls: entry.altUrls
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
        let result = await loader.loadContent(
            title: chapter.title, url: url, altUrls: chapter.altUrls,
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

    /// 分页模式：重试某个加载失败的章节
    @MainActor
    private func retryPagedChapter(_ chapterIndex: Int) {
        chapterErrors[chapterIndex] = nil
        Task { _ = await ensureChapterText(chapterIndex) }
    }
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
