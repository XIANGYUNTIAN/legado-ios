#!/usr/bin/env python3
"""从提交标题生成简洁的中文更新说明（AltStore 源 localizedDescription / Release 说明用）。

规则：
- 只要 Conventional Commits 前缀 feat / fix / perf（可带 scope 与 !），其余（wip/WIP/test/ci/chore/docs/
  refactor/style/build/merge/tmp/revert、无前缀）一律跳过；Merge 提交跳过。
- 去掉前缀与 scope、尾部（build N）/ (#N) 编号、行尾句号；过长截断到 MAX_CHARS。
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
MAX_CHARS = 60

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
    changed = True
    while changed:
        changed = False
        for r in TRAIL_RE:
            nb = r.sub("", body)
            if nb != body:
                body, changed = nb, True
    body = body.rstrip("。.；; ").strip()
    if body.lower().startswith(("wip", "tmp", "temp")):
        return None
    if not body:
        return None
    if len(body) > MAX_CHARS:
        body = body[: MAX_CHARS - 1].rstrip("，,、；; ") + "…"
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
        ("Merge feat/ui-p3-shelf (#23) into test/all-p3", None),
        ("tmp: debug", None),
        ("video: don't pass cookie-jar marker", None),
        ("fix(x): wip 调试", None),
        ("", None),
    ]
    bad = 0
    for subj, want in cases:
        got = clean_subject(subj)
        if got != want:
            bad += 1
            print(f"FAIL clean {subj!r}: got {got!r} want {want!r}")
    long = clean_subject("feat: " + "很" * 100)
    if not (long and len(long) == MAX_CHARS and long.endswith("…")):
        bad += 1
        print("FAIL truncate", long)
    notes = make_notes(["fix: A 修复", "fix(ui): A 修复。", "feat: B"] + [f"feat: 功能{i}" for i in range(20)])
    lines = notes.strip().split("\n")
    if lines[0] != HEADER or lines[1] != "- A 修复" or lines[2] != "- B" or len(lines) != 1 + MAX_LINES:
        bad += 1
        print("FAIL make_notes", lines)
    fb = make_notes(["chore: x", "WIP y", "Merge z"])
    if fb != f"{HEADER}\n- {FALLBACK}\n":
        bad += 1
        print("FAIL fallback", repr(fb))
    if make_notes([]) != f"{HEADER}\n- {FALLBACK}\n":
        bad += 1
        print("FAIL empty")
    print(f"make_notes self-test: {len(cases) + 4 - bad}/{len(cases) + 4} passed")
    return bad == 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(0 if self_test() else 1)
    subjects = [l.rstrip("\n") for l in sys.stdin]
    sys.stdout.write(make_notes(subjects))
