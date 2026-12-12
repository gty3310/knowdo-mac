import Foundation

// MARK: - 逐个子任务计时（任务十二，口径原版：安卓 TimerState sub_* / TimerService 队列重建 / SbTimerSync）
//
// 坐标换算是这份文件的核心：安卓用「结束时刻」记账（sub_end、endAt），Mac 用「已用秒数」记账
// （accumulated + 本段）。Mac 的子任务状态一律放在已用秒数坐标里：
//   当前子任务剩余秒 ＝ max(0, subEndElapsed − 已用)
// 暂停/继续不用改子任务状态（暂停时已用＝accumulated，冻住），安卓的 endAt/totalSec 平移 Δ
// 在这里就是 plannedSeconds += Δ。

/// 本轮队列依据的子任务列表快照（对应安卓 sub_snap）。
public struct SubtaskSnap: Codable, Equatable {
    public var id: String
    public var title: String
    public var minutes: Int

    public init(id: String, title: String, minutes: Int) {
        self.id = id; self.title = title; self.minutes = minutes
    }
}

extension TimerSlot {
    /// subIndex 非 nil 即「子任务模式」（安卓 sub_active）。
    public var subActive: Bool { subIndex != nil }

    /// 当前子任务剩余秒数（不在子任务模式返回 nil）。
    public func subRemaining(elapsed: Int) -> Int? {
        guard subActive, let end = subEndElapsed else { return nil }
        return max(0, end - elapsed)
    }

    /// 清掉子任务运行态（不动快照；安卓 clearSubRunState / clearPausedSub）。
    public mutating func clearSub() {
        subIndex = nil; subId = nil; subTitle = nil; subCount = nil
        subEndElapsed = nil; subFired = nil
    }
}

public enum SubtaskTimer {
    static func mins(_ m: Int) -> Int { max(1, m) }

    /// 安卓 totalMinutesOf：逐个 max(1, m) 求和，整体再 max(1)。
    public static func totalMinutes(_ subs: [Subtask]) -> Int {
        max(1, subs.reduce(0) { $0 + mins($1.minutes) })
    }

    public static func snaps(_ subs: [Subtask]) -> [SubtaskSnap] {
        subs.map { SubtaskSnap(id: $0.id, title: $0.title, minutes: $0.minutes) }
    }

    /// 安卓 sumAfterMs（这里是秒）：index 之后全部子任务的时长合计。
    static func sumAfter(_ minutes: [Int], _ index: Int) -> Int {
        guard index + 1 < minutes.count else { return 0 }
        return minutes[(index + 1)...].reduce(0) { $0 + mins($1) * 60 }
    }

    /// 安卓 minutesOf：快照里某子任务的分钟数；不在快照里返回 -1（按未改处理）。
    static func minutesOf(_ snap: [SubtaskSnap], _ id: String) -> Int {
        guard let s = snap.first(where: { $0.id == id }) else { return -1 }
        return mins(s.minutes)
    }

    /// 安卓 TimerResync.sameList：顺序、id、名称、分钟都一致才算同一版队列。
    public static func sameList(_ a: [Subtask], _ b: [SubtaskSnap]?) -> Bool {
        let b = b ?? []
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) where x.id != y.id || x.title != y.title || x.minutes != y.minutes {
            return false
        }
        return true
    }

    /// 是否需要重建队列（安卓 TimerResync.check 第 1 项）：子任务模式与「有没有子任务」不一致，或列表与快照不同。
    public static func needsRebuild(_ slot: TimerSlot, subs: [Subtask]) -> Bool {
        !(slot.subActive == !subs.isEmpty && sameList(subs, slot.subSnapshot))
    }

    private static func setCurrent(_ slot: inout TimerSlot, index: Int, sub: Subtask, count: Int, endElapsed: Int) {
        slot.subIndex = index
        slot.subId = sub.id
        slot.subTitle = sub.title
        slot.subCount = count
        slot.subEndElapsed = endElapsed
        slot.subFired = false
    }

    /// 开始带子任务的任务（安卓 beginSubtasks）：第 0 个子任务从现在起给完整时长，
    /// 计划总时长＝子任务之和，子任务模式下不弹任务级过半（halfFired = true）。
    public static func begin(_ slot: inout TimerSlot, subs: [Subtask]) {
        guard let s0 = subs.first else { return }
        slot.plannedSeconds = totalMinutes(subs) * 60
        slot.halfFired = true
        setCurrent(&slot, index: 0, sub: s0, count: subs.count,
                   endElapsed: slot.accumulatedSeconds + mins(s0.minutes) * 60)
        slot.subSnapshot = snaps(subs)
    }

    /// 推进到下一个子任务（安卓 ACTION_SUB_ADVANCE → advanceSub）：从现在起给它完整时长；
    /// 任务计划总秒数不动（检查页停留吃掉总时长，最后一个子任务可能被任务结束点截短——安卓原样口径）。
    /// 已是最后一个则不推进，返回 false。
    @discardableResult
    public static func advance(_ slot: inout TimerSlot, subs: [Subtask], elapsed: Int) -> Bool {
        guard let i = slot.subIndex, i + 1 < subs.count else { return false }
        let next = subs[i + 1]
        setCurrent(&slot, index: i + 1, sub: next, count: subs.count,
                   endElapsed: elapsed + mins(next.minutes) * 60)
        return true
    }

    /// 加时（安卓 TimerState.extend）：总时长加上，子任务模式下当前子任务边界一起顺延。
    /// Mac 另把 subFired 复位，让顺延后的新边界还能再弹检查页（安卓这里不复位，见 HANDOFF 任务十二留言）。
    public static func extend(_ slot: inout TimerSlot, addSec: Int) {
        guard addSec > 0 else { return }
        slot.plannedSeconds += addSec
        if slot.subActive, let end = slot.subEndElapsed {
            slot.subEndElapsed = end + addSec
            slot.subFired = false
        }
    }

    public enum RebuildOutcome: Equatable {
        case unchanged
        case changed
        /// 子任务模式结束且要立刻走任务结束页（plannedSeconds 已设成当前已用）。
        case finishNow
    }

    /// 子任务列表被编辑后按最新列表重建队列（安卓 rebuildRunningQueue / rebuildPausedQueue 的已用坐标翻译）。
    /// - paused：暂停中（elapsed＝accumulated）。与运行中的差别照安卓：删光／删当前且无下一个时只清子任务态、
    ///   恢复后按任务级剩余走完（不 finishNow）；剩余队列重算后暂停槽剩余＝新队列剩余。
    /// - 调用方负责「结束页已出就不搅动」（安卓 endFired 守卫）与镜像端不重建（安卓 isRemoteOwned）。
    /// 无论结果如何，快照都更新为 news。
    public static func rebuild(_ slot: inout TimerSlot, news: [Subtask], elapsed: Int, paused: Bool) -> RebuildOutcome {
        defer { slot.subSnapshot = snaps(news) }
        let snap = slot.subSnapshot ?? []

        // ① 删光
        if news.isEmpty {
            guard slot.subActive else { return .unchanged }
            slot.clearSub()
            if paused { return .changed }
            slot.plannedSeconds = elapsed
            return .finishNow
        }
        // ② 接管：任务级计时（或暂停）中首次出现子任务 → 立即进第一个子任务，整表按子任务之和重排
        guard slot.subActive, let oldIndex = slot.subIndex else {
            let s0 = news[0]
            setCurrent(&slot, index: 0, sub: s0, count: news.count, endElapsed: elapsed + mins(s0.minutes) * 60)
            slot.plannedSeconds = elapsed + totalMinutes(news) * 60
            slot.halfFired = true
            return .changed
        }
        // ③ 边界已到、检查页在显：只同步计数（推进时读最新列表）。暂停态没有「已到待确认」，不走这里。
        if !paused, slot.subFired == true {
            if slot.subCount != news.count {
                slot.subCount = news.count
                return .changed
            }
            return .unchanged
        }

        let subEnd = slot.subEndElapsed ?? elapsed
        let snapMinutes = snap.map(\.minutes)
        let newsMinutes = news.map(\.minutes)
        let remainOld = max(0, subEnd - elapsed) + sumAfter(snapMinutes, oldIndex)
        let curId = slot.subId ?? ""
        var p = curId.isEmpty ? nil : news.firstIndex { $0.id == curId }
        if p == nil, curId.isEmpty, oldIndex < news.count {
            p = oldIndex        // 远端镜像暂停没带子任务 id：按序号对位（安卓同款兜底）
        }

        // ④ 当前子任务还在
        if let p = p {
            let cur = news[p]
            var curRemain = max(0, subEnd - elapsed)
            let oldMin = minutesOf(snap, cur.id)
            if oldMin > 0 && oldMin != cur.minutes {
                // 改了当前子任务时长：已用不变，剩余按「新时长 − 已用」重算（用完则立即到点）
                let used = max(0, oldMin * 60 - curRemain)
                curRemain = max(0, cur.minutes * 60 - used)
            }
            let newSubEnd = elapsed + curRemain
            let remainNew = curRemain + sumAfter(newsMinutes, p)
            let delta = remainNew - remainOld
            let same = p == oldIndex && newSubEnd == max(subEnd, elapsed) && delta == 0
                && cur.title == slot.subTitle && slot.subCount == news.count
            if same { return .unchanged }
            setCurrent(&slot, index: p, sub: cur, count: news.count, endElapsed: newSubEnd)
            slot.plannedSeconds = paused ? elapsed + remainNew : slot.plannedSeconds + delta
            return .changed
        }
        // ⑤ 当前子任务被删，顶上来的下一个给完整时长
        if oldIndex < news.count {
            let nxt = news[oldIndex]
            let full = mins(nxt.minutes) * 60
            let remainNew = full + sumAfter(newsMinutes, oldIndex)
            let delta = remainNew - remainOld
            setCurrent(&slot, index: oldIndex, sub: nxt, count: news.count, endElapsed: elapsed + full)
            slot.plannedSeconds = paused ? elapsed + remainNew : slot.plannedSeconds + delta
            return .changed
        }
        // ⑥ 当前子任务被删且没有下一个
        slot.clearSub()
        if paused { return .changed }
        slot.plannedSeconds = elapsed
        return .finishNow
    }

    // MARK: - 跨设备推送 / 镜像（安卓 SbTimerSync 的 sub_* 键）

    /// 推送时附加的 sub_* 键。running 用结束时刻 sub_end_at；paused 用 sub_remain_ms，另带 sub_id（安卓暂停态不读，多带无害）。
    public static func pushFields(_ slot: TimerSlot, running: Bool, elapsed: Int, nowMs: Int64) -> [String: Any] {
        guard slot.subActive, let i = slot.subIndex, let end = slot.subEndElapsed else { return [:] }
        var o: [String: Any] = [
            "sub_index": i,
            "sub_title": slot.subTitle ?? "",
            "sub_id": slot.subId ?? "",
            "sub_count": slot.subCount ?? 0,
        ]
        if running {
            o["sub_end_at"] = nowMs + Int64(end - elapsed) * 1000
        } else {
            o["sub_remain_ms"] = Int64(max(0, end - elapsed)) * 1000
        }
        return o
    }

    /// 远端 running 的子任务态落到本机槽（elapsed 是本机折算出的已用秒数）。
    /// 远端没带 sub_index → 清本机子任务态；sub_end_at 已过去 600 秒以上 → subFired（不补弹）。
    public static func mirrorRunning(_ slot: inout TimerSlot, remote st: RemoteTimerState, elapsed: Int, nowMs: Int64) {
        guard let i = st.subIndex, i >= 0 else { slot.clearSub(); return }
        slot.subIndex = i
        slot.subId = st.subId
        slot.subTitle = st.subTitle ?? ""
        slot.subCount = st.subCount
        slot.subEndElapsed = elapsed + Int(max(0, st.subEndAt - nowMs) / 1000)
        slot.subFired = nowMs - st.subEndAt > 600_000
        slot.halfFired = true
    }

    /// 远端 paused 的子任务态落到本机暂停槽（accumulated 是暂停槽已用秒数）。
    public static func mirrorPaused(_ slot: inout TimerSlot, remote st: RemoteTimerState, accumulated: Int) {
        guard let i = st.subIndex, i >= 0 else { slot.clearSub(); return }
        slot.subIndex = i
        slot.subId = (st.subId?.isEmpty == false) ? st.subId : nil
        slot.subTitle = st.subTitle ?? ""
        slot.subCount = st.subCount
        slot.subEndElapsed = accumulated + Int(max(0, st.subRemainMs) / 1000)
        slot.subFired = false
        slot.halfFired = true
    }
}
