import Foundation

/// 聊天机器人 v1（任务十三）：只当 Supabase 两个 Edge Function 的客户端，不碰云端、记录只存本机。
/// - 通道 1：这句像要动任务（looksLikeTaskWork）且任务 Agent 没被记为不可用 → task-agent（非流式，70 秒）；
///   出提案就落一张卡，点「应用」才写，写入一律走 SyncManager 的既有路径（四铁律照常）。
/// - 通道 2：普通聊天 → chat-proxy（SSE 流式）。任务 Agent 失败/判不是任务/本地校验不过都退回这里。
/// 口径原版：安卓 ChatPanel.agentReply / streamCloud / applyProposal，纯逻辑在 KnowDoCore/ChatCore.swift。
@MainActor
final class ChatService: ObservableObject {
    static let shared = ChatService()

    @Published private(set) var messages: [ChatMessage] = []
    @Published private(set) var busy = false
    /// 流式中的助手正文（nil＝没在流）。
    @Published private(set) var liveText: String? = nil
    /// 「正在整理成任务卡…」
    @Published private(set) var statusLine: String? = nil
    @Published private(set) var modelName: String = ""
    /// 一行出错提示（不进聊天记录，下次发送时清掉）。
    @Published private(set) var notice: String? = nil

    private var agentDownUntilMs: Int64 = 0
    private let keepCount = 200
    private let agentTaskMax = 40
    private let agentHistoryMax = 10
    private let chatHistoryMax = 40

    private init() { load() }

    // MARK: - 本机记录（Application Support/KnowDoMac/chat.json）

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KnowDoMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("chat.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([ChatMessage].self, from: data) else { return }
        messages = list
    }

    private func save() {
        if messages.count > keepCount { messages.removeFirst(messages.count - keepCount) }
        if let data = try? JSONEncoder().encode(messages) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func append(_ m: ChatMessage) {
        messages.append(m)
        save()
    }

    // MARK: - 发送

    func send(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy, SupabaseAuth.shared.isLoggedIn else { return }
        notice = nil
        append(ChatMessage(role: "user", text: text, atMs: nowMs()))
        busy = true
        Task {
            if ChatRouting.looksLikeTaskWork(text), nowMs() >= agentDownUntilMs, await tryAgent() {
                // 已由任务 Agent 出卡或反问
            } else {
                await streamChat()
            }
            busy = false
        }
    }

    /// 历史里最近 n 条 user/assistant 文本（空的跳过）。
    private func history(_ n: Int) -> [JSONValue] {
        messages.filter { ($0.role == "user" || $0.role == "assistant")
            && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .suffix(n)
            .map { .object(["role": .string($0.role), "content": .string($0.text)]) }
    }

    // MARK: 通道 1：任务 Agent

    /// 返回 true 表示已经落了卡或反问；false 表示要退回普通聊天。
    private func tryAgent() async -> Bool {
        statusLine = "正在整理成任务卡…"
        defer { statusLine = nil }

        // 任务清单：当前计时/暂停的任务排第一，其余按主列表可见顺序；只给 ref 临时序号，绝不发真实 id
        let sync = SyncManager.shared
        let timer = TimerEngine.shared
        var order: [TaskItem] = []
        if let cur = timer.currentTask, !cur.deleted { order.append(cur) }
        for t in visibleSorted(sync.tasks.filter { !$0.deleted }) where !order.contains(where: { $0.id == t.id }) {
            order.append(t)
        }
        var ids: [String] = []
        var list: [JSONValue] = []
        for t in order.prefix(agentTaskMax) {
            ids.append(t.id)
            var o: [String: JSONValue] = [
                "ref": .number(Double(ids.count)),
                "title": .string(t.title),
                "done": .bool(t.isDoneToday()),
                "durationMinutes": .number(Double(t.durationMinutes)),
                "repeat": .string(t.repeatMode),
            ]
            if timer.isRunning(t.id) { o["running"] = .bool(true) }
            if let d = t.deadline { o["deadline"] = .string(d) }
            if let p = t.priority { o["priority"] = .string(p) }
            list.append(.object(o))
        }
        let req: JSONValue = .object([
            "messages": .array(history(agentHistoryMax)),
            "tasks": .array(list),
            "currentRef": .null,        // Mac v1 只有一条主线，没有「当前在聊的任务」
            "today": .string(todayString()),
            "now": .string(timeFormatter.string(from: Date())),
            "lang": .string("zh"),
        ])
        guard let body = try? req.jsonData(),
              let res = try? await SupabaseHTTP.shared.functionPost(
                path: "/functions/v1/task-agent", body: body, timeout: 70) else { return false }
        let (data, status) = res

        switch TaskAgentReply.parse(status: status, body: data) {
        case .fallback(_, let notDeployed):
            if notDeployed { agentDownUntilMs = nowMs() + 10 * 60_000 }
            return false
        case .notTask:
            return false
        case .clarify(let model, let reply):
            if !model.isEmpty { modelName = model }
            var m = ChatMessage(role: "assistant", text: reply.trimmingCharacters(in: .whitespacesAndNewlines), atMs: nowMs())
            m.model = model
            append(m)
            return true
        case .proposal(let model, let reply, let proposal):
            let mapped = ChatProposal.mapRef(proposal) { ref in ref >= 1 && ref <= ids.count ? ids[ref - 1] : nil }
            guard let norm = ChatProposal.normalize(mapped, exists: { id in
                sync.task(id: id).map { !$0.deleted } ?? false
            }) else { return false }
            if !model.isEmpty { modelName = model }
            let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            var m = ChatMessage(role: "assistant", text: text.isEmpty ? "我的建议在这张卡里：" : text, atMs: nowMs())
            m.model = model
            m.proposal = norm
            m.propState = .pending
            append(m)
            return true
        }
    }

    // MARK: 通道 2：普通聊天（SSE）

    private func systemPrompt() -> String {
        var s = "你是知行 KnowDo 的助手，帮用户把事情想清楚、做下去。回答简短、具体、说人话。今天是 \(todayString())。"
        if let t = TimerEngine.shared.currentTask {
            s += "用户当前在做的任务是「\(t.title)」。"
        }
        s += "这里不能直接改任务；用户要建、改、删任务时，请他直接说「新建…」「把…改成…」「删掉…」。"
        return s
    }

    private func streamChat() async {
        var msgs: [JSONValue] = [.object(["role": .string("system"), "content": .string(systemPrompt())])]
        msgs += history(chatHistoryMax)
        guard let body = try? JSONValue.object(["messages": .array(msgs)]).jsonData() else { return }
        liveText = ""
        defer { liveText = nil }
        do {
            let (bytes, resp) = try await SupabaseHTTP.shared.functionStream(path: "/functions/v1/chat-proxy", body: body)
            let ctype = resp.value(forHTTPHeaderField: "Content-Type") ?? ""
            guard ctype.contains("text/event-stream") else {
                // 代理回 JSON＝失败（全败/未配置/参数错）：只取 friendly 给用户
                var raw = Data()
                for try await b in bytes { raw.append(b) }
                let friendly = (try? JSONValue.parse(raw))?.objectValue?["friendly"]?.stringValue
                notice = friendly ?? (resp.statusCode == 500 ? "聊天服务还没配置好，请联系开发者" : "AI 那边没应答，过一会儿再试")
                return
            }
            var parser = SSEParser()
            lines: for try await line in bytes.lines {
                switch parser.feed(line) {
                case .model(let m)?: modelName = m
                case .delta?: liveText = parser.text
                case .done?: break lines
                case nil: break
                }
            }
            guard !parser.text.isEmpty else {
                notice = "AI 那边没应答，过一会儿再试"
                return
            }
            var m = ChatMessage(role: "assistant", text: parser.text, atMs: nowMs())
            m.model = parser.model
            append(m)
        } catch {
            notice = "网络出错了，过一会儿再试"
        }
    }

    // MARK: - 提案卡

    /// update/delete 的目标任务（已删或不存在返回 nil）。
    func target(of m: ChatMessage) -> TaskItem? {
        guard let id = m.proposal?["taskId"]?.stringValue,
              let t = SyncManager.shared.task(id: id), !t.deleted else { return nil }
        return t
    }

    func dismissProposal(_ id: String) {
        guard let i = messages.firstIndex(where: { $0.id == id }), messages[i].propState == .pending else { return }
        messages[i].propState = .dismissed
        save()
    }

    /// 点「应用」才写。所有写入走 SyncManager.upsert / mutate（四铁律照常生效）。
    func applyProposal(_ id: String) {
        guard let i = messages.firstIndex(where: { $0.id == id }),
              messages[i].propState == .pending, let p = messages[i].proposal else { return }
        let sync = SyncManager.shared
        var m = messages[i]
        switch p["action"]?.stringValue {
        case "create":
            guard let t = createTask(from: p) else { notice = "这条建议没写标题，没建"; return }
            m.createdIds = [t.id]
        case "create_batch":
            let made = (p["tasks"]?.arrayValue ?? []).compactMap { $0.objectValue }.compactMap { createTask(from: $0) }
            guard !made.isEmpty else { notice = "一件都没建成"; return }
            m.createdIds = made.map(\.id)
        case "update":
            guard let t = target(of: m) else { notice = "这个任务已经不在了"; return }
            m.undoTaskId = t.id
            m.undoOld = ChatProposal.snapshotFields(of: t)
            if !(p["subtasks"]?.arrayValue ?? []).isEmpty { SubtaskDirty.mark(t.id) }
            sync.mutate(id: t.id) { _ = ChatProposal.applyFields(to: &$0, p, creating: false) }
            m.undoUpdatedAtMs = sync.task(id: t.id)?.updatedAtMs
        case "delete":
            guard let t = target(of: m) else { notice = "这个任务已经不在了"; return }
            sync.mutate(id: t.id) { $0.deleted = true }     // 软删（墓碑），与列表删除同口径；不可撤销
        default:
            return
        }
        m.propState = .applied
        m.appliedAtMs = nowMs()
        messages[i] = m
        save()
    }

    private func createTask(from p: [String: JSONValue]) -> TaskItem? {
        let title = (p["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        var t = TaskItem.createNew(title: title)
        if ChatProposal.applyFields(to: &t, p, creating: true) { SubtaskDirty.mark(t.id) }
        SyncManager.shared.upsert(t)
        return t
    }

    /// 卡上是否显示「撤销」：应用后 30 分钟内；update 还要求任务之后没被别处改过；delete 永不可撤。
    func canUndo(_ m: ChatMessage, now: Int64 = nowMs()) -> Bool {
        guard m.propState == .applied, let at = m.appliedAtMs, now - at <= ChatProposal.undoWindowMs else { return false }
        switch m.proposal?["action"]?.stringValue {
        case "create", "create_batch":
            return !(m.createdIds ?? []).isEmpty
        case "update":
            guard let id = m.undoTaskId, let rec = m.undoUpdatedAtMs, m.undoOld != nil else { return false }
            return ChatProposal.canUndoUpdate(appliedAtMs: at, recordedUpdatedAtMs: rec,
                                              currentUpdatedAtMs: SyncManager.shared.task(id: id)?.updatedAtMs, nowMs: now)
        default:
            return false
        }
    }

    func undoProposal(_ id: String) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        let m = messages[i]
        let sync = SyncManager.shared
        switch m.proposal?["action"]?.stringValue {
        case "create", "create_batch":
            guard canUndo(m) else { notice = "已超过 30 分钟，没法撤销"; return }
            for tid in m.createdIds ?? [] where sync.task(id: tid).map({ !$0.deleted }) == true {
                sync.mutate(id: tid) { $0.deleted = true }     // 写墓碑（合法；墓碑不复活）
            }
        case "update":
            guard canUndo(m), let tid = m.undoTaskId, let old = m.undoOld else {
                notice = "这个任务之后又被改过，没法撤销"
                return
            }
            if let cur = sync.task(id: tid), cur.extras["subtasks"] != (old["subtasks"] == .null ? nil : old["subtasks"]) {
                SubtaskDirty.mark(tid)
            }
            sync.mutate(id: tid) { ChatProposal.restoreFields(old, to: &$0) }
        default:
            return
        }
        messages[i].propState = .undone
        save()
    }
}
