#!/usr/bin/env python3
"""从提交标题生成简洁的中文更新说明（AltStore 源 localizedDescription / Release 说明用）。

规则：
- 只要 Conventional Commits 前缀 feat / fix / perf（可带 scope 与 !），其余（wip/WIP/test/ci/chore/docs/
  refactor/style/build/merge/tmp/revert、无前缀）一律跳过；Merge 提交跳过。
- chore(release) 集成提交本身跳过（它合入的 feat/fix 提交各自出现在 git log --no-merges 里）。
- 内部修复不进说明：fix 提交标题提到编译 / 测试 / CI / 类型 / 解包 / harness / 正则等实现细节的整条跳过；
  feat / perf 里提到这些的分句（按 ；; 切）与括号注释删掉，剩余为空则跳过。
- 去掉前缀与 scope、尾部（build N）/ (#N) 编号、行尾句号。
- 过长（> MAX_CHARS）只在分句边界（，；、 , ; ——  + ）截断，不加省略号、绝不截在句子中间；
  前 MAX_CHARS 字内没有边界时保留到第一个边界（不超过 HARD_MAX），仍没有就整句保留。
- 去重（忽略空白与标点），保持时间顺序（git log 新→旧），最多 10 行。
- 标题「本次更新」；一条都没有时写「常规修复与优化」。

usage:
  git log --no-merges --format=%s RANGE | make_notes.py > notes.md
  make_notes.py --self-test
"""
import re
import sys

HEADER = "本次更新"
FALLBACK = "常规修复与优化"
MAX_LINES = 10
MAX_CHARS = 40
HARD_MAX = 60

# 实现细节关键词：fix 提交命中即整条跳过；feat/perf 命中的分句/括号删掉
INTERNAL_RE = re.compile(
    r"编译|测试|单测|自测|harness|\bCI\b|构建脚本|workflow|runner|Optional|未解包|解包|"
    r"显式类型|类型推断|类型检查|\b类型\b|注记判定|正则|\\d|迁移目标|lint|warning|告警|"
    r"更新说明|release notes|make_notes",
    re.I,
)
INTERNAL_FIX_RE = re.compile(
    r"编译|测试|单测|自测|harness|\bCI\b|构建|workflow|runner|Optional|解包|类型|注记判定|正则|lint|warning|告警",
    re.I,
)
PAREN_RE = re.compile(r"[（(][^（()）]*[)）]")
CLAUSE_SPLIT_RE = re.compile(r"\s*[；;]\s*")
BOUNDARY_RE = re.compile(r"[，；、,;]|——|\s\+\s")

KEEP = {"feat", "fix", "perf"}
PREFIX_RE = re.compile(r"^\s*([A-Za-z]+)(\([^)]*\))?(!)?\s*[:：]\s*(.+)$")
TRAIL_RE = [
    re.compile(r"\s*[（(]\s*build\s*\d+\s*[)）]\s*$", re.I),
    re.compile(r"\s*[（(]\s*#\d+\s*[)）]\s*$"),
    re.compile(r"\s*[，,]?\s*build\s*\d+\s*$", re.I),
]


def clean_subject(subject):
    """返回清洗后的说明行；不该进更新说明的返回 None。"""
    s = (subject or "").strip()
    if not s or s.lower().startswith("merge ") or s.lower().startswith("revert"):
        return None
    m = PREFIX_RE.match(s)
    if not m:
        return None
    kind = m.group(1)
    # 只认 feat / fix / perf（兼容首字母大写 Feat）；WIP / FIX 这类全大写前缀视为非正式提交
    if kind.lower() not in KEEP or kind.isupper():
        return None
    body = m.group(4).strip()
    if kind.lower() == "fix" and INTERNAL_FIX_RE.search(body):
        return None
    changed = True
    while changed:
        changed = False
        for r in TRAIL_RE:
            nb = r.sub("", body)
            if nb != body:
                body, changed = nb, True
    if body.lower().startswith(("wip", "tmp", "temp")):
        return None
    # 括号注释里的实现细节删掉
    body = PAREN_RE.sub(lambda mm: "" if INTERNAL_RE.search(mm.group(0)) else mm.group(0), body)
    # 命中实现细节的分句删掉
    clauses = [c for c in CLAUSE_SPLIT_RE.split(body) if c.strip() and not INTERNAL_RE.search(c)]
    body = "；".join(c.strip() for c in clauses)
    body = body.rstrip("。.；;，, ").strip()
    if not body:
        return None
    return shorten(body)


def shorten(body):
    """超过 MAX_CHARS 时在分句边界截断，不加省略号、不截半句。"""
    if len(body) <= MAX_CHARS:
        return body
    cuts = [mm.start() for mm in BOUNDARY_RE.finditer(body)]
    inside = [c for c in cuts if 8 <= c <= MAX_CHARS]
    if inside:
        return body[: inside[-1]].rstrip("，,、；; ").strip()
    after = [c for c in cuts if MAX_CHARS < c <= HARD_MAX]
    if after:
        return body[: after[0]].rstrip("，,、；; ").strip()
    return body


def norm_key(line):
    return re.sub(r"[\s\W_]+", "", line.lower())


def make_notes(subjects):
    out, seen = [], set()
    for subj in subjects:
        line = clean_subject(subj)
        if not line:
            continue
        k = norm_key(line)
        if not k or k in seen:
            continue
        seen.add(k)
        out.append(line)
        if len(out) >= MAX_LINES:
            break
    lines = [HEADER]
    if out:
        lines += [f"- {l}" for l in out]
    else:
        lines.append(f"- {FALLBACK}")
    return "\n".join(lines) + "\n"


def self_test():
    cases = [
        ("feat(cover): 自动获取封面——内嵌封面（build 31）", "自动获取封面——内嵌封面"),
        ("fix(ui): 书架大标题被 chips 行背景盖住发白（build 35）", "书架大标题被 chips 行背景盖住发白"),
        ("fix: 对照小浣熊阅读 0.1.27 移植 (#12)", "对照小浣熊阅读 0.1.27 移植"),
        ("perf: 规则缓存。", "规则缓存"),
        ("feat!: 破坏性变更", "破坏性变更"),
        ("Feat(shelf): 首字母大写", "首字母大写"),
        ("wip(maker-av): 半成品", None),
        ("WIP stability: RegexCache", None),
        ("WIP: x", None),
        ("FIX: shouting", None),
        ("test: integrate #26 + #27 (build 32)", None),
        ("ci(dist): publish", None),
        ("chore: bump", None),
        ("chore(release): build 36 集成 #31 听书滚动跟读、#32 书籍信息识别", None),
        ("Merge feat/ui-p3-shelf (#23) into test/all-p3", None),
        ("tmp: debug", None),
        ("video: don't pass cookie-jar marker", None),
        ("fix(x): wip 调试", None),
        ("", None),
        # 内部编译/测试修复整条跳过
        ("fix(meta): 漫画包导入书名显式类型，修复 Optional 未解包编译错误", None),
        ("fix(meta): 注记判定只认阿拉伯数字，修复「张三」「李四」「第一序列」作者被当成注记（Apple 平台正则 \\d 匹配汉字数字）；迁移目标显式类型", None),
        ("fix(ci): runner 未分配自动改派", None),
        ("fix: harness 超时", None),
        ("fix(comic): 测试用例补齐", None),
        # feat 里的实现细节分句删掉，用户可见部分保留
        ("feat(shelf): 本地书自动识别书名作者、编辑书籍信息；更新页国内镜像线路；简洁中文更新说明",
         "本地书自动识别书名作者、编辑书籍信息；更新页国内镜像线路"),
        ("feat: 「我的」新增制作书源磁贴，与书源管理并列；移除重复的阅读设置入口（build 37）",
         "「我的」新增制作书源磁贴，与书源管理并列；移除重复的阅读设置入口"),
        ("feat(x): 新增换源页（含 harness 测试）", "新增换源页"),
        ("feat(x): 新增 CI 测试", None),
        # 过长：分句边界截断，不加省略号
        ("fix(tts): 滚动模式听书从视口顶部第一段开始 + 跟读静置 5 秒自动恢复 + 跨章平滑跟读",
         "滚动模式听书从视口顶部第一段开始 + 跟读静置 5 秒自动恢复 + 跨章平滑跟读"),
        ("fix(tts): 滚动模式听书从视口顶部第一段开始 + 跟读静置五秒后自动恢复到朗读处 + 跨章平滑跟读",
         "滚动模式听书从视口顶部第一段开始 + 跟读静置五秒后自动恢复到朗读处"),
        ("feat: 发现页分类控件、弹性布局、分类缓存、首页书单缓存，制作书源无扩展名 HLS 识别与点击才播放",
         "发现页分类控件、弹性布局、分类缓存、首页书单缓存"),
    ]
    bad = 0
    for subj, want in cases:
        got = clean_subject(subj)
        if got != want:
            bad += 1
            print(f"FAIL clean {subj!r}: got {got!r} want {want!r}")
    extra = 0
    # 没有任何边界的长句：整句保留，不截断、不加省略号
    extra += 1
    long = clean_subject("feat: " + "很" * 100)
    if long != "很" * 100:
        bad += 1
        print("FAIL no-boundary long", long)
    # 任意输出都不含省略号、不以逗号顿号结尾
    extra += 1
    for subj, _ in cases:
        got = clean_subject(subj)
        if got and (got.endswith(("…", "，", "、", "；", ",")) or "…" in got):
            bad += 1
            print("FAIL tail", got)
            break
    # 超长且边界在 MAX_CHARS 之后：截到第一个边界
    extra += 1
    got = shorten("甲" * 45 + "，" + "乙" * 10)
    if got != "甲" * 45:
        bad += 1
        print("FAIL boundary-after", got)
    extra += 1
    notes = make_notes(["fix: A 修复", "fix(ui): A 修复。", "feat: B"] + [f"feat: 功能{i}" for i in range(20)])
    lines = notes.strip().split("\n")
    if lines[0] != HEADER or lines[1] != "- A 修复" or lines[2] != "- B" or len(lines) != 1 + MAX_LINES:
        bad += 1
        print("FAIL make_notes", lines)
    extra += 1
    fb = make_notes(["chore: x", "WIP y", "Merge z", "fix: 修复编译错误"])
    if fb != f"{HEADER}\n- {FALLBACK}\n":
        bad += 1
        print("FAIL fallback", repr(fb))
    extra += 1
    if make_notes([]) != f"{HEADER}\n- {FALLBACK}\n":
        bad += 1
        print("FAIL empty")
    total = len(cases) + extra
    print(f"make_notes self-test: {total - bad}/{total} passed")
    return bad == 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(0 if self_test() else 1)
    subjects = [l.rstrip("\n") for l in sys.stdin]
    sys.stdout.write(make_notes(subjects))
