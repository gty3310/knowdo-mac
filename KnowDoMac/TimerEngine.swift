import Foundation

/// 计时引擎：全局最多一个计时中 + 一个暂停槽（与安卓 TimerState 语义一致）。
/// 每秒 tick 一次：刷新剩余/已用、查过半、查结束、扫 nextStartAt 开始提醒。
/// 槽位持久化到 UserDefaults：App 退出/崩溃后，计时中的任务恢复为「暂停」态，不丢进度。
@MainActor
final class TimerEngine: ObservableObject {
    static let shared = TimerEngine()

    @Published private(set) var running: TimerSlot? = nil
    @Published private(set) var paused: TimerSlot? = nil
    @Published private(set) var remainingSeconds: Int = 0
    @Published private(set) var elapsedSeconds: Int = 0
    /// 子任务模式下当前子任务剩余秒数（不在子任务模式为 nil）；悬浮窗/列表/菜单栏显示用。
    @Published private(set) var subRemainingSeconds: Int? = nil

    private var segmentStart: Date? = nil
    private var ticker: Timer? = nil
    private var remindedStarts: Set<String> = []
    private let slotsKey = "timerSlots.v1"
    private var silentNextNudgeMs: Int64 = 0
    private var nudgePosted = false
    /// 计时归属另一台设备（安卓 SbTimerSync K_REMOTE_OWNED）：镜像端不重建子任务队列，由拥有端处理后推过来。
    /// 本机任何本地动作（persist(notify: true) 即推送）都会把归属拿回来。
    private var remoteOwned = false
    private var tasksObserver: NSObjectProtocol? = nil

    var currentSlot: TimerSlot? { running ?? paused }
    var currentTask: TaskItem? {
        currentSlot.flatMap { SyncManager.shared.task(id: $0.taskId) }
    }
    /// 当前第一要务：计时中 ＞ 刚暂停 ＞ 列表第一未完成（与安卓悬浮窗同口径）。
    var topTask: TaskItem? {
        if let t = currentTask { return t }
        return SyncManager.shared.tasks.first { !$0.deleted && !$0.isDoneToday() }
    }

    private init() {
        restoreSlots()
        refreshNumbers()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        tasksObserver = NotificationCenter.default.addObserver(
            forName: .knowdoTasksChanged, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in TimerEngine.shared.resyncSubtasks() }
        }
    }

    /// 子任务模式下的显示文字「i/n 子任务名」；不在子任务模式为 nil。
    var subLabel: String? {
        guard let s = currentSlot, s.subActive, let i = s.subIndex else { return nil }
        return "\(i + 1)/\(s.subCount ?? 0) \(s.subTitle ?? "")"
    }

    // MARK: - 基本动作

    func isRunning(_ taskId: String) -> Bool { running?.taskId == taskId }
    func isPaused(_ taskId: String) -> Bool { paused?.taskId == taskId }
    func slot(for taskId: String) -> TimerSlot? {
        if running?.taskId == taskId { return running }
        if paused?.taskId == taskId { return paused }
        return nil
    }

    func start(taskId: String) {
        guard let task = SyncManager.shared.task(id: taskId), !task.deleted else { return }
        if running?.taskId == taskId { return }
        if paused?.taskId == taskId { resumePaused(); return }
        // 正在跑别的任务：先把它压进暂停槽（更早的暂停槽计时状态让位丢弃，已计时段都在 SessionLog 里）
        if var r = running {
            r.accumulatedSeconds = liveElapsed(of: r)
            if r.subActive { r.subFired = false }
            SessionStore.shared.close()
            paused = r
            running = nil
            segmentStart = nil
        }
        var slot = TimerSlot(taskId: taskId,
                             plannedSeconds: max(1, task.durationMinutes) * 60,
                             accumulatedSeconds: 0,
                             halfFired: false)
        // 有子任务：直接从第一个子任务开始计时，总时长＝子任务之和（安卓 beginSubtasks；带子任务不按今日已用抵扣）
        let subs = task.subtasks
        if !subs.isEmpty { SubtaskTimer.begin(&slot, subs: subs) }
        running = slot
        segmentStart = Date()
        SessionStore.shared.open(taskId: taskId, title: task.title)
        refreshNumbers()
        persist()
    }

    func pause() {
        guard var r = running else { return }
        r.accumulatedSeconds = liveElapsed(of: r)
        if r.subActive { r.subFired = false }   // 安卓暂停槽不带 sub_fired：恢复后边界已到会再弹一次
        SessionStore.shared.close()
        paused = r
        running = nil
        segmentStart = nil
        refreshNumbers()
        persist()
    }

    func resumePaused() {
        guard let p = paused else { return }
        if var r = running {
            r.accumulatedSeconds = liveElapsed(of: r)
            if r.subActive { r.subFired = false }
            SessionStore.shared.close()
            paused = r
        } else {
            paused = nil
        }
        var q = p
        q.clearPauseMeta()
        running = q
        segmentStart = Date()
        let title = SyncManager.shared.task(id: p.taskId)?.title ?? ""
        SessionStore.shared.open(taskId: p.taskId, title: title)
        refreshNumbers()
        persist()
    }

    /// 带目的与时长的暂停（暂停卡确认后调用）：任务在跑就先暂停；已在暂停槽（过半页/换目的）则只改元数据。
    func pauseWithPurpose(taskId: String, minutes: Int, reason: String, emoji: String, silent: Bool) {
        if running?.taskId == taskId { pause() }
        guard var p = paused, p.taskId == taskId, minutes > 0 else { return }
        p.resumeAtMs = nowMs() + Int64(minutes) * 60_000
        p.pauseReason = reason
        p.pauseEmoji = emoji
        p.pauseSilent = silent
        p.resumeFired = false
        p.remote = false
        paused = p
        silentNextNudgeMs = 0
        refreshNumbers()
        persist()
    }

    /// 暂停中再歇一会儿：按新时长重设叫回，目的不变。
    func delayResume(minutes: Int) {
        guard var p = paused, minutes > 0 else { return }
        p.resumeAtMs = nowMs() + Int64(minutes) * 60_000
        p.resumeFired = false
        p.remote = false
        paused = p
        silentNextNudgeMs = 0
        persist()
    }

    /// 暂停剩余秒数（距叫回）；没设叫回时间返回 nil。
    func pauseRemainingSeconds(now: Int64 = nowMs()) -> Int? {
        TimerMath.pauseRemainingSeconds(resumeAtMs: paused?.resumeAtMs, now: now)
    }

    /// 行内 ▶/⏸ 与悬浮窗、菜单栏共用的开关。
    func toggle(taskId: String) {
        if running?.taskId == taskId {
            // 暂停必带时长与目的：统一弹暂停卡，不再有无限期暂停
            PauseCardController.shared.show(taskId: taskId)
        } else if paused?.taskId == taskId {
            resumePaused()
        } else {
            start(taskId: taskId)
        }
    }

    /// 重置某任务的计时（槽清掉；已计时段保留在 SessionLog）。
    func reset(taskId: String) {
        if running?.taskId == taskId {
            SessionStore.shared.close()
            running = nil
            segmentStart = nil
        } else if paused?.taskId == taskId {
            paused = nil
        } else {
            return
        }
        refreshNumbers()
        persist()
    }

    /// 完成某任务：清槽 + 写回 doneDates/status 经桥同步（markDone 语义与安卓一致）。
    func completeTask(taskId: String) {
        if running?.taskId == taskId {
            SessionStore.shared.close()
            running = nil
            segmentStart = nil
        } else if paused?.taskId == taskId {
            paused = nil
        }
        SyncManager.shared.mutate(id: taskId) { $0.markDone() }
        refreshNumbers()
        persist()
        IdleGuard.shared.fireSoon(after: 1.0)
    }

    func completeCurrent() {
        guard let slot = currentSlot else { return }
        completeTask(taskId: slot.taskId)
    }

    /// 加时：暂停槽（含到时停住的）加完直接继续跑，与安卓结束页行为一致。
    func extend(minutes: Int) {
        guard minutes > 0 else { return }
        if var r = running {
            SubtaskTimer.extend(&r, addSec: minutes * 60)   // 子任务模式下当前子任务边界一起顺延
            running = r
        } else if var p = paused {
            SubtaskTimer.extend(&p, addSec: minutes * 60)
            p.clearPauseMeta()
            paused = nil
            running = p
            segmentStart = Date()
            let title = SyncManager.shared.task(id: p.taskId)?.title ?? ""
            SessionStore.shared.open(taskId: p.taskId, title: title)
        } else {
            return
        }
        refreshNumbers()
        persist()
    }

    // MARK: - 逐个子任务计时（任务十二）

    /// 子任务检查页「下一个」/「跳过」：下一个子任务从现在起给完整时长（安卓 ACTION_SUB_ADVANCE）。
    func advanceSubtask() {
        guard var r = running, r.subActive,
              let task = SyncManager.shared.task(id: r.taskId) else { return }
        let subs = task.subtasks
        guard SubtaskTimer.advance(&r, subs: subs, elapsed: liveElapsed(of: r)) else { return }
        r.subSnapshot = SubtaskTimer.snaps(subs)
        running = r
        refreshNumbers()
        persist()
    }

    /// 任务列表变了：计时/暂停中任务的子任务列表与本轮快照不同就重建队列（安卓 TimerResync.check → handleSubResync）。
    /// 镜像端不重建（拥有端处理后推过来）；结束页已出（到时停住的暂停槽）只更新快照、不搅动。
    func resyncSubtasks() {
        if remoteOwned { return }
        let isRunning = running != nil
        guard var slot = running ?? paused,
              let task = SyncManager.shared.task(id: slot.taskId), !task.deleted else { return }
        let subs = task.subtasks
        guard SubtaskTimer.needsRebuild(slot, subs: subs) else { return }
        if !isRunning, slot.plannedSeconds > 0, slot.accumulatedSeconds >= slot.plannedSeconds {
            slot.subSnapshot = SubtaskTimer.snaps(subs)
            paused = slot
            persist(notify: false)
            return
        }
        let elapsed = isRunning ? liveElapsed(of: slot) : slot.accumulatedSeconds
        let outcome = SubtaskTimer.rebuild(&slot, news: subs, elapsed: elapsed, paused: !isRunning)
        if isRunning { running = slot } else { paused = slot }
        refreshNumbers()
        persist(notify: outcome != .unchanged)
        // .finishNow：plannedSeconds 已等于已用，下一 tick 由 checkEnd 走结束页
    }

    /// 子任务边界到点（安卓 tick 里的子任务分支）：计时不停，弹子任务检查页；最后一个子任务交给 checkEnd。
    /// 别的全屏页在显就等下一 tick（同 checkResumeCall）。
    private func checkSubBoundary() {
        guard var r = running, r.subActive, r.subFired != true,
              let end = r.subEndElapsed, let i = r.subIndex,
              liveElapsed(of: r) >= end else { return }
        let count = r.subCount ?? 0
        let isLast = i >= count - 1
        if !isLast, OverlayManager.shared.isShowing { return }
        r.subFired = true
        running = r
        persist(notify: false)
        guard !isLast, let task = SyncManager.shared.task(id: r.taskId) else { return }
        let subs = task.subtasks
        let minutes = subs.first(where: { $0.id == r.subId })?.minutes
            ?? (i < subs.count ? subs[i].minutes : max(1, r.plannedSeconds / 60))
        OverlayManager.shared.showSubCheck(task: task, index: i, count: count,
                                           subTitle: r.subTitle ?? "", subMinutes: max(1, minutes))
    }

    /// autoStart 入口：没在计时才开始；成功后把桥上的 autoStart 清掉写回。
    /// 有计时在跑则不动（autoStart 留在桥上，下一轮轮询再试，等于排队）。
    func tryAutoStart(taskId: String) {
        guard running == nil else { return }
        guard let t = SyncManager.shared.task(id: taskId),
              t.autoStart, !t.deleted, !t.isDoneToday() else { return }
        start(taskId: taskId)
        if running?.taskId == taskId {
            SyncManager.shared.mutate(id: taskId) { $0.autoStart = false }
        }
    }

    // MARK: - 每秒 tick

    private func tick() {
        refreshNumbers()
        checkSubBoundary()
        checkHalf()
        checkEnd()
        checkStartReminders()
        checkResumeCall()
    }

    /// 暂停到点叫回：普通模式弹全屏叫回页（一声提示＋60 秒无反馈起渐强闹铃）；
    /// 静音模式只发系统通知，无反馈每 5 分钟再发一次，直到用户处理。
    private func checkResumeCall() {
        guard var p = paused, let ra = p.resumeAtMs, ra > 0 else {
            clearNudgeIfNeeded()
            return
        }
        let now = nowMs()
        let silent = p.pauseSilent == true
        if p.resumeFired != true {
            guard now >= ra else { return }
            if !silent, OverlayManager.shared.isShowing { return }   // 别的全屏页在显，等它处理完
            p.resumeFired = true
            paused = p
            persist(notify: false)
            if silent {
                postSilentNudge(p)
                silentNextNudgeMs = now + 300_000
            } else if let task = SyncManager.shared.task(id: p.taskId) {
                OverlayManager.shared.showResumeCall(task: task, slot: p)
            }
        } else if silent {
            if silentNextNudgeMs == 0 {
                silentNextNudgeMs = now + 300_000      // 重启后接着循环
            } else if now >= silentNextNudgeMs {
                postSilentNudge(p)
                silentNextNudgeMs = now + 300_000
            }
        }
    }

    private func postSilentNudge(_ p: TimerSlot) {
        let title = SyncManager.shared.task(id: p.taskId)?.title ?? ""
        GuardNotifier.shared.post(
            id: "knowdo.resume",
            title: "\(p.pauseEmoji ?? "⏸") 暂停时间到了",
            body: "回来继续「\(title)」，或换下一个任务")
        nudgePosted = true
    }

    private func clearNudgeIfNeeded() {
        silentNextNudgeMs = 0
        if nudgePosted {
            GuardNotifier.shared.remove(id: "knowdo.resume")
            nudgePosted = false
        }
    }

    /// 点开静音通知后：把叫回页弹出来处理。
    func showResumeCallNow() {
        guard let p = paused, let task = SyncManager.shared.task(id: p.taskId) else { return }
        OverlayManager.shared.showResumeCall(task: task, slot: p)
    }

    private func liveElapsed(of slot: TimerSlot) -> Int {
        TimerMath.liveElapsed(accumulated: slot.accumulatedSeconds,
                              segmentStart: running?.taskId == slot.taskId ? segmentStart : nil,
                              now: Date())
    }

    private func refreshNumbers() {
        if let r = running {
            elapsedSeconds = liveElapsed(of: r)
            remainingSeconds = max(0, r.plannedSeconds - elapsedSeconds)
        } else if let p = paused {
            elapsedSeconds = p.accumulatedSeconds
            remainingSeconds = max(0, p.plannedSeconds - p.accumulatedSeconds)
        } else {
            elapsedSeconds = 0
            remainingSeconds = 0
        }
        subRemainingSeconds = currentSlot?.subRemaining(elapsed: elapsedSeconds)
    }

    private func checkHalf() {
        guard var r = running, !r.halfFired, !r.subActive, r.plannedSeconds > 0 else { return }  // 子任务模式不弹过半
        let elapsed = liveElapsed(of: r)
        guard elapsed * 2 >= r.plannedSeconds, elapsed < r.plannedSeconds else { return }
        // 过半：先落段转暂停，再弹全屏检查页（继续/完成/暂停三键，与安卓一致）
        r.halfFired = true
        r.accumulatedSeconds = elapsed
        SessionStore.shared.close()
        paused = r
        running = nil
        segmentStart = nil
        refreshNumbers()
        persist()
        if let task = SyncManager.shared.task(id: r.taskId), !OverlayManager.shared.isShowing {
            OverlayManager.shared.showHalfCheck(task: task)
        }
    }

    private func checkEnd() {
        guard var r = running, r.plannedSeconds > 0 else { return }
        let elapsed = liveElapsed(of: r)
        guard elapsed >= r.plannedSeconds else { return }
        // 到时：落段、停在暂停槽（剩余 0），弹 Time's up 全屏页等用户加时或确认完成
        r.accumulatedSeconds = r.plannedSeconds
        SessionStore.shared.close()
        paused = r
        running = nil
        segmentStart = nil
        refreshNumbers()
        persist()
        if let task = SyncManager.shared.task(id: r.taskId) {
            OverlayManager.shared.showTimeUp(task: task)
        }
    }

    /// 扫 nextStartAt 到点的任务，弹全屏开始提醒（跳过规则与安卓 StartReceiver 一致：
    /// 已删 / 今日已完成 / 正在计时这个任务，都不弹；已被改到未来则自然不再命中）。
    private func checkStartReminders() {
        let now = Date()
        for t in SyncManager.shared.tasks where !t.deleted && !t.isDoneToday() {
            guard let d = t.nextStartDate() else { continue }
            guard d <= now, d >= now.addingTimeInterval(-600) else { continue }
            let key = t.id + "|" + (t.nextStartAt ?? "")
            if remindedStarts.contains(key) { continue }
            if currentSlot?.taskId == t.id { continue }
            remindedStarts.insert(key)
            if !OverlayManager.shared.isShowing {
                OverlayManager.shared.showStartRemind(task: t)
            }
        }
    }

    // MARK: - 持久化（退出恢复）

    private struct Persisted: Codable {
        var running: TimerSlot?
        var paused: TimerSlot?
        var segmentStartMs: Int64
        var remoteOwned: Bool? = nil
    }

    /// notify=false：应用远端状态时不要再通知 TimerSync 推回云端（防回声）。
    func persist(notify: Bool = true) {
        if notify { remoteOwned = false }       // 本地动作要推送 → 归属回到本机
        let p = Persisted(
            running: running,
            paused: paused,
            segmentStartMs: segmentStart.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0,
            remoteOwned: remoteOwned)
        if let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: slotsKey)
        }
        if notify {
            NotificationCenter.default.post(name: .knowdoTimerStateChanged, object: nil)
        }
    }

    // MARK: - Supabase timer_state 钩子（状态口径对齐安卓 SbTimerSync）

    /// 当前计时状态快照，供 TimerSync 推送到 user_state.timer_state。
    /// running 时 accumulated 恒为 0，started_at 为「虚拟起点」（本段起点往前推已累计秒数），
    /// 接收端用 started_at + duration 即得结束时刻。
    func currentTimerState() -> [String: Any] {
        var o: [String: Any] = [
            "task_id": "", "task_title": "", "phase": "idle",
            "started_at": Int64(0), "accumulated_seconds": 0, "duration_seconds": 0,
        ]
        if let r = running {
            let seg = segmentStart.map { Int64($0.timeIntervalSince1970 * 1000) } ?? nowMs()
            o["task_id"] = r.taskId
            o["task_title"] = SyncManager.shared.task(id: r.taskId)?.title ?? ""
            o["phase"] = "running"
            o["started_at"] = TimerMath.virtualStartedAt(segmentStartMs: seg, accumulated: r.accumulatedSeconds)
            o["duration_seconds"] = r.plannedSeconds
            o.merge(SubtaskTimer.pushFields(r, running: true, elapsed: liveElapsed(of: r), nowMs: nowMs())) { _, n in n }
        } else if let p = paused {
            o["task_id"] = p.taskId
            o["task_title"] = SyncManager.shared.task(id: p.taskId)?.title ?? ""
            o["phase"] = "paused"
            o["accumulated_seconds"] = p.accumulatedSeconds
            o["duration_seconds"] = p.plannedSeconds
            // 暂停目的三件套（安卓 v1.11.0 口径，老端忽略未知字段）
            if let r = p.pauseReason { o["pause_reason"] = r }
            if let e = p.pauseEmoji, !e.isEmpty { o["pause_emoji"] = e }
            if p.pauseSilent == true { o["pause_silent"] = true }
            o.merge(SubtaskTimer.pushFields(p, running: false, elapsed: p.accumulatedSeconds, nowMs: nowMs())) { _, n in n }
        }
        o["updated_by"] = myDeviceId()
        o["updated_at"] = nowMs()
        return o
    }

    private let lastRemoteAppliedKey = "timerSync.lastRemoteApplied"

    /// 应用一份远端 timer_state（Realtime 推送或对账拉取都走这里）。返回 true 表示本机镜像确实变了。
    /// 防回声：updated_by 是本机，或 updated_at 不比「上次已应用的远端状态」更新，一律忽略。
    @discardableResult
    func applyRemoteTimerState(_ st: RemoteTimerState) -> Bool {
        if st.updatedBy == myDeviceId() { return false }
        let last = (UserDefaults.standard.object(forKey: lastRemoteAppliedKey) as? NSNumber)?.int64Value ?? 0
        if st.updatedAt <= last { return false }
        UserDefaults.standard.set(NSNumber(value: st.updatedAt), forKey: lastRemoteAppliedKey)

        let previousTaskId = currentSlot?.taskId
        var changed = false

        switch st.phase {
        case "running" where st.duration > 0:
            switch TimerMath.remoteRunning(startedAtMs: st.startedAt, accumulated: st.accumulated,
                                           duration: st.duration, nowMs: nowMs()) {
            case .pausedAtEnd:
                // 远端早就过了结束点（那台设备关了/没处理），别在这里突然响铃：落成「到时的暂停」
                changed = mirrorPaused(st, accumulated: st.duration)
            case .running(let el):
                let now = nowMs()
                var probe = TimerSlot(taskId: st.taskId, plannedSeconds: st.duration,
                                      accumulatedSeconds: el, halfFired: el * 2 >= st.duration)
                SubtaskTimer.mirrorRunning(&probe, remote: st, elapsed: el, nowMs: now)
                if let r = running, r.taskId == st.taskId, r.plannedSeconds == st.duration,
                   abs(liveElapsed(of: r) - el) < 2, sameSub(r, probe) {
                    break   // 已经是同一个倒计时（子任务序号与边界也一致，对齐安卓 same 判据）
                }
                if running != nil { SessionStore.shared.close() }
                if paused?.taskId == st.taskId { paused = nil }
                probe.subSnapshot = SyncManager.shared.task(id: st.taskId).map { SubtaskTimer.snaps($0.subtasks) }
                running = probe
                segmentStart = Date()
                changed = true
            }
        case "paused" where st.duration > 0:
            changed = mirrorPaused(st, accumulated: st.accumulated)
        default:    // idle
            if running != nil || paused != nil {
                if running != nil { SessionStore.shared.close() }
                running = nil
                paused = nil
                segmentStart = nil
                changed = true
            }
        }

        remoteOwned = st.phase == "running" || st.phase == "paused"
        if changed {
            refreshNumbers()
            persist(notify: false)
            // 另一端已处理过半/结束页（继续、加时、完成……）：本机还开着的全屏页跟着消停
            if OverlayManager.shared.isShowing, st.phase == "idle" || previousTaskId == st.taskId {
                OverlayManager.shared.dismiss()
            }
        }
        return changed
    }

    private func mirrorPaused(_ st: RemoteTimerState, accumulated: Int) -> Bool {
        var probe = TimerSlot(taskId: st.taskId, plannedSeconds: st.duration,
                              accumulatedSeconds: accumulated, halfFired: false)
        SubtaskTimer.mirrorPaused(&probe, remote: st, accumulated: accumulated)
        if running == nil, let p = paused, p.taskId == st.taskId,
           p.plannedSeconds == st.duration, abs(p.accumulatedSeconds - accumulated) < 2,
           p.pauseReason == st.pauseReason, (p.pauseSilent ?? false) == st.pauseSilent,
           sameSub(p, probe) {
            return false
        }
        if running != nil { SessionStore.shared.close() }
        running = nil
        segmentStart = nil
        var slot = TimerSlot(taskId: st.taskId, plannedSeconds: st.duration,
                             accumulatedSeconds: accumulated, halfFired: accumulated * 2 >= st.duration)
        slot.pauseReason = st.pauseReason
        slot.pauseEmoji = st.pauseEmoji
        slot.pauseSilent = st.pauseSilent ? true : nil
        slot.remote = true      // 叫回由发起暂停的那台设备负责，本机只显示
        if probe.subActive {
            slot.subIndex = probe.subIndex; slot.subId = probe.subId; slot.subTitle = probe.subTitle
            slot.subCount = probe.subCount; slot.subEndElapsed = probe.subEndElapsed; slot.subFired = false
            slot.halfFired = true
        }
        slot.subSnapshot = SyncManager.shared.task(id: st.taskId).map { SubtaskTimer.snaps($0.subtasks) }
        paused = slot
        return true
    }

    /// 子任务态是否「同一个」：都不在子任务模式，或序号相同且边界相差不到 2 秒（安卓 same 判据）。
    private func sameSub(_ a: TimerSlot, _ b: TimerSlot) -> Bool {
        if !a.subActive && !b.subActive { return true }
        guard a.subActive, b.subActive, a.subIndex == b.subIndex,
              let x = a.subEndElapsed, let y = b.subEndElapsed else { return false }
        return abs(x - y) < 2
    }

    /// App 正常退出时调用（AppDelegate.applicationWillTerminate）：
    /// 把计时中的任务落成暂停态，并关闭当前计时段。
    func prepareForTermination() {
        if var r = running {
            r.accumulatedSeconds = liveElapsed(of: r)
            if r.subActive { r.subFired = false }
            SessionStore.shared.close()
            if paused == nil { paused = r }
            running = nil
            segmentStart = nil
        }
        persist()
    }

    private func restoreSlots() {
        guard let data = UserDefaults.standard.data(forKey: slotsKey),
              let p = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        paused = p.paused
        remoteOwned = p.remoteOwned ?? false
        if var q = paused, q.pauseSilent != true, q.resumeAtMs != nil {
            q.resumeFired = false       // 重启前没处理完的叫回页，到点（或已过点）再弹一次
            paused = q
        }
        if var r = p.running {
            // 退出期间不计时：流逝时间计入 accumulated（封顶到计划时长），恢复为暂停
            if p.segmentStartMs > 0 {
                let el = Int((nowMs() - p.segmentStartMs) / 1000)
                r.accumulatedSeconds = min(r.plannedSeconds, r.accumulatedSeconds + max(0, el))
            }
            if r.subActive { r.subFired = false }
            if paused == nil { paused = r }
            running = nil
        }
        // 崩溃残留的未关闭计时段：按该任务计划时长封顶补关，避免把关机时长算成实际投入
        if let openId = SessionStore.shared.openTaskId {
            let start = SessionStore.shared.openStartMs
            let planned = (paused?.taskId == openId ? paused?.plannedSeconds : nil)
                ?? (SyncManager.shared.task(id: openId)?.durationMinutes ?? 0) * 60
            let capEnd = planned > 0 ? start + Int64(planned) * 1000 : start
            SessionStore.shared.close(atMs: min(nowMs(), capEnd))
        }
    }
}
