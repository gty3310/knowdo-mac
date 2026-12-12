import Foundation

/// 一个计时槽：plannedSeconds 是本轮计划总秒数，
/// accumulatedSeconds 是本轮已关闭的段累计（正在跑的那段不含，靠 segmentStart 现算）。
public struct TimerSlot: Codable, Equatable {
    public var taskId: String
    public var plannedSeconds: Int
    public var accumulatedSeconds: Int
    public var halfFired: Bool
    // ---- 暂停槽元数据（任务四：暂停带目的与到点叫回；旧数据缺省为 nil）----
    public var resumeAtMs: Int64? = nil      // 到点叫回的时刻；nil＝没设（远端镜像暂停、过半/到时/重启遗留）
    public var pauseReason: String? = nil    // 目的显示名（与安卓同口径）
    public var pauseEmoji: String? = nil
    public var pauseSilent: Bool? = nil      // 静音：到点只发系统通知
    public var resumeFired: Bool? = nil      // 到点叫回已发出
    public var remote: Bool? = nil           // 暂停态由另一台设备镜像而来
    // ---- 逐个子任务计时（任务十二；全在「已用秒数」坐标里，见 SubtaskTimer.swift；旧数据缺省为 nil）----
    public var subIndex: Int? = nil          // 非 nil＝子任务模式
    public var subId: String? = nil
    public var subTitle: String? = nil
    public var subCount: Int? = nil
    public var subEndElapsed: Int? = nil     // 当前子任务在「已用秒数」到几秒时到点
    public var subFired: Bool? = nil         // 当前子任务边界已到、检查页已弹
    public var subSnapshot: [SubtaskSnap]? = nil   // 本轮队列按哪版子任务列表建的（安卓 sub_snap）

    public init(taskId: String, plannedSeconds: Int, accumulatedSeconds: Int, halfFired: Bool,
                resumeAtMs: Int64? = nil, pauseReason: String? = nil, pauseEmoji: String? = nil,
                pauseSilent: Bool? = nil, resumeFired: Bool? = nil, remote: Bool? = nil) {
        self.taskId = taskId; self.plannedSeconds = plannedSeconds
        self.accumulatedSeconds = accumulatedSeconds; self.halfFired = halfFired
        self.resumeAtMs = resumeAtMs; self.pauseReason = pauseReason; self.pauseEmoji = pauseEmoji
        self.pauseSilent = pauseSilent; self.resumeFired = resumeFired; self.remote = remote
    }

    public mutating func clearPauseMeta() {
        resumeAtMs = nil; pauseReason = nil; pauseEmoji = nil
        pauseSilent = nil; resumeFired = nil; remote = nil
    }
}

/// 远端 user_state.timer_state 的解析结果。
public struct RemoteTimerState {
    public var taskId: String
    public var phase: String          // running / paused / idle
    public var startedAt: Int64       // epoch 毫秒
    public var accumulated: Int       // 秒
    public var duration: Int          // 秒
    public var updatedBy: String
    public var updatedAt: Int64
    public var pauseReason: String? = nil
    public var pauseEmoji: String? = nil
    public var pauseSilent: Bool = false
    // 子任务态（老端没带 sub_index 则 subIndex = nil）
    public var subIndex: Int? = nil
    public var subId: String? = nil
    public var subTitle: String? = nil
    public var subCount: Int = 0
    public var subEndAt: Int64 = 0       // running：当前子任务结束时刻（epoch 毫秒）
    public var subRemainMs: Int64 = 0    // paused：当前子任务剩余毫秒

    public init(taskId: String, phase: String, startedAt: Int64, accumulated: Int, duration: Int,
                updatedBy: String, updatedAt: Int64, pauseReason: String? = nil,
                pauseEmoji: String? = nil, pauseSilent: Bool = false) {
        self.taskId = taskId; self.phase = phase; self.startedAt = startedAt
        self.accumulated = accumulated; self.duration = duration
        self.updatedBy = updatedBy; self.updatedAt = updatedAt
        self.pauseReason = pauseReason; self.pauseEmoji = pauseEmoji; self.pauseSilent = pauseSilent
    }
}

/// 纯计时计算（从 TimerEngine 抽出，不碰单例/通知/UI；口径与原实现逐字一致）。
public enum TimerMath {
    /// 暂停剩余秒数（距叫回）；没设叫回时间返回 nil。
    public static func pauseRemainingSeconds(resumeAtMs: Int64?, now: Int64) -> Int? {
        guard let ra = resumeAtMs, ra > 0 else { return nil }
        return max(0, Int((ra - now + 999) / 1000))
    }

    /// 槽位的实时已用秒数：已关闭段累计 + 正在跑的那段（segmentStart 为 nil 表示没在跑）。
    public static func liveElapsed(accumulated: Int, segmentStart: Date?, now: Date) -> Int {
        var e = accumulated
        if let start = segmentStart { e += max(0, Int(now.timeIntervalSince(start))) }
        return e
    }

    /// running 时推送的「虚拟起点」：本段起点往前推已累计秒数（接收端 started_at + duration 即结束时刻）。
    public static func virtualStartedAt(segmentStartMs: Int64, accumulated: Int) -> Int64 {
        segmentStartMs - Int64(accumulated) * 1000
    }

    /// 远端 running 状态折算到本机：
    /// 已过结束点超过 600 秒 → 落成「到时的暂停」（不突然响铃）；否则给出钳制后的已用秒数。
    public enum RemoteRunning: Equatable {
        case pausedAtEnd
        case running(elapsed: Int)
    }

    public static func remoteRunning(startedAtMs: Int64, accumulated: Int, duration: Int, nowMs: Int64) -> RemoteRunning {
        let nowSec = nowMs / 1000
        let elapsed = max(0, Int(nowSec - startedAtMs / 1000)) + accumulated
        if elapsed - duration > 600 { return .pausedAtEnd }
        return .running(elapsed: min(elapsed, duration))
    }
}
