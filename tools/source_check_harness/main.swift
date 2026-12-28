import Foundation

// 书源校验结果排序（SourceCheckOrdering）逻辑测试。运行：bash tools/source_check_harness/run.sh

var failures = 0
var passed = 0
func eq<T: Equatable>(_ a: T, _ b: T, _ name: String) {
    if a == b { passed += 1 } else { failures += 1; print("FAIL: \(name) got \(a), want \(b)") }
}

typealias O = SourceCheckOrdering
let ids = ["a", "b", "c", "d", "e", "f"]
let status: [String: O.Status] = ["a": .ok, "b": .failed, "c": .ok, "d": .unknown, "e": .ok, "f": .failed]
let ms = ["a": 900, "b": 8000, "c": 120, "d": 0, "e": 120, "f": 300]

eq(O.order(ids: ids, status: status, ms: ms, duplicates: [], mode: .original), ids, "原顺序不动")
eq(O.order(ids: ids, status: status, ms: ms, duplicates: [], mode: .speed),
   ["c", "e", "a", "d", "b", "f"], "响应最快：可用按 ms 升序（同 ms 稳定）→ 无法检测 → 失效")
eq(O.order(ids: ids, status: status, ms: ms, duplicates: ["e"], mode: .problem),
   ["b", "f", "e", "d", "a", "c"], "问题优先：失效 → 重复 → 无法检测 → 可用")
eq(O.order(ids: ["x", "y"], status: [:], ms: [:], duplicates: [], mode: .speed), ["x", "y"], "全待检测保持原序")
eq(O.order(ids: ["x", "y"], status: ["x": .pending, "y": .ok], ms: ["y": 50], duplicates: [], mode: .speed),
   ["y", "x"], "已出结果的可用源排在待检测前")
eq(O.order(ids: ["p", "q"], status: ["p": .ok, "q": .ok], ms: [:], duplicates: [], mode: .speed),
   ["p", "q"], "缺 ms 的可用源排在后面（Int.max），同级稳定")
eq(O.msText(85), "85 ms", "ms 文案")
eq(O.msText(1234), "1.2 s", "秒文案")
eq(O.msText(-3), "0 ms", "负数归零")

print("source_check_harness: \(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
