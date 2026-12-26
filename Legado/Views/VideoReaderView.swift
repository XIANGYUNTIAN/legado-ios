import SwiftUI
import AVKit
import AVFoundation

/// 视频书源阅读器（对应 legado 的 VideoPlayerActivity 主链路 MVP）。
///
/// 与文本阅读器完全独立：书籍为视频源时由 BookReaderView 直接路由到本视图，
/// 不触碰文本引擎。负责：抓取目录（复用规则引擎）→ 抓取并解析章节播放地址
/// （纯 URL / JSON / 内联 m3u8）→ 用原生 AVPlayer 播放（HLS/MP4），并对需要
/// 防盗链头的 HLS 通过 AVURLAsset 原生请求头选项注入（MediaAssetFactory）。
///
/// 已知限制（MVP，已在方案中与公子确认）：
/// - 原生 AVPlayer 不支持 DASH(.mpd) / FLV(.flv)，遇此类型给出明确提示而非崩溃；
/// - WebView 嗅探（sourceRegex / webJs）与弹幕未实现，留待后续完整链路；
/// - 外挂字幕已解析进模型，但本 MVP 暂不渲染（AVPlayer 外挂字幕需额外胶水代码）。
struct VideoReaderView: View {
    let book: Book
    let source: BookSource
    /// 起播集（换源后按集名对齐到的那一集；默认第一集）
    var startIndex: Int = 0
    /// 换源完成（由外层 BookReaderView 落盘并切到新书源）；nil = 不提供换源
    var onSourceSwitched: ((PreparedSourceSwitch) -> Void)? = nil

    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var bookStore: BookStore

    @State private var chapters: [ReaderChapter] = []
    @State private var currentIndex = 0
    @State private var asset: VideoPlayAsset?
    @State private var isLoading = true
    @State private var isLoadingContent = false
    @State private var errorMessage: String?
    @State private var showChapterList = false
    @State private var selectedQuality: Int?
    @State private var player: AVPlayer?
    /// 监听当前播放项失败（带头播放失败 → 纯净直连重试一次）
    @State private var failureWatch: MediaAssetFactory.FailureWatch?
    /// 视频嗅探器（sourceRegex / webJs 链路）
    @State private var sniffer = WebViewSniffer()

    /// 手动全屏（全屏按钮）；横屏时自动全屏
    @State private var manualFullscreen = false
    /// 全屏时顶部「退出全屏 / 选集」浮层（几秒后自动变淡，点画面恢复）
    @State private var fullscreenChromeVisible = true
    @State private var chromeHideTask: Task<Void, Never>?
    /// 播放倍速（全局记住上次选择）
    @AppStorage("videoPlaybackRate") private var playbackRate: Double = 1.0
    @State private var showSourceSwitch = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// 横屏（iPhone 横屏 verticalSizeClass == .compact）或手动全屏 → 真全屏：
    /// 隐藏导航栏 / 底栏 / 选集条 / 状态栏，画面铺满整屏（忽略安全区，aspect-fit）。
    private var isFullscreen: Bool {
        guard asset?.isPlayable == true, errorMessage == nil else { return false }
        return manualFullscreen || verticalSizeClass == .compact
    }

    var body: some View {
        // 不再自带 NavigationStack：本视图由书架 / 详情页 push 进来，嵌套栈会出现双导航栏，
        // 且全屏时隐藏不掉外层栈的返回栏。
        Group {
            if isLoading {
                ProgressView("正在加载目录…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 16) {
                    ContentUnavailableView {
                        Label("加载失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    }
                    if !chapters.isEmpty {
                        Button("重试") { Task { await loadContent(index: currentIndex) } }
                            .buttonStyle(.borderedProminent)
                            .padding(.bottom, 32)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let asset {
                if asset.isPlayable {
                    videoStage(asset: asset)
                } else {
                    ContentUnavailableView {
                        Label("无可用播放地址", systemImage: "link.badge.plus")
                    } description: {
                        Text("正文规则未解析出可播放的地址（直链 / m3u8 / 嗅探结果）。原始返回：\n\(asset.raw.prefix(200))")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ProgressView(isLoadingContent ? "正在解析播放地址（必要时会在内置浏览器中嗅探，最长约 20 秒）…" : "正在解析播放地址…")
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(chapters[safe: currentIndex]?.title ?? book.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if canSwitchSource {
                    Button { showSourceSwitch = true } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    .accessibilityLabel("换源")
                }
                speedMenu
                Button { showChapterList = true } label: {
                    Image(systemName: "list.bullet")
                }
                .disabled(chapters.isEmpty)
            }
        }
        // 像媒体播放器一样：视频页始终不显示底部标签栏；全屏再隐藏导航栏与状态栏
        .toolbar(.hidden, for: .tabBar)
        .toolbar(isFullscreen ? .hidden : .visible, for: .navigationBar)
        .navigationBarBackButtonHidden(isFullscreen)
        .statusBarHidden(isFullscreen)
        .persistentSystemOverlays(isFullscreen ? .hidden : .automatic)
        .animation(.easeInOut(duration: 0.2), value: isFullscreen)
        .sheet(isPresented: $showChapterList) { chapterListSheet }
        .sheet(isPresented: $showSourceSwitch) { sourceSwitchSheet }
        .onChange(of: playbackRate) { _, _ in applyPlaybackRate() }
        .onChange(of: isFullscreen) { _, full in
            if full { showFullscreenChrome() }
        }
        .onAppear {
            if chapters.isEmpty { Task { await loadToc() } }
        }
        .onDisappear {
            player?.pause()
            chromeHideTask?.cancel()
            // 手动全屏把界面转成了横屏：离开时转回竖屏，避免书架停在横屏
            if manualFullscreen {
                manualFullscreen = false
                Self.requestOrientation(.portrait)
            }
        }
    }

    // MARK: - 播放舞台

    @ViewBuilder
    private func videoStage(asset: VideoPlayAsset) -> some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                // 播放画面始终处于同一结构位置：切换全屏只改尺寸，不重建播放器（软解内核不会重新起播）
                playerSurface(asset: asset)
                    .frame(width: geo.size.width,
                           height: isFullscreen ? geo.size.height : min(geo.size.width * 9 / 16, geo.size.height * 0.6))
                    .background(Color.black)
                    .clipped()
                    .overlay(alignment: .top) {
                        // 不完全隐藏：点按手势可能被系统播放控件吃掉，淡到 0.3 仍可点「退出全屏」
                        if isFullscreen {
                            fullscreenChrome
                                .opacity(fullscreenChromeVisible ? 1 : 0.3)
                                .transition(.opacity)
                        }
                    }
                    .simultaneousGesture(TapGesture().onEnded {
                        if isFullscreen { showFullscreenChrome() }
                    })
                if !isFullscreen {
                    controlsPanel(asset: asset)
                }
            }
        }
        .ignoresSafeArea(.container, edges: isFullscreen ? .all : [])
        .background(Color.black.opacity(isFullscreen ? 1 : 0).ignoresSafeArea())
    }

    @ViewBuilder
    private func playerSurface(asset: VideoPlayAsset) -> some View {
        if asset.needsUnsupportedEngine {
            // DASH / FLV 等原生不支持的格式 → libVLC 软解
            if let url = effectiveURL(for: asset) {
                SoftPlayerView(url: url, headers: asset.headers, rate: Float(playbackRate))
            } else {
                ProgressView("正在准备软解播放…")
            }
        } else {
            NativePlayerView(player: player)
                // setAsset 已经起播；这里只兜底「尚未建立播放项」的情况，避免同一地址被加载两遍
                .onAppear { if player?.currentItem == nil { buildAndPlay(asset) } }
                .onChange(of: selectedQuality) { _, _ in buildAndPlay(asset) }
        }
    }

    /// 全屏浮层：退出全屏 + 当前集 + 上一集 / 下一集 + 选集
    private var fullscreenChrome: some View {
        HStack(spacing: 14) {
            Button { exitFullscreen() } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .accessibilityLabel("退出全屏")
            }
            Text(chapters[safe: currentIndex]?.title ?? book.displayTitle)
                .lineLimit(1)
                .font(.subheadline)
            Button { previous() } label: { Image(systemName: "backward.end.fill") }
                .disabled(currentIndex <= 0)
            Button { next() } label: { Image(systemName: "forward.end.fill") }
                .disabled(currentIndex >= chapters.count - 1)
            Button { showChapterList = true } label: { Image(systemName: "list.bullet") }
                .disabled(chapters.count <= 1)
            speedMenu
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.black.opacity(0.55), in: Capsule())
        .padding(.top, 12)
    }

    /// 竖屏下方控制区：清晰度、选集条（含全屏按钮）、剧集网格
    @ViewBuilder
    private func controlsPanel(asset: VideoPlayAsset) -> some View {
        VStack(spacing: 0) {
            if !asset.qualities.isEmpty {
                Picker("清晰度", selection: $selectedQuality) {
                    Text("默认").tag(nil as Int?)
                    ForEach(Array(asset.qualities.enumerated()), id: \.offset) { i, q in
                        Text(q.label).tag(i as Int?)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 6)
            }

            HStack(spacing: 20) {
                Button { previous() } label: {
                    Label("上一集", systemImage: "backward.fill")
                }
                .disabled(currentIndex <= 0)
                Text("\(currentIndex + 1) / \(chapters.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button { next() } label: {
                    Label("下一集", systemImage: "forward.fill")
                }
                .disabled(currentIndex >= chapters.count - 1)
                Spacer()
                speedMenu
                Button { enterFullscreen() } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .accessibilityLabel("全屏")
                }
            }
            .padding()

            if chapters.count > 1 {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
                        ForEach(chapters.indices, id: \.self) { idx in
                            Button {
                                guard idx != currentIndex else { return }
                                currentIndex = idx
                                Task { await loadContent(index: idx) }
                            } label: {
                                Text(chapters[idx].title)
                                    .font(.footnote)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .padding(.horizontal, 4)
                                    .background(idx == currentIndex ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12),
                                                in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(idx == currentIndex ? Color.accentColor : Color.primary)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 全屏

    private func enterFullscreen() {
        manualFullscreen = true
        showFullscreenChrome()
        Self.requestOrientation(.landscapeRight)
    }

    private func exitFullscreen() {
        manualFullscreen = false
        Self.requestOrientation(.portrait)
    }

    private func showFullscreenChrome() {
        fullscreenChromeVisible = true
        chromeHideTask?.cancel()
        chromeHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { fullscreenChromeVisible = false }
        }
    }

    /// 主动旋转界面（iOS 16+ requestGeometryUpdate）。Info.plist 已声明 iPhone 支持横屏。
    static func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            print("[video] 旋转请求失败：\(error.localizedDescription)")
        }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    /// 当前应播放的地址：多清晰度优先选中项，否则主地址
    private func effectiveURL(for asset: VideoPlayAsset) -> URL? {
        if let q = selectedQuality, asset.qualities.indices.contains(q) {
            return asset.qualities[q].url
        }
        return asset.activeURL
    }

    private func unsupportedReason(_ asset: VideoPlayAsset) -> String {
        switch asset.type {
        case .dash:
            return "当前播放内核（原生 AVPlayer）不支持 DASH(.mpd)。需后续接入软解播放器（如 ffmpeg/ijkplayer）才能播放。"
        case .flv:
            return "当前播放内核（原生 AVPlayer）不支持 FLV(.flv)。需后续接入软解播放器才能播放。"
        default:
            return "当前版本暂不支持该播放格式。"
        }
    }

    // MARK: - 目录与正文抓取

    private func loadToc() async {
        guard let rules = source.ruleToc, !rules.isEmpty else {
            // 视频站书源大量没有 ruleToc：搜索结果的 bookUrl 本身就是播放页。
            // 降级为「单集」直接解析播放地址，而不是报错退出。
            guard let single = resolveURL(book.bookUrl ?? "", base: source.bookSourceURL) else {
                await MainActor.run {
                    errorMessage = "书源「\(source.bookSourceName)」缺少目录规则，且书籍没有可用的详情页地址"
                    isLoading = false
                }
                return
            }
            await MainActor.run {
                chapters = [ReaderChapter(title: book.displayTitle, text: nil, url: single.absoluteString)]
                isLoading = false
            }
            await loadContent(index: 0)
            return
        }
        guard let bookUrlStr = book.bookUrl,
              let bookURL = resolveURL(bookUrlStr, base: source.bookSourceURL) else {
            await MainActor.run {
                errorMessage = "书籍缺少有效的 bookUrl"
                isLoading = false
            }
            return
        }
        var headers = sourceHeaders
        if headers["Referer"] == nil && headers["referer"] == nil {
            headers["Referer"] = bookURL.absoluteString
        }
        do {
            let html = try await NetworkService.shared.fetchText(from: bookURL, headers: headers)
            let toc = try extractToc(html: html, rules: rules, base: bookURL)
            guard !toc.isEmpty else {
                await MainActor.run {
                    errorMessage = "未解析到目录（章节列表为空，可能站点结构已改版或被反爬拦截）"
                    isLoading = false
                }
                return
            }
            let start = toc.indices.contains(startIndex) ? startIndex : 0
            await MainActor.run {
                chapters = toc
                currentIndex = start
                isLoading = false
            }
            await loadContent(index: start)
        } catch {
            await MainActor.run {
                errorMessage = "目录加载失败：\(error.localizedDescription)"
                isLoading = false
            }
        }
    }

    /// 抓取指定章节的播放地址（对应 legado WebBook.getContentAwait → BookContent.analyzeContent：
    /// 视频源的 content 规则产出的是播放地址，而非文本）。
    private func loadContent(index: Int) async {
        guard chapters.indices.contains(index) else { return }
        let chapter = chapters[index]
        // legado 章节 URL 可能带 `##$##,{webView:true}` 选项：剥离真实地址、解析 webView 标志。
        // 命中 webView 标志 → 走 WebView 嗅探（对应 legado 的 webView 模式加载）。
        let rawURL = chapter.url ?? ""
        let (cleanURL, useWebViewForChapter) = Self.parseURLOption(rawURL)
        guard let u = resolveURL(cleanURL, base: book.bookUrl.flatMap { URLSanitizer.sanitize($0) } ?? source.bookSourceURL) else {
            await MainActor.run {
                errorMessage = "章节地址无效：\(rawURL)"
            }
            return
        }
        await MainActor.run {
            isLoadingContent = true
            selectedQuality = nil
            errorMessage = nil
        }
        do {
            var headers = sourceHeaders
            if headers["Referer"] == nil && headers["referer"] == nil,
               let ref = book.bookUrl.flatMap({ URLSanitizer.sanitize($0) })?.absoluteString {
                headers["Referer"] = ref
            }
            // 形态一：目录里直接给出媒体直链（视频站常见），无须抓页面。
            let chapterAsset = VideoPlayAsset.parse(cleanURL, base: u)
            if !useWebViewForChapter, chapterAsset.isExplicitMediaURL {
                await setAsset(applySourceHeaders(to: chapterAsset), base: u)
                return
            }
            // 每次求值前清掉该章节的旧意图，防止切集时沿用上一集地址。
            VideoIntentStore.shared.clear(page: u.absoluteString)
            let html = try await NetworkService.shared.fetchText(from: u, headers: headers)
            let engine = RuleEngine()
            engine.setSource(source)
            engine.setBook(book)
            // 规则里的相对路径应以当前章节页为基准，而非书源首页。
            engine.setBaseUrl(u.absoluteString)
            // 书源 JS 常用 title / nextChapterUrl（如 cache.put(book.name+title, …) 区分集数）
            engine.setChapter(title: chapter.title, nextUrl: chapters[safe: index + 1]?.url)
            let contentRule = source.ruleContent?.content ?? ""
            var raw = (try? engine.getString(contentRule, content: html)) ?? ""
            // 「请刷新查看内容」类占位：legado 书源首次求值只种标记（cache.put），
            // 用户点「刷新」后第二次求值才 startBrowser / 返回地址。这里自动替用户刷新一次。
            if VideoIntentStore.shared.peek(page: u.absoluteString) == nil,
               ChallengeDetector.isRefreshPlaceholder(raw),
               !VideoPlayAsset.parse(Self.parseURLOption(raw).url, base: u).isDirectMedia {
                print("[video] 正文规则返回占位「\(raw.prefix(40))」，自动刷新求值一次")
                let again = (try? engine.getString(contentRule, content: html)) ?? ""
                if !again.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { raw = again }
            }

            // v38：影视书源的播放地址常由 `java.startBrowser(url,title)` 的副作用传出，
            // 正文返回值只是 `<p>【刷新正文】播放</p>` 之类的提示 HTML。优先消费该意图，
            // 否则无论正文解析怎么加固都拿不到地址。
            if let intent = VideoIntentStore.shared.consume(page: u.absoluteString) {
                let (intentURL, _) = Self.parseURLOption(intent)
                let intentAsset = VideoPlayAsset.parse(intentURL, base: u)
                if intentAsset.isDirectMedia {
                    await setAsset(applySourceHeaders(to: intentAsset), base: u)
                    return
                }
                if let page = intentAsset.activeURL {
                    await sniffAndResolve(chapterURL: page, fallback: intentAsset)
                    return
                }
            }

            // 正文规则结果也可能是「URL + ##$##,{webView:true}」形式（legado 同语义）
            let (rawURLCandidate, rawWebView) = Self.parseURLOption(raw)
            let parsed = VideoPlayAsset.parse(rawURLCandidate, base: u)
            if parsed.isDirectMedia {
                await setAsset(applySourceHeaders(to: parsed), base: u)
                return
            }
            // 兜底：Xvideos / Jable 这类站点把 m3u8 明文写在 script 里，正文规则用的是
            // `id.…@script.-3@all` 之类 iOS 未完整支持的抽取器，raw 为空或 JS 抛错。
            // 直接从页面文本里捞第一个媒体直链，避免白白走 15 秒 WebView 嗅探。
            if let found = Self.firstMediaURL(in: html, base: u) {
                let direct = VideoPlayAsset.parse(found, base: u)
                await setAsset(applySourceHeaders(to: direct), base: u)
                return
            }
            // 形态二：正文规则给出播放页 / 未给出直链。在线视频站多为 JS 动态加载，
            // 此时无论书源是否显式写了 sourceRegex / webJs，都走 WebView 嗅探。
            // 旧实现只在「解析不出任何 URL」时才嗅探，播放页 URL 被 isPlayable 误判成
            // 可播放并直接丢给 AVPlayer（黑屏），嗅探分支实际不可达。
            // 正文规则给出的播放页 URL（没写 webView 选项时）也必须作为嗅探目标；
            // v36 此时仍去嗅探章节详情页，而播放器实际在规则返回的那个页面上。
            let sniffPage = (rawWebView || useWebViewForChapter)
                ? (URLSanitizer.sanitize(rawURLCandidate) ?? u)
                : (parsed.activeURL ?? u)
            await sniffAndResolve(chapterURL: sniffPage, fallback: parsed)
        } catch {
            // 直连抓取被反爬拦下时，WebView 带完整浏览器环境仍可能拿到直链。
            await sniffAndResolve(chapterURL: u, fallback: VideoPlayAsset.parse("", base: u))
        }
    }

    /// 播放注入书源防盗链头（Referer / Origin / UA / Cookie / Authorization）。
    /// 头经 AVURLAsset 原生选项注入、分片由系统直拉，MP4 不再有「代理整段下载」的问题，
    /// 故 HLS 与 MP4 一视同仁（旧实现只给 HLS 带头，需要 Referer 的 MP4 直链一律 403）。
    private func applySourceHeaders(to a: VideoPlayAsset) -> VideoPlayAsset {
        let extra = sourceHeaders.filter { entry in
            let k = entry.key.lowercased()
            return k == "referer" || k == "origin" || k == "user-agent"
                || k == "cookie" || k == "authorization"
        }
        return extra.isEmpty ? a : a.mergingHeaders(extra)
    }

    /// 目录解析（逐元素求值 chapterList → chapterName / chapterUrl）
    private func extractToc(html: String, rules: SourceRuleSet, base: URL) throws -> [ReaderChapter] {
        let listRule = rules.chapterList ?? ""
        let nameRule = rules.chapterName ?? ""
        let urlRule = rules.chapterUrl ?? ""

        let engine = RuleEngine()
        engine.setSource(source)
        engine.setBook(book)
        engine.setBaseUrl(base.absoluteString)

        var ruleError: String?
        let items = BookListAnalyzer.items(rule: listRule, html: html, engine: engine, ruleError: &ruleError)
        guard !items.isEmpty else {
            if let ruleError { throw RuleError.ruleFailed(ruleError) }
            return []
        }

        var result: [ReaderChapter] = []
        for item in items {
            let name = BookListAnalyzer.field(nameRule, item: item, engine: engine)
            guard !name.isEmpty else { continue }
            let urlRel = BookListAnalyzer.field(urlRule, item: item, engine: engine)
            let resolved = resolveURL(urlRel, base: base)
                ?? resolveURL(urlRel, base: source.bookSourceURL)
                ?? URLSanitizer.sanitize(urlRel)
            let isVolumeText = BookListAnalyzer.field(rules.isVolume, item: item, engine: engine)
            result.append(ReaderChapter(
                title: name,
                text: nil,
                url: resolved?.absoluteString,
                isVolume: isVolumeText == "true" || isVolumeText == "1"
            ))
        }
        return result
    }

    // MARK: - 播放控制

    private func buildAndPlay(_ a: VideoPlayAsset) {
        guard !a.needsUnsupportedEngine else { return } // DASH/FLV 由 SoftPlayerView 软解
        let effectiveURL: URL?
        if let q = selectedQuality, a.qualities.indices.contains(q) {
            effectiveURL = a.qualities[q].url
        } else {
            effectiveURL = a.activeURL
        }
        guard let url = effectiveURL else { return }
        // 先确保播放器存在：失败重试闭包需要捕获它
        let target = player ?? AVPlayer()
        if player == nil { player = target }
        let item = makePlayerItem(url: url, headers: a.headers, player: target)
        target.replaceCurrentItem(with: item)
        // play() 按 defaultRate 起播（iOS 16+）：换集 / 失败重试后倍速保持
        target.defaultRate = Float(playbackRate)
        player?.play()
    }

    /// 设置播放资产并触发原生 AVPlayer 播放（软解格式由 SwiftUI 视图负责，此处跳过）。
    /// 内联 m3u8 先落地为本地 playlist 再交给播放器，否则只有文本没有 URL → 空白画面。
    private func setAsset(_ a: VideoPlayAsset, base: URL? = nil) async {
        await MainActor.run {
            var resolved = a
            if resolved.activeURL == nil, let local = a.materializeInlineM3U8(base: base) {
                // 本地 file:// playlist 不能再套自定义 scheme 代理，否则资源加载器会把
                // 本地文件当远程请求改写；其中分片已补全为绝对 URL，直接播即可。
                resolved = VideoPlayAsset(url: local, type: .hls, headers: [:],
                                          qualities: [], subtitles: [], inlineM3U8: nil, raw: a.raw)
            }
            asset = resolved
            isLoadingContent = false
            buildAndPlay(resolved)
        }
    }

    /// 正文规则未给出直链时，启动 WebView 加载章节页嗅探媒体直链。
    /// 不再要求书源显式配置 sourceRegex / webJs：在线视频站绝大多数靠 JS 动态插 video 标签。
    private func sniffAndResolve(chapterURL: URL, fallback: VideoPlayAsset) async {
        await MainActor.run { isLoadingContent = true; errorMessage = nil }
        let headers = sourceHeaders
        let regex = source.ruleContent?.sourceRegex
        let js = source.ruleContent?.webJs
        let detector = sniffer
        let candidates = await withCheckedContinuation { (cont: CheckedContinuation<[URL], Never>) in
            // WKWebView 必须在主线程创建。withCheckedContinuation 的同步闭包可能跑在
            // 后台线程，直接调用会让页面加载 / 定时器不生效，表现为「空等 15 秒零候选」。
            Task { @MainActor in
                detector.sniff(pageURL: chapterURL,
                               headers: headers,
                               sourceRegexPattern: regex,
                               webJs: js,
                               timeout: 20) { cont.resume(returning: $0) }
            }
        }
        guard let first = candidates.first else {
            await MainActor.run {
                asset = nil
                errorMessage = "嗅探未找到可用的媒体直链（已在内置浏览器中执行页面脚本并自动刷新一次，约 20 秒内未截获 m3u8 / mp4 请求；页面可能需登录、有反爬，或视频由加密 JS 加载）。\n书源：\(source.bookSourceName)（\(source.typeName)）\n章节页：\(chapterURL.absoluteString)\n正文规则返回：\(fallback.raw.prefix(160))"
                isLoadingContent = false
            }
            return
        }
        await setAsset(applySourceHeaders(to: VideoPlayAsset.parse(first.absoluteString, base: chapterURL)),
                       base: chapterURL)
    }

    /// 构造 AVPlayerItem：书源防盗链头经 AVURLAsset 原生选项注入（HLS 的变体 / 分片 / 密钥请求同样生效），
    /// 不再走 HeaderProxyLoader 自定义 scheme（HLS 分片无法经 resourceLoader 回传数据，见 MediaAssetFactory）。
    /// 带头播放失败时自动用「不带头纯净直连」重试一次。
    private func makePlayerItem(url: URL, headers: [String: String], player: AVPlayer) -> AVPlayerItem {
        let item = MediaAssetFactory.playerItem(url: url, headers: headers)
        guard !headers.isEmpty else {
            failureWatch = MediaAssetFactory.FailureWatch(item: item, onFail: nil)
            return item
        }
        failureWatch = MediaAssetFactory.FailureWatch(item: item) { [weak player] in
            // 原生头注入仍被 CDN 拒（或头本身有问题）：退回不带任何附加头的纯净直连
            player?.replaceCurrentItem(with: AVPlayerItem(url: url))
            player?.play()
        }
        return item
    }

    // MARK: - 倍速 / 换源（Phase 3）

    static let playbackRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    static func rateLabel(_ rate: Double) -> String {
        let text = rate == rate.rounded() ? String(format: "%.1f", rate) : String(format: "%g", rate)
        return text + "×"
    }

    /// 倍速菜单（导航栏 / 竖屏控制区 / 全屏浮层共用）
    private var speedMenu: some View {
        Menu {
            Picker("倍速", selection: $playbackRate) {
                ForEach(Self.playbackRates, id: \.self) { rate in
                    Text(Self.rateLabel(rate)).tag(rate)
                }
            }
        } label: {
            Text(Self.rateLabel(playbackRate))
                .font(.subheadline.weight(.semibold).monospacedDigit())
        }
        .accessibilityLabel("播放倍速")
    }

    /// 倍速变化：记为默认倍速；正在播放时立即生效（暂停中不自动起播）
    private func applyPlaybackRate() {
        guard let player else { return }
        let rate = Float(playbackRate)
        player.defaultRate = rate
        if player.rate != 0 { player.rate = rate }
    }

    private var canSwitchSource: Bool {
        onSourceSwitched != nil && book.bookUrl?.isEmpty == false
    }

    /// 换源：以当前集作进度，换源页按集名对齐；成功后交给外层落盘并以新书源重建本页
    private var sourceSwitchSheet: some View {
        var snapshot = book
        snapshot.lastChapterIndex = currentIndex
        snapshot.lastChapterTitle = chapters[safe: currentIndex]?.title
        snapshot.totalChapterCount = chapters.count
        return SourceSwitchView(book: snapshot) { prepared in
            player?.pause()
            onSourceSwitched?(prepared)
        }
        .environmentObject(sourceStore)
    }

    private func previous() {
        if currentIndex > 0 {
            currentIndex -= 1
            Task { await loadContent(index: currentIndex) }
        }
    }

    private func next() {
        if currentIndex < chapters.count - 1 {
            currentIndex += 1
            Task { await loadContent(index: currentIndex) }
        }
    }

    // MARK: - 复用辅助（与 BookReaderView 同源语义）

    /// 书源 header 字段 → 请求头字典
    private var sourceHeaders: [String: String] {
        guard let raw = source.header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        var result: [String: String] = [:]
        for (key, value) in obj {
            result[key] = value is String ? value as! String : String(describing: value)
        }
        return result
    }

    private func resolveURL(_ relative: String, base: URL?) -> URL? {
        guard !relative.isEmpty else { return nil }
        if let url = URLSanitizer.sanitize(relative) { return url }
        guard let base else { return nil }
        return URL(string: relative, relativeTo: base)?.absoluteURL
    }

    /// 解析 legado 的「URL + ##$##,{选项}」语法（章节 URL 与正文规则结果均可能携带）。
    /// 返回（真实地址，是否要求 webView 模式）。webView 模式 → 走 WebView 嗅探而非直接抓取。
    static func parseURLOption(_ raw: String) -> (url: String, webView: Bool) {
        guard raw.contains("##$##") else { return (raw, false) }
        let parts = raw.components(separatedBy: "##$##")
        let urlPart = parts.first ?? raw
        let optPart = parts.dropFirst().joined(separator: "##$##")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^,", with: "", options: .regularExpression)
        var webView = false
        if let data = optPart.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let w = obj["webView"] as? Bool { webView = w }
            else if let w = obj["webView"] as? String, w.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true" {
                webView = true
            }
        }
        return (urlPart, webView)
    }

    /// 从页面文本里兜底捞明文媒体直链。
    /// Xvideos / Jable 一类站点把 m3u8 直接写在 `<script>` 里，正文规则用的是
    /// `id.content@script.-3@all` 这类 iOS 未完整支持的抽取器 → raw 为空或 JS 抛错。
    /// 与其空等 15 秒嗅探，不如先按站点实际写法捞一次。只在正文解析失败后调用，
    /// 不影响正常书源的规则语义。
    static func firstMediaURL(in rawHTML: String, base: URL) -> String? {
        // MacCMS（国内影视站最常见模板）：`var player_aaaa={…"url":"https:\/\/….m3u8","encrypt":0…}`
        if let maccms = macCMSPlayURL(in: rawHTML, base: base) { return maccms }
        // 脚本里的 JSON 常把 `/` 转义成 `\/`，不先还原的话下面的直链正则一个都匹配不到
        let html = rawHTML.replacingOccurrences(of: "\\/", with: "/")
        let patterns: [String] = [
            #"https?://[^\s"'<>]+\.m3u8[^\s"'<>]*"#,
            #"setVideoUrl(?:Low|High)?\s*\(\s*['"]([^'"]+)['"]"#,
            #"https?://[^\s"'<>]+\.mp4[^\s"'<>]*"#
        ]
        let ns = html as NSString
        for pattern in patterns {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = rx.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else { continue }
            let group = m.numberOfRanges > 1 ? 1 : 0
            let hit = ns.substring(with: m.range(at: group))
                .replacingOccurrences(of: #"\\/"#, with: "/", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hit.isEmpty else { continue }
            if hit.hasPrefix("http://") || hit.hasPrefix("https://") { return hit }
            if hit.hasPrefix("//") { return "https:" + hit }
            if let abs = URL(string: hit, relativeTo: base)?.absoluteString { return abs }
        }
        return nil
    }

    /// 解析 MacCMS `player_aaaa` / `player_data` 播放配置，返回当前集的媒体直链。
    /// encrypt：0 明文、1 escape、2 base64 后再 escape。url 不是直链（分享 ID / 需解析器）时返回 nil。
    static func macCMSPlayURL(in html: String, base: URL) -> String? {
        let pattern = #"(?:player_aaaa|player_data)\s*=\s*(\{[\s\S]*?\})\s*(?:;|</script>|\n)"#
        guard let rx = try? NSRegularExpression(pattern: pattern),
              let m = rx.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        let jsonText = String(html[r])
        guard let data = jsonText.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed, .json5Allowed])) as? [String: Any],
              var url = obj["url"] as? String, !url.isEmpty else { return nil }
        let encrypt = (obj["encrypt"] as? NSNumber)?.intValue ?? Int(String(describing: obj["encrypt"] ?? "0")) ?? 0
        if encrypt == 2, let d = Data(base64Encoded: url), let decoded = String(data: d, encoding: .utf8) {
            url = decoded
        }
        if encrypt == 1 || encrypt == 2 {
            url = jsUnescape(url)
        }
        url = url.replacingOccurrences(of: "\\/", with: "/").trimmingCharacters(in: .whitespacesAndNewlines)
        if url.hasPrefix("//") { url = "https:" + url }
        guard let u = URLSanitizer.sanitize(url) ?? URL(string: url, relativeTo: base)?.absoluteURL else { return nil }
        let path = u.path.lowercased()
        let media = [".m3u8", ".mp4", ".flv", ".mpd", ".m4v", ".webm", ".mov", ".mkv"]
        guard u.scheme?.hasPrefix("http") == true,
              media.contains(where: { path.hasSuffix($0) }) || path.contains(".m3u8") else { return nil }
        return u.absoluteString
    }

    /// JS `unescape`：%XX 与 %uXXXX
    static func jsUnescape(_ s: String) -> String {
        var out = ""
        var bytes: [UInt8] = []
        func flush() {
            if !bytes.isEmpty { out += String(decoding: bytes, as: UTF8.self); bytes.removeAll() }
        }
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i] == "%", i + 5 < chars.count, chars[i + 1] == "u" || chars[i + 1] == "U",
               let code = UInt32(String(chars[(i + 2)...(i + 5)]), radix: 16), let scalar = Unicode.Scalar(code) {
                flush(); out.unicodeScalars.append(scalar); i += 6; continue
            }
            if chars[i] == "%", i + 2 < chars.count, let b = UInt8(String(chars[(i + 1)...(i + 2)]), radix: 16) {
                // unescape 的 %XX 是 Latin-1 码位；UTF-8 多字节序列（escape 之外的 encodeURIComponent 产物）按字节拼回
                if b < 0x80 { flush(); out.unicodeScalars.append(Unicode.Scalar(b)) } else { bytes.append(b) }
                i += 3; continue
            }
            flush(); out.append(chars[i]); i += 1
        }
        flush()
        return out
    }

    // MARK: - 选集面板

    private var chapterListSheet: some View {
        NavigationStack {
            List {
                ForEach(chapters.indices, id: \.self) { idx in
                    let ch = chapters[idx]
                    Button {
                        showChapterList = false
                        currentIndex = idx
                        Task { await loadContent(index: idx) }
                    } label: {
                        HStack {
                            Text(ch.title)
                                .foregroundStyle(ch.isVolume ? .secondary : .primary)
                            Spacer()
                            if idx == currentIndex {
                                Image(systemName: "play.circle.fill")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                }
            }
            .navigationTitle("选集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showChapterList = false }
                }
            }
        }
    }
}

/// 原生播放器视图：AVPlayerViewController（aspect-fit、系统播放控件、画中画）。
/// 替换 SwiftUI `VideoPlayer`：后者无法设置 videoGravity，且全屏时控件布局不受控。
struct NativePlayerView: UIViewControllerRepresentable {
    let player: AVPlayer?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.videoGravity = .resizeAspect
        vc.showsPlaybackControls = true
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.view.backgroundColor = .black
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

/// 播放项构造（视频阅读器 / 浏览器播放器 / 选集面板共用）。
///
/// 根因说明（2026-12-25 影视全挂排查）：旧实现对「带防盗链头的 HLS」一律套 `HeaderProxyLoader`
/// 自定义 scheme，把 m3u8 里的变体与 .ts 分片也改写成 `legadohdr://`，再由 resourceLoader 下载后回传数据。
/// AVFoundation 的 HLS 栈不接受经 resourceLoader 回传的**媒体分片数据**（只允许 playlist / 密钥，
/// 分片必须是真实 http(s) 地址或重定向），且 contentType 传的是 MIME 而非 UTI——结果是黑屏、
/// 进度 --:--，直到 10s 超时。采集站 ▶ 路径总会带 Referer / UA，于是**每一次**首播都走这条必败路径。
///
/// 现在改为 AVURLAsset 原生选项：`AVURLAssetHTTPHeaderFieldsKey`（Referer / Cookie / Origin 等，
/// 对 HLS 的 master / variant / 分片 / 密钥请求全部生效）+ `AVURLAssetHTTPUserAgentKey`（iOS 16+ 正式 API），
/// 分片仍由系统 HLS 栈直接拉取。HeaderProxyLoader 保留类型以兼容旧代码，但不再用于播放。
enum MediaAssetFactory {
    /// 不应交给播放器的请求头（由系统按请求自行设置）
    private static let skipped: Set<String> = ["range", "host", "content-length", "accept-encoding", "connection"]

    static func asset(url: URL, headers: [String: String]) -> AVURLAsset {
        var fields: [String: String] = [:]
        var userAgent: String?
        for (key, value) in headers {
            let lower = key.lowercased()
            if skipped.contains(lower) || value.isEmpty { continue }
            if lower == "user-agent" { userAgent = value; continue }
            fields[key] = value
        }
        var options: [String: Any] = [:]
        if !fields.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = fields }
        if let userAgent { options[AVURLAssetHTTPUserAgentKey] = userAgent }
        return AVURLAsset(url: url, options: options.isEmpty ? nil : options)
    }

    static func playerItem(url: URL, headers: [String: String]) -> AVPlayerItem {
        AVPlayerItem(asset: asset(url: url, headers: headers))
    }

    /// 播放项失败监听：item.status == .failed 时回调一次（AVPlayer.status 不反映播放项错误）
    final class FailureWatch {
        private var observation: NSKeyValueObservation?
        private var fired = false

        init(item: AVPlayerItem, onFail: (() -> Void)?) {
            guard let onFail else { return }
            observation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                DispatchQueue.main.async {
                    guard let self, !self.fired else { return }
                    self.fired = true
                    print("[video] 带头播放失败，改纯净直连：\(item.error?.localizedDescription ?? "")")
                    onFail()
                }
            }
        }

        deinit { observation?.invalidate() }
    }
}


/// HLS / 普通媒体的请求头注入代理。
///
/// 背景：AVPlayer 不能为 HLS 直接设置请求头，而视频源常需 Referer / Origin 防盗链。
/// 做法：把请求 URL 的 scheme 换成自定义 scheme，由本代理拦截并重新发起带头的请求；
/// 对返回的 m3u8 文本做递归改写（把其中 https URL 也换成自定义 scheme），使变体与切片
/// 请求同样带上请求头。仅 GET，按 dataRequest 的 offset/length 切片响应。
final class HeaderProxyLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "legadohdr"
    private let headers: [String: String]
    private var tasks: [AVAssetResourceLoadingRequest: URLSessionDataTask] = [:]
    /// 自定义 scheme 会抹掉原始协议，按 host 记下来，避免 HTTP 站点被强制改成 HTTPS。
    private var schemeByHost: [String: String] = [:]
    /// v52：URLSession 完成回调在后台线程并发访问字典，必须加锁。
    private let lock = NSLock()

    init(headers: [String: String]) {
        self.headers = headers
    }

    /// 把原始 URL 改写到自定义 scheme，触发资源加载代理
    func proxiedURL(for original: URL) -> URL? {
        guard var c = URLComponents(url: original, resolvingAgainstBaseURL: false) else { return nil }
        if let host = original.host?.lowercased() {
            lock.lock(); schemeByHost[host] = original.scheme?.lowercased() ?? "https"; lock.unlock()
        }
        c.scheme = HeaderProxyLoader.scheme
        return c.url
    }

    func resourceLoader(_ rl: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        guard let customURL = req.request.url, let original = originalURL(customURL) else {
            req.finishLoading(with: NSError(domain: "legado", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无效的资源 URL"]))
            return true
        }
        var request = URLRequest(url: original)
        for (k, v) in headers where k.lowercased() != "range" {
            request.setValue(v, forHTTPHeaderField: k)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(NetworkService.iPhoneUA, forHTTPHeaderField: "User-Agent")
        }
        if let range = req.request.allHTTPHeaderFields?["Range"] {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            if let response {
                if let http = response as? HTTPURLResponse {
                    let ct = (http.allHeaderFields["Content-Type"] as? String) ?? ""
                    // v52：response 的 URL 必须保持自定义 scheme。用还原后的 https
                    // URL 会让 AVFoundation 据此解析相对 variant / segment，绕过代理。
                    let newResp = HTTPURLResponse(
                        url: customURL, statusCode: http.statusCode, httpVersion: nil,
                        headerFields: ct.isEmpty ? nil : ["Content-Type": ct]
                    ) ?? response
                    req.response = newResp
                } else {
                    req.response = response
                }
            }
            if let error {
                req.finishLoading(with: error)
                self.setTask(nil, for: req)
                return
            }
            guard let data, !data.isEmpty else {
                req.finishLoading()
                self.setTask(nil, for: req)
                return
            }
            let ct = (response as? HTTPURLResponse)?.allHeaderFields["Content-Type"] as? String ?? ""
            let isPlaylist = ct.contains("mpegurl") || ct.contains("vnd.apple.mpegurl")
                || data.prefix(20).starts(with: Data("#EXTM3U".utf8))
            var payload = data
            if isPlaylist, let text = String(data: data, encoding: .utf8) {
                let rewritten = self.rewritePlaylist(text, base: original)
                if let rdata = rewritten.data(using: .utf8) { payload = rdata }
            }
            // v52：AVFoundation 需要 contentInformationRequest 才稳定发起后续请求；
            // contentLength 必须是改写后的长度，否则 playlist 会被截断。
            if let info = req.contentInformationRequest {
                info.contentType = ct.isEmpty
                    ? (isPlaylist ? "application/vnd.apple.mpegurl" : "application/octet-stream")
                    : ct
                info.contentLength = Int64(payload.count)
                info.isByteRangeAccessSupported = true
            }
            self.respondData(payload, for: req)
            self.setTask(nil, for: req)
        }
        setTask(task, for: req)
        task.resume()
        return true
    }

    func resourceLoader(_ rl: AVAssetResourceLoader, didCancel req: AVAssetResourceLoadingRequest) {
        lock.lock()
        let t = tasks[req]
        tasks[req] = nil
        lock.unlock()
        t?.cancel()
    }

    private func setTask(_ t: URLSessionDataTask?, for req: AVAssetResourceLoadingRequest) {
        lock.lock(); defer { lock.unlock() }
        tasks[req] = t
    }

    private func respondData(_ data: Data, for req: AVAssetResourceLoadingRequest) {
        guard let dr = req.dataRequest else { req.finishLoading(); return }
        let offset = Int(dr.requestedOffset)
        let length = Int(dr.requestedLength)
        let lo = min(offset, data.count)
        let hi = min(offset + length, data.count)
        if hi > lo {
            dr.respond(with: data.subdata(in: lo..<hi))
        }
        req.finishLoading()
    }

    private func originalURL(_ custom: URL) -> URL? {
        guard var c = URLComponents(url: custom, resolvingAgainstBaseURL: false) else { return nil }
        lock.lock()
        let scheme = schemeByHost[custom.host?.lowercased() ?? ""] ?? "https"
        lock.unlock()
        c.scheme = scheme
        return c.url
    }

    /// v52：逐行改写 playlist。旧实现只替换绝对 https?:// URL，master.m3u8 里的
    /// 相对 variant / ts 会被按真实 https 解析，绕过代理丢掉 Referer → 黑屏 --:--。
    private func rewritePlaylist(_ text: String, base: URL) -> String {
        var lines: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { lines.append(raw); continue }
            if line.hasPrefix("#") {
                lines.append(rewriteAttributeURIs(line, base: base))
                continue
            }
            let abs: String
            let low = line.lowercased()
            if low.hasPrefix("http://") || low.hasPrefix("https://")
                || low.hasPrefix(Self.scheme + "://") {
                abs = line
            } else if let u = URL(string: line, relativeTo: base)?.absoluteURL {
                abs = u.absoluteString
            } else {
                lines.append(raw); continue
            }
            lines.append(proxyURLString(abs))
        }
        return lines.joined(separator: "\n")
    }

    private func proxyURLString(_ s: String) -> String {
        guard let u = URL(string: s),
              var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return s }
        // 已经是自定义 scheme 时别把 legadohdr 记成原始协议
        if let host = u.host?.lowercased(), (u.scheme?.lowercased() ?? "") != Self.scheme {
            lock.lock(); schemeByHost[host] = u.scheme?.lowercased() ?? "https"; lock.unlock()
        }
        c.scheme = Self.scheme
        return c.url?.absoluteString ?? s
    }

    /// #EXT-X-KEY / #EXT-X-MAP 的 URI="..." 里也可能是相对 key / init 段
    private func rewriteAttributeURIs(_ line: String, base: URL) -> String {
        guard let rx = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\"", options: []) else { return line }
        let ns = line as NSString
        let matches = rx.matches(in: line, range: NSRange(location: 0, length: ns.length))
        var out = line as NSString
        for m in matches.reversed() {
            let rel = ns.substring(with: m.range(at: 1))
            let abs: String
            if rel.lowercased().hasPrefix("http") || rel.lowercased().hasPrefix(Self.scheme) {
                abs = rel
            } else if let u = URL(string: rel, relativeTo: base)?.absoluteURL {
                abs = u.absoluteString
            } else { continue }
            out = out.replacingCharacters(in: m.range(at: 1), with: proxyURLString(abs)) as NSString
        }
        return out as String
    }
}
