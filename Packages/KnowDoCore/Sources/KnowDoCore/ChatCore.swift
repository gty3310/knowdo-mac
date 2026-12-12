import Foundation

// MARK: - 聊天机器人 v1 的纯逻辑（任务十三）
//
// 口径原版：安卓 ChatPanel.looksLikeTaskWork / normalizeProposal / normalizeBatch / applyFieldsTo、
// ChatClient.readSse、TaskAgentClient；云端合同 gty3310/knowdo supabase/functions/task-agent/contract.ts。
// 这里不碰网络与界面，Linux CI 能测。

// MARK: 路由

public enum ChatRouting {
    /// 加时/减时说法（「给它加15分钟」「多给半小时」「减十分钟」），逐字照抄安卓 ADJUST_TIME。
    private static let adjustTime = try! NSRegularExpression(
        pattern: "(加|多给|延长|减|缩短)[^，。,.!?！？]{0,4}?([0-9]+|[一二两三四五六七八九十百半]+)\\s*个?\\s*(分钟|分|小时|钟头)")

    private static let zh = ["新建", "创建", "加上", "加一", "添加", "建个", "建一",
                             "删掉", "删除", "改成", "改到", "改名", "排程", "重排", "排一下", "排进"]
    private static let en = ["create", "add a", "add the", "delete", "rename", "reschedule", "schedule"]

    /// 这一句像不像在让 AI 动任务（安卓 looksLikeTaskWork，关键词表逐字照抄）。
    public static func looksLikeTaskWork(_ text: String) -> Bool {
        let t = text.lowercased()
        if zh.contains(where: { t.contains($0) }) { return true }
        let range = NSRange(t.startIndex..., in: t)
        if adjustTime.firstMatch(in: t, range: range) != nil { return true }
        return en.contains(where: { t.contains($0) })
    }
}

// MARK: SSE（chat-proxy）

public struct SSEParser {
    public enum Event: Equatable {
        case model(String)
        case delta(String)
        case done
    }

    public private(set) var model: String? = nil
    public private(set) var text = ""
    public private(set) var sawDone = false

    public init() {}

    /// 喂一行（不含换行）。`data:` 行里：`[DONE]` 收尾；`{"knowdo_meta":{"model":…}}` 是模型名（只报第一次）；
    /// `choices[0].delta.content` 是增量；坏 chunk 跳过（安卓 readSse 同款）。
    public mutating func feed(_ rawLine: String) -> Event? {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        guard line.hasPrefix("data:") else { return nil }
        let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" { sawDone = true; return .done }
        guard let j = try? JSONValue.parse(Data(data.utf8)).objectValue else { return nil }
        if let meta = j["knowdo_meta"]?.objectValue {
            if let m = meta["model"]?.stringValue, !m.isEmpty, model == nil {
                model = m
                return .model(m)
            }
            return nil
        }
        guard let first = j["choices"]?.arrayValue?.first?.objectValue,
              let piece = first["delta"]?.objectValue?["content"]?.stringValue, !piece.isEmpty else { return nil }
        text += piece
        return .delta(piece)
    }
}

// MARK: 任务 Agent 回包（task-agent）

public enum TaskAgentReply: Equatable {
    /// 通道不可用或 fail-closed：退回普通聊天。notDeployed＝404，10 分钟内别再试。
    case fallback(why: String, notDeployed: Bool)
    /// action=none（或没给提案）：改走普通聊天。
    case notTask(model: String)
    /// action=ask_clarify：只显示 reply，不出卡、不退回。
    case clarify(model: String, reply: String)
    /// 出了提案（proposal 带 ref，调用方映射成 taskId 再本地校验）。
    case proposal(model: String, reply: String, proposal: [String: JSONValue])

    /// 安卓 TaskAgentClient.propose 的回包判定。
    public static func parse(status: Int, body: Data) -> TaskAgentReply {
        if status == 404 { return .fallback(why: "not_deployed", notDeployed: true) }
        guard let res = try? JSONValue.parse(body).objectValue else {
            return .fallback(why: "http_\(status)", notDeployed: false)
        }
        if res["ok"]?.boolValue != true {
            return .fallback(why: res["reason"]?.stringValue ?? "http_\(status)", notDeployed: false)
        }
        let model = res["model"]?.stringValue ?? ""
        let action = res["action"]?.stringValue ?? "none"
        let reply = res["reply"]?.stringValue ?? ""
        let proposal = res["proposal"]?.objectValue
        if action == "ask_clarify", !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .clarify(model: model, reply: reply)
        }
        if action == "none" || proposal == nil { return .notTask(model: model) }
        return .proposal(model: model, reply: reply, proposal: proposal!)
    }
}

// MARK: 提案规范化

public enum ChatProposal {
    public static let batchMax = 30
    public static let priorities: Set<String> = ["must", "important", "secondary", "leisure"]

    /// ref → taskId 映射（安卓 onProposal：映射不上就不带 taskId，交给规范化判不合法）。
    public static func mapRef(_ p: [String: JSONValue], idOf: (Int) -> String?) -> [String: JSONValue] {
        var p = p
        if let r = p["ref"] {
            p["ref"] = nil
            if let ref = r.intValue, let id = idOf(ref) { p["taskId"] = .string(id) }
        }
        return p
    }

    /// 安卓 normalizeProposal（task 类）：不合法返回 nil（调用方退回普通聊天）。
    /// - currentTaskId：update/delete 没给目标时用的当前上下文任务（Mac 聊天窗口目前不传）。
    /// - exists：目标任务是否还在（未删）。
    public static func normalize(_ p: [String: JSONValue], currentTaskId: String? = nil,
                                 exists: (String) -> Bool) -> [String: JSONValue]? {
        if p["action"]?.stringValue == "create_batch" { return normalizeBatch(p) }
        var p = p
        var action = p["action"]?.stringValue ?? "update"
        if action != "create" && action != "delete" { action = "update" }
        p["action"] = .string(action)
        if action != "create" {
            if (p["taskId"]?.stringValue ?? "").isEmpty, let cur = currentTaskId { p["taskId"] = .string(cur) }
            guard let tid = p["taskId"]?.stringValue, !tid.isEmpty, exists(tid) else { return nil }
        }
        if action == "create", (p["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            return nil
        }
        return p
    }

    /// 安卓 normalizeBatch：逐件过，标题空的或超过 BATCH_MAX 的进 skipped；priority 非法删字段、
    /// 缺 durationMinutes（且无子任务）、weekly 缺合法星期几，记进该件 _defaults。一件都建不了返回 nil。
    public static func normalizeBatch(_ p: [String: JSONValue]) -> [String: JSONValue]? {
        guard let arr = p["tasks"]?.arrayValue else { return nil }
        var out: [JSONValue] = []
        var skipped: [JSONValue] = []
        for (i, v) in arr.enumerated() {
            let o = v.objectValue
            let title = (o?["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
            guard let o, !title.isEmpty, out.count < batchMax else {
                skipped.append(.object(["index": .number(Double(i + 1)), "title": .string(title),
                                        "reason": .string(title.isEmpty ? "no_title" : "overflow")]))
                continue
            }
            var t: [String: JSONValue] = ["title": .string(title)]
            var defs: [JSONValue] = []
            let pr = (o["priority"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
            if priorities.contains(pr) { t["priority"] = .string(pr) } else { defs.append(.string("priority")) }
            let subs = o["subtasks"]?.arrayValue ?? []
            if !subs.isEmpty { t["subtasks"] = .array(subs) }
            if let d = o["durationMinutes"], d != .null {
                t["durationMinutes"] = .number(Double(max(1, d.intValue ?? 30)))
            } else if subs.isEmpty {
                defs.append(.string("durationMinutes"))
            }
            if let d = o["deadline"]?.stringValue, !d.isEmpty { t["deadline"] = .string(d) }
            if let s = o["nextStartAt"]?.stringValue, !s.isEmpty { t["nextStartAt"] = .string(s) }
            switch o["repeat"]?.stringValue {
            case "daily":
                t["repeat"] = .string("daily")
            case "weekly":
                var days: [Int] = []
                for d in o["repeatWeekdays"]?.arrayValue ?? [] {
                    if let n = d.intValue, (1...7).contains(n), !days.contains(n) { days.append(n) }
                }
                if days.isEmpty { defs.append(.string("repeat")) }
                else { t["repeat"] = .string("weekly"); t["repeatWeekdays"] = .array(days.map { .number(Double($0)) }) }
            default: break
            }
            if o["assignee"]?.stringValue == "ai" { t["assignee"] = .string("ai") }
            if !defs.isEmpty { t["_defaults"] = .array(defs) }
            out.append(.object(t))
        }
        if out.isEmpty { return nil }
        var res: [String: JSONValue] = ["action": .string("create_batch"), "tasks": .array(out)]
        if !skipped.isEmpty { res["skipped"] = .array(skipped) }
        return res
    }

    // MARK: 字段落到任务

    /// Mac 不落、要去手机上设的项（卡上明示）。
    public static func phoneOnlyNotes(_ p: [String: JSONValue]) -> [String] {
        var notes: [String] = []
        if p["repeat"]?.stringValue == "weekly" { notes.append("每周重复请在手机上设") }
        if p["assignee"]?.stringValue == "ai" { notes.append("交给 AI 请在手机上设") }
        return notes
    }

    /// 安卓 applyFieldsTo 的 Mac 子集：title（仅 update）、priority（四档）、repeat 只认 daily（仅 create）、
    /// subtasks（给出即整体替换，总时长按和重算）、durationMinutes（有子任务时不单改）、nextStartAt
    /// （非重复任务截止跟到同一天）、deadline。weekly 与 assignee:ai 不落（见 phoneOnlyNotes）。
    /// newSubtaskId：新子任务的 id 生成器（测试可注入）。返回是否给出了子任务（调用方据此标脏）。
    @discardableResult
    public static func applyFields(to t: inout TaskItem, _ p: [String: JSONValue], creating: Bool,
                                   newSubtaskId: () -> String = { UUID().uuidString.lowercased() }) -> Bool {
        if !creating, let title = p["title"]?.stringValue?.trimmingCharacters(in: .whitespaces), !title.isEmpty {
            t.title = title
        }
        if let pr = p["priority"]?.stringValue?.trimmingCharacters(in: .whitespaces), priorities.contains(pr) {
            t.priority = pr
        }
        if creating, p["repeat"]?.stringValue == "daily" { t.repeatMode = "daily" }
        var gaveSubs = false
        let subs = (p["subtasks"]?.arrayValue ?? []).compactMap { v -> Subtask? in
            guard let o = v.objectValue,
                  let title = o["title"]?.stringValue?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { return nil }
            return Subtask(id: newSubtaskId(), title: title, minutes: max(1, o["minutes"]?.intValue ?? 5))
        }
        if !subs.isEmpty {
            t.setSubtasks(subs)        // 内含 syncDurationFromSubtasks：总时长＝子任务之和
            gaveSubs = true
        } else if (p["subtasks"]?.arrayValue ?? []).isEmpty, let d = p["durationMinutes"]?.intValue, t.subtasks.isEmpty {
            t.durationMinutes = max(1, d)   // 有子任务的任务时长由子任务决定，不单独改
        }
        let recurring = t.repeatMode != "none"
        if let s = p["nextStartAt"]?.stringValue, !s.isEmpty {
            t.nextStartAt = s
            if !recurring, s.count >= 10 {      // 选了开始时间，截止日期跟到同一天（每日任务除外）
                t.deadline = String(s.prefix(10))
                t.deadlineTime = nil
            }
        }
        if let dl = p["deadline"]?.stringValue, !recurring {
            if dl.isEmpty { t.deadline = nil; t.deadlineTime = nil } else { t.deadline = dl }
        }
        return gaveSubs
    }

    // MARK: 卡面文字

    static let priorityNames = ["must": "必做", "important": "重要", "secondary": "次要", "leisure": "休息娱乐"]

    /// 一件任务的字段行（新建/修改共用）：时长、截止、开始时间、优先级、子任务个数、每日重复。
    public static func fieldLines(_ p: [String: JSONValue]) -> [String] {
        var lines: [String] = []
        let subs = p["subtasks"]?.arrayValue ?? []
        if !subs.isEmpty {
            let total = subs.reduce(0) { $0 + max(1, $1.objectValue?["minutes"]?.intValue ?? 5) }
            lines.append("子任务 \(subs.count) 个（共 \(total) 分钟）")
        } else if let d = p["durationMinutes"]?.intValue {
            lines.append("时长 \(d) 分钟")
        }
        if let d = p["deadline"]?.stringValue, !d.isEmpty { lines.append("截止 \(d)") }
        if let s = p["nextStartAt"]?.stringValue, !s.isEmpty {
            lines.append("开始 \(s.replacingOccurrences(of: "T", with: " "))")
        }
        if let pr = p["priority"]?.stringValue, let n = priorityNames[pr] { lines.append("优先级 \(n)") }
        if p["repeat"]?.stringValue == "daily" { lines.append("每日重复") }
        return lines
    }

    // MARK: 撤销

    /// 撤销有效期：应用后 30 分钟。
    public static let undoWindowMs: Int64 = 30 * 60 * 1000

    /// update 能否撤销：还在有效期内，且该任务自应用后没被别处改过（updatedAtMs 仍等于应用时写下的值）。
    public static func canUndoUpdate(appliedAtMs: Int64, recordedUpdatedAtMs: Int64,
                                     currentUpdatedAtMs: Int64?, nowMs: Int64) -> Bool {
        guard nowMs - appliedAtMs <= undoWindowMs, let cur = currentUpdatedAtMs else { return false }
        return cur == recordedUpdatedAtMs
    }

    /// 撤销 update 时要存的旧值：提案会碰到的那几个字段（存 JSON，原样还原）。
    public static func snapshotFields(of t: TaskItem) -> [String: JSONValue] {
        func opt(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
        return [
            "title": .string(t.title),
            "durationMinutes": .number(Double(t.durationMinutes)),
            "deadline": opt(t.deadline),
            "deadlineTime": opt(t.deadlineTime),
            "nextStartAt": opt(t.nextStartAt),
            "priority": opt(t.priority),
            "subtasks": t.extras["subtasks"] ?? .null,
        ]
    }

    /// 把 snapshotFields 存下的旧值还原到任务上（不 touch，调用方走 mutate 时统一 touch）。
    public static func restoreFields(_ old: [String: JSONValue], to t: inout TaskItem) {
        if let v = old["title"]?.stringValue { t.title = v }
        if let v = old["durationMinutes"]?.intValue { t.durationMinutes = v }
        t.deadline = old["deadline"]?.stringValue
        t.deadlineTime = old["deadlineTime"]?.stringValue
        t.nextStartAt = old["nextStartAt"]?.stringValue
        t.priority = old["priority"]?.stringValue
        if let s = old["subtasks"], s != .null {
            t.extras["subtasks"] = s
        } else if t.extras["subtasks"] != nil {
            t.extras["subtasks"] = .array([])   // 原来没有子任务：写空数组，云端那列才会被清空
        }
    }
}

// MARK: 聊天记录（只存本机 chat.json，单条主线，与安卓 v1「永不上云」同口径）

public struct ChatMessage: Codable, Identifiable, Equatable {
    public enum PropState: String, Codable { case pending, applied, dismissed, undone }

    public var id: String = UUID().uuidString
    public var role: String                  // user / assistant
    public var text: String
    public var atMs: Int64 = 0
    public var model: String? = nil
    // ---- 提案卡（只有助手消息会带）----
    public var proposal: [String: JSONValue]? = nil   // 规范化后的提案（taskId 已映射）
    public var propState: PropState? = nil
    public var appliedAtMs: Int64? = nil
    public var createdIds: [String]? = nil            // create / create_batch 建出来的任务
    public var undoTaskId: String? = nil              // update 的目标
    public var undoOld: [String: JSONValue]? = nil    // update 前被改字段的旧值
    public var undoUpdatedAtMs: Int64? = nil          // update 应用后写下的 updatedAtMs

    public init(role: String, text: String, atMs: Int64 = 0) {
        self.role = role; self.text = text; self.atMs = atMs
    }
}
