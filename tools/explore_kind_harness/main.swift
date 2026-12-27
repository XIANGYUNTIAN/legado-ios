import Foundation

// 发现分类纯逻辑测试：legado-E ExploreKind（url/text/button/toggle/select + style）解析、分段、
// 控件取值、FlexboxLayout 折行、缓存键 / 新鲜度、磁盘缓存与 infoMap 持久化。
// usage: bash tools/explore_kind_harness/run.sh

var failures = 0
var checks = 0
func expect(_ cond: Bool, _ msg: @autoclosure () -> String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ " + msg()) }
}
func expectEq<T: Equatable>(_ a: T, _ b: T, _ what: String) {
    expect(a == b, "\(what): got \(a)，期望 \(b)")
}

// ---------- 旧写法 ----------
do {
    let k = ExploreKindParser.parse("玄幻::/fl/1_{{page}}.html&&都市::/fl/2_{{page}}.html\n男频\n仙侠::<js>'/x?p='+page</js>")
    expectEq(k.count, 4, "行写法条数")
    expectEq(k.map(\.title), ["玄幻", "都市", "男频", "仙侠"], "行写法标题")
    expect(k[0].isNavigable && !k[2].isNavigable && k[2].isSectionHeader, "无地址为分组标题")
    expectEq(k[3].url ?? "", "<js>'/x?p='+page</js>", "地址里的 JS 原样保留")
    expect(!ExploreKindParser.needsFlexLayout(k), "旧写法不需要弹性布局")
    let secs = ExploreKindParser.sections(k)
    expectEq(secs.count, 2, "分段数")
    expectEq(secs[1].title ?? "", "男频", "第二段标题")
}

// ---------- legado-E JSON：控件 + style ----------
let json = #"""
[
  {"title":"分类","url":"","style":{"layout_flexBasisPercent":1}},
  {"title":"最新","url":"/new/{{page}}","style":{"layout_flexGrow":1,"layout_flexBasisPercent":0.25}},
  {"title":"热门","url":"/hot/{{page}}","style":{"layout_flexGrow":"1","layout_flexBasisPercent":"0.25","layout_wrapBefore":"false"}},
  {"title":"关键词","type":"text","viewName":"'搜索'","action":"java.refreshExplore()","style":{"layout_flexBasisPercent":0.7}},
  {"title":"搜","type":"button","action":"infoMap.put('k', result)","style":{"layout_flexGrow":1,"layout_justifySelf":"flex_end"}},
  {"title":"连载","type":"toggle","chars":[null,"✅","❎"],"default":"❎","style":{"layout_justifySelf":"right","layout_wrapBefore":true}},
  {"title":"排序","type":"select","chars":["人气",2,true],"viewName":"infoMap['排序']+'排序'"},
  {"title":"空选","type":"select"},
  {"title":"怪控件","type":"slider"},
  {"name":"登录式名称","type":"button","action":"1"},
  {"title":"小标签","url":"","style":{"layout_flexBasisPercent":0.3}},
  {"title":"搜索结果","url":"/s?k={{infoMap['关键词']}}&o={{infoMap.get('排序')}}&p={{page}}"}
]
"""#
let kinds = ExploreKindParser.parse(json)
do {
    expectEq(kinds.count, 11, "JSON 条数（未知控件跳过）")
    expectEq(kinds.map(\.type.rawValue), ["url", "url", "url", "text", "button", "toggle", "select", "select", "button", "url", "url"], "类型")
    expectEq(kinds.map(\.index), Array(0..<11), "序号连续")
    expect(kinds[0].isSectionHeader && kinds[0].isFullWidth, "整行无地址 = 分组标题")
    expect(kinds[1].isNavigable && kinds[1].resolvedStyle.flexGrow == 1 && kinds[1].style?.basisFraction == 0.25, "style 数字")
    expect(kinds[2].resolvedStyle.flexGrow == 1 && kinds[2].style?.basisFraction == 0.25 && kinds[2].resolvedStyle.wrapBefore == false, "style 字符串宽松解析")
    expect(kinds[3].isControl && !kinds[3].isNavigable && kinds[3].viewName == "'搜索'" && kinds[3].action == "java.refreshExplore()", "text 控件")
    expectEq(kinds[5].chars, ["✅", "❎"], "toggle chars 去 null")
    expectEq(kinds[5].defaultValue ?? "", "❎", "toggle default")
    expect(kinds[5].resolvedStyle.wrapBefore && kinds[5].resolvedStyle.justifySelf == "right", "wrapBefore / justifySelf")
    expectEq(kinds[6].chars, ["人气", "2", "true"], "select chars 强转字符串")
    expectEq(kinds[7].options, ["chars", "is null"], "空 chars 占位（legado 同）")
    expectEq(kinds[8].title, "登录式名称", "name 作标题")
    expect(kinds[9].isLabel && !kinds[9].isSectionHeader, "窄宽度无地址 = 行内标签")
    expect(ExploreKindParser.needsFlexLayout(kinds) && ExploreKindParser.hasUsableEntries(kinds), "需要弹性布局")
    let secs = ExploreKindParser.sections(kinds)
    expectEq(secs.count, 1, "JSON 分段数")
    expectEq(secs[0].title ?? "", "分类", "JSON 分段标题")
    expectEq(secs[0].kinds.count, 10, "控件与行内标签留在段内")
    // JSON5 / 单值 chars / type 大写
    #if canImport(Darwin)
    let j5 = ExploreKindParser.parse("[{title:'A',type:'SELECT',chars:'x'},{title:'B',url:'/b',},]")
    expect(j5.count == 2 && j5[0].type == .select && j5[0].chars == ["x"] && j5[1].isNavigable, "JSON5 宽松：\(j5)")
    #endif
    let up = ExploreKindParser.parse(#"[{"title":"A","type":"SELECT","chars":"x"}]"#)
    expect(up.count == 1 && up[0].type == .select && up[0].chars == ["x"], "type 大写 / 单值 chars：\(up)")
    // 只有控件、没有分类：仍可用
    expect(ExploreKindParser.hasUsableEntries(ExploreKindParser.parse(#"[{"title":"k","type":"text"}]"#)), "只有控件也算可用")
    expect(!ExploreKindParser.hasUsableEntries(ExploreKindParser.parse(#"[{"title":"标题"}]"#)), "只有标题不可用")
    // Codable 往返（磁盘缓存 / 状态）
    let data = try! JSONEncoder().encode(kinds)
    let back = try! JSONDecoder().decode([ExploreKind].self, from: data)
    expect(back == kinds, "ExploreKind Codable 往返")
}

// ---------- 控件取值 ----------
do {
    expectEq(ExploreControlLogic.literalViewName("'搜索'"), "搜索", "viewName 字面量")
    expect(ExploreControlLogic.literalViewName("'a'") == "a", "3 字符字面量")
    expect(ExploreControlLogic.literalViewName("''") == nil, "太短不算")
    expect(ExploreControlLogic.literalViewName("'" + String(repeating: "长", count: 18) + "'") == nil, "超过 19 不算")
    expect(ExploreControlLogic.literalViewName("'a'+'b'") == nil, "含引号为 JS")
    expect(ExploreControlLogic.literalViewName("infoMap['x']") == nil, "非字面量")
    let primed = ExploreControlLogic.primedInfoMap(["连载": "✅", "关键词": "abc"], kinds: kinds)
    expectEq(primed["连载"] ?? "", "✅", "已有值不覆盖")
    expectEq(primed["排序"] ?? "", "人气", "select 无 default 取第一个")
    expectEq(primed["空选"] ?? "", "chars", "空 chars 取占位")
    expectEq(primed["关键词"] ?? "", "abc", "text 不动")
    expectEq(ExploreControlLogic.primedInfoMap([:], kinds: kinds)["连载"] ?? "", "❎", "toggle 取 default")
    expectEq(ExploreControlLogic.primedInfoMap(["连载": ""], kinds: kinds)["连载"] ?? "", "❎", "空串视为缺值")
    expectEq(ExploreControlLogic.nextToggleValue(current: "✅", options: ["✅", "❎"]), "❎", "toggle 下一个")
    expectEq(ExploreControlLogic.nextToggleValue(current: "❎", options: ["✅", "❎"]), "✅", "toggle 循环")
    expectEq(ExploreControlLogic.nextToggleValue(current: "?", options: ["✅", "❎"]), "✅", "未知值从头")
    expectEq(ExploreControlLogic.toggleLabel(value: "✅", name: "连载", style: kinds[5].resolvedStyle), "连载✅", "right：名+值")
    expectEq(ExploreControlLogic.toggleLabel(value: "✅", name: "连载", style: .default), "✅连载", "默认：值+名")
}

// ---------- 弹性布局 ----------
do {
    func item(_ w: Double, _ s: ExploreFlexStyle = .default) -> ExploreFlexItem { ExploreFlexItem(intrinsicWidth: w, style: s) }
    // 4 个 25% 恰好一行
    let q = ExploreFlexStyle(flexBasisPercent: 0.25)
    var f = ExploreFlexEngine.layout([item(40, q), item(40, q), item(40, q), item(40, q)], containerWidth: 332, spacing: 8)
    expectEq(f.map(\.line), [0, 0, 0, 0], "4×25% 一行")
    expectEq(f.map(\.width), [77, 77, 77, 77], "4×25% 宽度")
    expectEq(f.map(\.x), [0, 85, 170, 255], "4×25% x")
    // 5 个 25% → 第 5 个换行
    f = ExploreFlexEngine.layout(Array(repeating: item(40, q), count: 5), containerWidth: 332, spacing: 8)
    expectEq(f.map(\.line), [0, 0, 0, 0, 1], "5×25% 换行")
    // 自然宽度折行
    f = ExploreFlexEngine.layout([item(100), item(100), item(100), item(100)], containerWidth: 300, spacing: 10)
    expectEq(f.map(\.line), [0, 0, 1, 1], "自然宽度折行（100+10+100+10+100 > 300）")
    expectEq(f.map(\.width), [100, 100, 100, 100], "无 grow 不拉伸")
    // grow 分配剩余
    let g1 = ExploreFlexStyle(flexGrow: 1), g2 = ExploreFlexStyle(flexGrow: 2)
    f = ExploreFlexEngine.layout([item(50, g1), item(50, g2), item(50)], containerWidth: 300, spacing: 0)
    expectEq(f.map(\.width), [100, 150, 50], "grow 1:2 分配 150")
    // wrapBefore
    let wb = ExploreFlexStyle(wrapBefore: true)
    f = ExploreFlexEngine.layout([item(50), item(50, wb), item(50)], containerWidth: 300, spacing: 8)
    expectEq(f.map(\.line), [0, 1, 1], "wrapBefore 强制换行")
    expectEq(ExploreFlexEngine.layout([item(50, wb)], containerWidth: 300, spacing: 8).map(\.line), [0], "首项 wrapBefore 不产生空行")
    // 整行 + 百分数写法
    f = ExploreFlexEngine.layout([item(30), item(30, ExploreFlexStyle(flexBasisPercent: 100)), item(30)], containerWidth: 200, spacing: 8)
    expectEq(f.map(\.line), [0, 1, 2], "100%（>1 视为百分数）独占一行")
    expectEq(f[1].width, 200, "整行宽度")
    // 超宽单项收缩到容器
    f = ExploreFlexEngine.layout([item(500)], containerWidth: 200, spacing: 8)
    expectEq(f[0].width, 200, "超宽收缩")
    // 70% 输入框 + grow 按钮同一行
    f = ExploreFlexEngine.layout([item(120, kinds[3].resolvedStyle), item(30, kinds[4].resolvedStyle)], containerWidth: 300, spacing: 8)
    expect(f[0].line == 0 && f[1].line == 0 && abs(f[0].width + f[1].width + 8 - 300) < 0.01, "输入框 + 按钮填满一行：\(f)")
}

// ---------- 缓存键 / 新鲜度 ----------
do {
    let a = ExploreCacheKey.kinds(sourceUrl: "https://a.com", exploreUrl: "@js:1", jsLib: nil, header: nil, lastUpdateTime: 1)
    expectEq(a, ExploreCacheKey.kinds(sourceUrl: "https://a.com", exploreUrl: "@js:1", jsLib: nil, header: nil, lastUpdateTime: 1), "键稳定")
    expect(a != ExploreCacheKey.kinds(sourceUrl: "https://a.com", exploreUrl: "@js:2", jsLib: nil, header: nil, lastUpdateTime: 1), "改 exploreUrl 失效")
    expect(a != ExploreCacheKey.kinds(sourceUrl: "https://a.com", exploreUrl: "@js:1", jsLib: "x", header: nil, lastUpdateTime: 1), "改 jsLib 失效")
    expect(a != ExploreCacheKey.kinds(sourceUrl: "https://a.com", exploreUrl: "@js:1", jsLib: nil, header: nil, lastUpdateTime: 2), "改更新时间失效")
    expect(ExploreCacheKey.hash(["ab", "c"]) != ExploreCacheKey.hash(["a", "bc"]), "分段边界参与哈希")
    expect(a.hasPrefix("k-") && a.count == 18, "键格式：\(a)")
    let b1 = ExploreCacheKey.books(sourceUrl: "s", kindUrl: "/k", infoMap: ["a": "1", "b": "2"], lastUpdateTime: 0)
    expectEq(b1, ExploreCacheKey.books(sourceUrl: "s", kindUrl: "/k", infoMap: ["b": "2", "a": "1"], lastUpdateTime: 0), "infoMap 顺序无关")
    expect(b1 != ExploreCacheKey.books(sourceUrl: "s", kindUrl: "/k", infoMap: ["a": "1", "b": "3"], lastUpdateTime: 0), "控件值变化 → 不同缓存")
    let now = Date(timeIntervalSince1970: 1_000_000)
    let day = 24 * 3600.0
    expectEq(ExploreCacheKey.freshness(savedAt: now.addingTimeInterval(-3600), now: now, ttl: day, maxAge: 7 * day), .fresh, "1 小时新鲜")
    expectEq(ExploreCacheKey.freshness(savedAt: now.addingTimeInterval(-2 * day), now: now, ttl: day, maxAge: 7 * day), .stale, "2 天陈旧")
    expectEq(ExploreCacheKey.freshness(savedAt: now.addingTimeInterval(-8 * day), now: now, ttl: day, maxAge: 7 * day), .expired, "8 天过期")
    expectEq(ExploreCacheKey.freshness(savedAt: now.addingTimeInterval(60), now: now, ttl: day, maxAge: 7 * day), .stale, "未来时间当陈旧")
}

// ---------- 磁盘缓存 / infoMap 持久化 ----------
do {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("explore-harness-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = ExploreDiskCache(directory: dir.appendingPathComponent("cache"))
    let t0 = Date(timeIntervalSince1970: 2_000_000)
    cache.write("k-abc", payload: json, now: t0)
    let e = cache.read("k-abc")
    expect(e?.payload == json && e?.savedAt == t0, "磁盘缓存读回")
    expectEq(ExploreKindParser.parse(e?.payload ?? "").count, 11, "缓存文本可再解析")
    expect(cache.read("k-none") == nil, "未命中")
    cache.write("../evil/x", payload: "p", now: t0)
    expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("evil").path), "键里的路径字符被过滤")
    cache.remove("k-abc")
    expect(cache.read("k-abc") == nil, "删除")
    // 新实例（模拟重启）仍能读
    cache.write("k-def", payload: "x", now: t0)
    expect(ExploreDiskCache(directory: dir.appendingPathComponent("cache")).read("k-def")?.payload == "x", "重启后可读")

    let storeFile = dir.appendingPathComponent("infomap.json")
    let store = ExploreInfoMapStore(fileURL: storeFile)
    expect(store.get("s1").isEmpty, "空 infoMap")
    store.set(["排序": "人气", "关键词": "斗罗"], for: "s1")
    store.set(["x": "1"], for: "s2", seconds: 60, now: t0)
    let reopened = ExploreInfoMapStore(fileURL: storeFile)
    expectEq(reopened.get("s1"), ["排序": "人气", "关键词": "斗罗"], "infoMap 重启后保留")
    expectEq(reopened.get("s2", now: t0.addingTimeInterval(30)), ["x": "1"], "save(60) 30 秒内有效")
    expect(reopened.get("s2", now: t0.addingTimeInterval(61)).isEmpty, "save(60) 到期作废")
    reopened.set([:], for: "s1")
    expect(ExploreInfoMapStore(fileURL: storeFile).get("s1").isEmpty, "清空即删除")
}

// ---------- infoMap 状态（JS 读回）----------
do {
    let s = ExploreInfoMapState.decode(#"{"map":{"a":"1","n":"2"},"seconds":90,"need":false,"snapshot":{"a":"0"}}"#)
    expect(s?.map == ["a": "1", "n": "2"] && s?.saveSeconds == 90 && s?.needSave == false && s?.savedNowSnapshot == ["a": "0"], "decode：\(String(describing: s))")
    expect(s?.mapToPersist(original: [:], byDefault: true) == ["a": "0"], "save(…, false) 只写 saveNow 快照")
    let plain = ExploreInfoMapState.decode(#"{"map":{"a":"1"},"seconds":0,"need":null,"snapshot":null}"#)!
    expect(plain.needSave == nil && plain.savedNowSnapshot == nil, "null 字段")
    expect(plain.mapToPersist(original: ["a": "0"], byDefault: true) == ["a": "1"], "动作默认保存改动")
    expect(plain.mapToPersist(original: ["a": "1"], byDefault: true) == nil, "无改动不写")
    expect(plain.mapToPersist(original: ["a": "0"], byDefault: false) == nil, "请求阶段默认不写")
    let saved = ExploreInfoMapState.decode(#"{"map":{"a":"1"},"seconds":0,"need":true,"snapshot":null}"#)!
    expect(saved.mapToPersist(original: ["a": "1"], byDefault: false) == ["a": "1"], "save() 总写")
    expect(ExploreInfoMapState.decode("not json") == nil, "坏 JSON")
}

print(failures == 0 ? "explore_kind_harness: \(checks) checks passed" : "explore_kind_harness: \(failures)/\(checks) FAILED")
exit(failures == 0 ? 0 : 1)
