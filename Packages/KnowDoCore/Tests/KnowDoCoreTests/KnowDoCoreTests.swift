import XCTest
@testable import KnowDoCore

/// KnowDoCore 第一批单元测试：钉住四铁律合并、未知字段保全、时间互转、子任务写回范围、计时折算等现行口径。
/// （任务十的跨端共享样例做好后，会另加一组从 contracts/ 读取的测试。）
final class KnowDoCoreTests: XCTestCase {

    private func task(_ id: String, _ updated: Int64, title: String = "t", deleted: Bool = false) -> TaskItem {
        var t = TaskItem()
        t.id = id; t.title = title; t.updatedAtMs = updated; t.deleted = deleted
        return t
    }

    // MARK: 四铁律之三：合并

    func testMergeNewerWins() {
        let merged = TaskMerge.merge(local: [task("a", 200, title: "local")],
                                     remote: [task("a", 100, title: "remote")])
        XCTAssertEqual(merged.map(\.title), ["local"])
    }

    /// 平局取本地（对齐安卓 SbSync.mergeTasks 的 >=，2026-12-10 用户定案）
    func testMergeTieTakesLocal() {
        let merged = TaskMerge.merge(local: [task("a", 100, title: "local")],
                                     remote: [task("a", 100, title: "remote")])
        XCTAssertEqual(merged.map(\.title), ["local"])
    }

    func testTombstoneDoesNotResurrect() {
        let merged = TaskMerge.merge(local: [task("a", 100, title: "old alive")],
                                     remote: [task("a", 200, deleted: true)])
        XCTAssertEqual(merged.count, 1)
        XCTAssertTrue(merged[0].deleted)
    }

    func testMergeOrderRemoteFirstThenLocalOnly() {
        let merged = TaskMerge.merge(local: [task("x", 1), task("b", 1)],
                                     remote: [task("b", 1), task("a", 1)])
        XCTAssertEqual(merged.map(\.id), ["b", "a", "x"])
    }

    // MARK: 未知字段保全

    func testUnknownFieldsRoundTrip() throws {
        let json = #"{"id":"k1","title":"写家书","durationMinutes":25,"futureField":{"a":[1,2,null]},"weird":"keep me"}"#
        let item = try JSONDecoder().decode(TaskItem.self, from: Data(json.utf8))
        XCTAssertEqual(item.title, "写家书")
        XCTAssertEqual(item.durationMinutes, 25)
        let back = item.jsonObject
        XCTAssertEqual(back["weird"], .string("keep me"))
        XCTAssertEqual(back["futureField"], .object(["a": .array([.number(1), .number(2), .null])]))
    }

    // MARK: 时间列互转（安卓 SbMapper 口径）

    func testDateRoundTrip() {
        let ts = SbTime.dateToTs("2026-12-07")
        XCTAssertNotNil(ts)
        XCTAssertEqual(SbTime.tsToDate(ts), "2026-12-07")
        XCTAssertNil(SbTime.dateToTs(""))
        XCTAssertNil(SbTime.tsToDate(nil))
    }

    func testNextStartRoundTrip() {
        let ts = SbTime.nextStartToTs("2026-12-07T09:30")
        XCTAssertEqual(SbTime.tsToNextStart(ts), "2026-12-07T09:30")
    }

    func testParseIsoMsHandlesMicroseconds() {
        // PostgREST 的 timestamptz：小数位 6 位
        XCTAssertEqual(SbTime.parseIsoMs("2026-10-24T05:00:00.123456+00:00"), 1_792_818_000_123)
        XCTAssertEqual(SbTime.parseIsoMs("garbage"), 0)
    }

    // MARK: 子任务

    func testSubtaskTotalAndDurationLock() {
        var t = TaskItem()
        t.setSubtasks([Subtask(id: "s1", title: "a", minutes: 10), Subtask(id: "s2", title: "b", minutes: 0)])
        // 安卓口径：逐个 max(1, minutes) 求和；有子任务时总时长＝之和
        XCTAssertEqual(t.subtasksTotalMinutes, 11)
        XCTAssertEqual(t.durationMinutes, 11)
    }

    func testSetSubtasksKeepsUnknownSubfields() {
        var t = TaskItem()
        t.extras["subtasks"] = .array([.object(["id": .string("s1"), "title": .string("old"),
                                                "minutes": .number(5), "extra": .string("keep")])])
        t.setSubtasks([Subtask(id: "s1", title: "new", minutes: 7)])
        guard case .array(let arr)? = t.extras["subtasks"], case .object(let o) = arr[0] else {
            return XCTFail("subtasks 结构不对")
        }
        XCTAssertEqual(o["title"], .string("new"))
        XCTAssertEqual(o["extra"], .string("keep"))
    }

    func testSubtasksColumnOnlyWrittenWhenDirty() throws {
        var t = TaskItem()
        t.extras["subtasks"] = .array([.object(["id": .string("s1"), "title": .string("a"), "minutes": .number(5)])])
        func encoded(_ include: Bool) throws -> [String: JSONValue] {
            let row = SupabaseTaskRow(from: t, userId: "u", withExtraCols: true, includeSubtasks: include)
            let data = try JSONEncoder().encode(row)
            guard case .object(let o) = try JSONDecoder().decode(JSONValue.self, from: data) else { return [:] }
            return o
        }
        XCTAssertNil(try encoded(false)["subtasks"], "没编辑过子任务的任务不得带 subtasks 列")
        XCTAssertNotNil(try encoded(true)["subtasks"])
    }

    // MARK: 空档催促档位（安卓 IdleNag 口径）

    func testIdleNagEffectiveMaxRounds() {
        var s = IdleNagSettings()
        s.profile = "gentle"; XCTAssertEqual(s.effectiveMaxRounds, 0); XCTAssertTrue(s.suppressIdlePage)
        s.profile = "strict"; s.maxRounds = 2; XCTAssertNil(s.effectiveMaxRounds)
        s.profile = "custom"; s.maxRounds = -1; XCTAssertNil(s.effectiveMaxRounds)
        s.maxRounds = 0; XCTAssertEqual(s.effectiveMaxRounds, 0)
    }

    func testIdleNagApplyRemovesOldMisnamedKeys() {
        var o: [String: JSONValue] = ["second_gap_minutes": .number(3), "later_gap_minutes": .number(4),
                                      "unknown_future": .bool(true)]
        IdleNagSettings().apply(to: &o)
        XCTAssertNil(o["second_gap_minutes"])
        XCTAssertNil(o["later_gap_minutes"])
        XCTAssertEqual(o["unknown_future"], .bool(true))
        XCTAssertNotNil(o["first_repeat_minutes"])
    }

    // MARK: 计时折算

    func testPauseRemainingRoundsUp() {
        XCTAssertEqual(TimerMath.pauseRemainingSeconds(resumeAtMs: 10_500, now: 10_000), 1)
        XCTAssertNil(TimerMath.pauseRemainingSeconds(resumeAtMs: nil, now: 0))
        XCTAssertEqual(TimerMath.pauseRemainingSeconds(resumeAtMs: 1_000, now: 5_000), 0)
    }

    func testVirtualStartedAt() {
        XCTAssertEqual(TimerMath.virtualStartedAt(segmentStartMs: 100_000, accumulated: 30), 70_000)
    }

    func testRemoteRunningClampAndStale() {
        // 已跑 100 秒、计划 300 秒
        XCTAssertEqual(TimerMath.remoteRunning(startedAtMs: 0, accumulated: 0, duration: 300, nowMs: 100_000),
                       .running(elapsed: 100))
        // 过了结束点 500 秒：仍钳到 duration
        XCTAssertEqual(TimerMath.remoteRunning(startedAtMs: 0, accumulated: 0, duration: 300, nowMs: 800_000),
                       .running(elapsed: 300))
        // 过了结束点超过 600 秒：落成到时的暂停
        XCTAssertEqual(TimerMath.remoteRunning(startedAtMs: 0, accumulated: 0, duration: 300, nowMs: 901_000),
                       .pausedAtEnd)
    }
}
