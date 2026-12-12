import Foundation
import XCTest
@testable import KnowDoCore

/// 跑仓库根目录 contracts/v1 下的共享契约样例（格式见 contracts/README.md）。
/// status=agreed 必须通过；status=decision-needed 跳过但打印，等用户/Jarvis 定案。
/// 可用环境变量 KNOWDO_CONTRACTS_DIR 指向别处（例如以后迁到安卓仓库的 contracts/v1）。
final class ContractTests: XCTestCase {

    // MARK: - 读样例

    private static var contractsDir: URL {
        if let env = ProcessInfo.processInfo.environment["KNOWDO_CONTRACTS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        var u = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { u.deleteLastPathComponent() }   // …/Packages/KnowDoCore/Tests/KnowDoCoreTests/本文件 → 仓库根
        return u.appendingPathComponent("contracts/v1")
    }

    private struct Suite {
        let raw: [String: JSONValue]
        var cases: [[String: JSONValue]] { raw["cases"]?.arrayValue?.compactMap(\.objectValue) ?? [] }
    }

    private func loadSuite(_ name: String) throws -> Suite {
        let url = Self.contractsDir.appendingPathComponent("\(name).json")
        let data = try Data(contentsOf: url)
        guard let o = try JSONValue.parse(data).objectValue else {
            throw NSError(domain: "contract", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(name).json 顶层不是对象"])
        }
        return Suite(raw: o)
    }

    /// 遍历一组样例：agreed 交给 body 断言；decision-needed 打印后跳过。返回实际跑了几条。
    @discardableResult
    private func run(_ suiteName: String, _ body: (_ name: String, _ c: [String: JSONValue]) throws -> Void) throws -> Int {
        let suite = try loadSuite(suiteName)
        var ran = 0
        for c in suite.cases {
            let name = c["name"]?.stringValue ?? "?"
            switch c["status"]?.stringValue {
            case "agreed":
                try body(name, c)
                ran += 1
            case "decision-needed":
                print("⏭  契约 \(suiteName)/\(name) 待决定，跳过：\(c["note"]?.stringValue ?? "")")
            default:
                XCTFail("契约 \(suiteName)/\(name) 的 status 不认识：\(c["status"]?.stringValue ?? "缺失")（只认 agreed / decision-needed）")
            }
        }
        XCTAssertGreaterThan(ran, 0, "\(suiteName) 一条 agreed 样例都没跑")
        return ran
    }

    private func int64(_ v: JSONValue?) -> Int64? {
        if case .number(let n)? = v { return Int64(n) }
        return nil
    }

    // MARK: - merge

    func testMergeContract() throws {
        try run("merge") { name, c in
            let input = c["input"]?.objectValue ?? [:]
            func tasks(_ k: String) -> [TaskItem] {
                (input[k]?.arrayValue ?? []).compactMap(\.objectValue).map { TaskItem(jsonObject: $0) }
            }
            let merged = TaskMerge.merge(local: tasks("local"), remote: tasks("remote"))
            let byId = Dictionary(merged.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for (id, exp) in c["expected"]?.objectValue ?? [:] {
                guard let t = byId[id] else { XCTFail("[\(name)] 缺任务 \(id)"); continue }
                let fields = exp.objectValue ?? [:]
                if let title = fields["title"]?.stringValue { XCTAssertEqual(t.title, title, "[\(name)] \(id).title") }
                if let del = fields["deleted"]?.boolValue { XCTAssertEqual(t.deleted, del, "[\(name)] \(id).deleted") }
            }
            XCTAssertEqual(Set(byId.keys), Set((c["expected"]?.objectValue ?? [:]).keys), "[\(name)] 任务集合")
        }
    }

    // MARK: - time

    func testTimeContract() throws {
        let suite = try loadSuite("time")
        let saved = NSTimeZone.default
        if let tz = suite.raw["tz"]?.stringValue, let zone = TimeZone(identifier: tz) { NSTimeZone.default = zone }
        defer { NSTimeZone.default = saved }

        try run("time") { name, c in
            let input = c["input"]?.stringValue ?? ""
            switch c["op"]?.stringValue {
            case "date_to_ts":
                let ms = SbTime.dateToTs(input).map { SbTime.parseIsoMs($0) }
                XCTAssertEqual(ms, int64(c["expected_ms"]), "[\(name)]")
            case "next_start_to_ts":
                let ms = SbTime.nextStartToTs(input).map { SbTime.parseIsoMs($0) }
                XCTAssertEqual(ms, int64(c["expected_ms"]), "[\(name)]")
            case "ts_to_date":
                XCTAssertEqual(SbTime.tsToDate(input), c["expected"]?.stringValue, "[\(name)]")
            case "ts_to_next_start":
                XCTAssertEqual(SbTime.tsToNextStart(input), c["expected"]?.stringValue, "[\(name)]")
            case "parse_iso_ms":
                XCTAssertEqual(SbTime.parseIsoMs(input), int64(c["expected_ms"]), "[\(name)]")
            default:
                XCTFail("[\(name)] 不认识的 op")
            }
        }
    }

    // MARK: - subtasks

    func testSubtasksContract() throws {
        try run("subtasks") { name, c in
            let input = c["input"]?.objectValue ?? [:]
            var t = TaskItem()
            t.durationMinutes = input["durationMinutes"]?.intValue ?? 30
            let subs = input["subtasks"]?.arrayValue ?? []
            if !subs.isEmpty { t.extras["subtasks"] = .array(subs) }
            let exp = c["expected"]?.objectValue ?? [:]
            XCTAssertEqual(t.subtasksTotalMinutes, exp["total_minutes"]?.intValue, "[\(name)] total")
            t.syncDurationFromSubtasks()
            XCTAssertEqual(t.durationMinutes, exp["duration_after_sync"]?.intValue, "[\(name)] duration")
        }
    }

    // MARK: - idle_nag

    func testIdleNagContract() throws {
        try run("idle_nag") { name, c in
            let s = IdleNagSettings(json: c["input"]?.objectValue ?? [:])
            let exp = c["expected"]?.objectValue ?? [:]
            if let v = exp["profile"]?.stringValue { XCTAssertEqual(s.profile, v, "[\(name)] profile") }
            if let v = exp["effective_max_rounds"]?.intValue { XCTAssertEqual(s.effectiveMaxRounds ?? -1, v, "[\(name)] effective_max_rounds") }
            if let v = exp["nag_active"]?.boolValue { XCTAssertEqual(s.nagActive, v, "[\(name)] nag_active") }
            if let v = exp["suppress_idle_page"]?.boolValue { XCTAssertEqual(s.suppressIdlePage, v, "[\(name)] suppress_idle_page") }
            if let v = exp["effective_sound"]?.boolValue { XCTAssertEqual(s.effectiveSound, v, "[\(name)] effective_sound") }
            if let v = exp["idle_minutes"]?.intValue { XCTAssertEqual(s.idleMinutes, v, "[\(name)] idle_minutes") }
            if let v = exp["first_repeat_minutes"]?.intValue { XCTAssertEqual(s.secondGapMinutes, v, "[\(name)] first_repeat_minutes") }
            if let v = exp["repeat_minutes"]?.intValue { XCTAssertEqual(s.laterGapMinutes, v, "[\(name)] repeat_minutes") }
            if let v = exp["ring_seconds"]?.intValue { XCTAssertEqual(s.ringSeconds, v, "[\(name)] ring_seconds") }
        }
    }

    // MARK: - timer_state

    func testTimerStateContract() throws {
        try run("timer_state") { name, c in
            let i = c["input"]?.objectValue ?? [:]
            let exp = c["expected"]?.objectValue ?? [:]
            let acc = i["accumulated_seconds"]?.intValue ?? 0
            let dur = i["duration_seconds"]?.intValue ?? 0
            switch c["op"]?.stringValue {
            case "remote_running":
                let started = int64(i["started_at"]) ?? 0
                let now = int64(i["now"]) ?? 0
                // Mac 的结束时刻 = 虚拟起点（started_at − accumulated）+ duration
                let endAt = started - Int64(acc) * 1000 + Int64(dur) * 1000
                XCTAssertEqual(endAt, int64(exp["end_at"]), "[\(name)] end_at")
                let r = TimerMath.remoteRunning(startedAtMs: started, accumulated: acc, duration: dur, nowMs: now)
                XCTAssertEqual(r, .running(elapsed: exp["elapsed_seconds"]?.intValue ?? -1), "[\(name)] elapsed")
            case "remote_paused":
                // Mac 镜像暂停时 accumulatedSeconds 直接取远端值，剩余 = planned − accumulated
                let slot = TimerSlot(taskId: "t", plannedSeconds: dur, accumulatedSeconds: acc, halfFired: false)
                XCTAssertEqual(Int64(slot.plannedSeconds - slot.accumulatedSeconds) * 1000, int64(exp["remain_ms"]), "[\(name)]")
            case "push_running":
                let seg = int64(i["segment_start"]) ?? 0
                XCTAssertEqual(TimerMath.virtualStartedAt(segmentStartMs: seg, accumulated: acc), int64(exp["started_at"]), "[\(name)] started_at")
                // 推送 running 时 accumulated 恒为 0（TimerEngine.currentTimerState 未写该键即默认 0）
                XCTAssertEqual(exp["accumulated_seconds"]?.intValue, 0, "[\(name)]")
            default:
                XCTFail("[\(name)] 不认识的 op")
            }
        }
    }

    // MARK: - subtask_timer（任务十二）

    private func subs(_ v: JSONValue?) -> [Subtask] {
        (v?.arrayValue ?? []).compactMap(\.objectValue).map {
            Subtask(id: $0["id"]?.stringValue ?? "", title: $0["title"]?.stringValue ?? "",
                    minutes: $0["minutes"]?.intValue ?? 1)
        }
    }

    func testSubtaskTimerContract() throws {
        try run("subtask_timer") { name, c in
            let i = c["input"]?.objectValue ?? [:]
            let exp = c["expected"]?.objectValue ?? [:]
            let op = c["op"]?.stringValue ?? ""
            let now = int64(i["now_ms"]) ?? 0
            let total = i["total_sec"]?.intValue ?? 0
            let isPaused = op.hasSuffix("paused")
            // 平台中立写法 → Mac 已用坐标
            let el: Int = isPaused
                ? total - Int((int64(i["remain_ms"]) ?? 0) / 1000)
                : (i["end_at"] == nil ? 0 : total - Int(((int64(i["end_at"]) ?? 0) - now) / 1000))
            var slot = TimerSlot(taskId: "t", plannedSeconds: total, accumulatedSeconds: el, halfFired: false)
            if let si = i["sub_index"]?.intValue ?? i["local_sub_index"]?.intValue, !op.hasPrefix("mirror") || i["local_sub_index"] != nil {
                slot.subIndex = si
                slot.subId = i["sub_id"]?.stringValue
                slot.subTitle = i["sub_title"]?.stringValue ?? ""
                slot.subCount = i["sub_count"]?.intValue ?? subs(i["snapshot"] ?? i["news"]).count
                slot.subFired = i["sub_fired"]?.boolValue ?? false
                slot.subEndElapsed = isPaused
                    ? el + Int((int64(i["sub_remain_ms"]) ?? 0) / 1000)
                    : el + Int(((int64(i["sub_end_at"]) ?? now) - now) / 1000)
            }
            if i["snapshot"] != nil { slot.subSnapshot = SubtaskTimer.snaps(subs(i["snapshot"])) }

            var pushed: [String: Any] = [:]
            switch op {
            case "begin": SubtaskTimer.begin(&slot, subs: subs(i["news"]))
            case "advance": SubtaskTimer.advance(&slot, subs: subs(i["news"]), elapsed: el)
            case "extend": SubtaskTimer.extend(&slot, addSec: i["add_sec"]?.intValue ?? 0)
            case "rebuild_running": _ = SubtaskTimer.rebuild(&slot, news: subs(i["news"]), elapsed: el, paused: false)
            case "rebuild_paused": _ = SubtaskTimer.rebuild(&slot, news: subs(i["news"]), elapsed: el, paused: true)
            case "push_running": pushed = SubtaskTimer.pushFields(slot, running: true, elapsed: el, nowMs: now)
            case "push_paused": pushed = SubtaskTimer.pushFields(slot, running: false, elapsed: el, nowMs: now)
            case "mirror_running", "mirror_paused":
                var st = RemoteTimerState(taskId: "t", phase: isPaused ? "paused" : "running", startedAt: 0,
                                          accumulated: 0, duration: total, updatedBy: "", updatedAt: 0)
                if let si = i["sub_index"]?.intValue {
                    st.subIndex = si
                    st.subId = i["sub_id"]?.stringValue
                    st.subTitle = i["sub_title"]?.stringValue
                    st.subCount = i["sub_count"]?.intValue ?? 0
                    st.subEndAt = int64(i["sub_end_at"]) ?? 0
                    st.subRemainMs = int64(i["sub_remain_ms"]) ?? 0
                }
                if isPaused { SubtaskTimer.mirrorPaused(&slot, remote: st, accumulated: el) }
                else { SubtaskTimer.mirrorRunning(&slot, remote: st, elapsed: el, nowMs: now) }
            default: XCTFail("[\(name)] 不认识的 op \(op)")
            }

            if op.hasPrefix("push") {
                func i64(_ a: Any?) -> Int64? { (a as? Int64) ?? (a as? Int).map(Int64.init) }
                for (k, v) in exp {
                    switch v {
                    case .string(let s): XCTAssertEqual(pushed[k] as? String, s, "[\(name)] \(k)")
                    default: XCTAssertEqual(i64(pushed[k]), int64(v), "[\(name)] \(k)")
                    }
                }
                return
            }
            // Mac 已用坐标 → 平台中立写法
            if let v = exp["sub_active"]?.boolValue { XCTAssertEqual(slot.subActive, v, "[\(name)] sub_active") }
            if let v = exp["sub_index"]?.intValue { XCTAssertEqual(slot.subIndex, v, "[\(name)] sub_index") }
            if let v = exp["sub_id"]?.stringValue { XCTAssertEqual(slot.subId, v, "[\(name)] sub_id") }
            if let v = exp["sub_count"]?.intValue { XCTAssertEqual(slot.subCount, v, "[\(name)] sub_count") }
            if let v = exp["total_sec"]?.intValue { XCTAssertEqual(slot.plannedSeconds, v, "[\(name)] total_sec") }
            if let v = int64(exp["end_at"]) {
                XCTAssertEqual(now + Int64(slot.plannedSeconds - el) * 1000, v, "[\(name)] end_at")
            }
            if let v = int64(exp["remain_ms"]) {
                XCTAssertEqual(Int64(slot.plannedSeconds - el) * 1000, v, "[\(name)] remain_ms")
            }
            if let v = int64(exp["sub_end_at"]) {
                XCTAssertEqual(slot.subEndElapsed.map { now + Int64($0 - el) * 1000 }, v, "[\(name)] sub_end_at")
            }
            if let v = int64(exp["sub_remain_ms"]) {
                XCTAssertEqual(slot.subEndElapsed.map { Int64(max(0, $0 - el)) * 1000 }, v, "[\(name)] sub_remain_ms")
            }
        }
    }

    // MARK: - chat_proposal（任务十三）

    func testChatProposalContract() throws {
        try run("chat_proposal") { name, c in
            switch c["op"]?.stringValue {
            case "route":
                XCTAssertEqual(ChatRouting.looksLikeTaskWork(c["input"]?.stringValue ?? ""),
                               c["expected"]?.boolValue, "[\(name)]")
            case "normalize":
                let i = c["input"]?.objectValue ?? [:]
                let refs = i["refs"]?.objectValue ?? [:]
                let existing = Set((i["existing"]?.arrayValue ?? []).compactMap(\.stringValue))
                let mapped = ChatProposal.mapRef(i["proposal"]?.objectValue ?? [:]) { refs[String($0)]?.stringValue }
                let out = ChatProposal.normalize(mapped) { existing.contains($0) }
                guard let exp = c["expected"]?.objectValue else {
                    XCTAssertNil(out, "[\(name)] 应判不合法"); return
                }
                guard let out else { XCTFail("[\(name)] 不该判不合法"); return }
                for (k, v) in exp { XCTAssertEqual(out[k], v, "[\(name)] \(k)") }
            default:
                XCTFail("[\(name)] 不认识的 op")
            }
        }
    }
}
