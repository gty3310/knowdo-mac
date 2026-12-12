import SwiftUI

/// 「聊聊」窗口（任务十三）：消息列表（用户右、助手左，助手正文按 Markdown 渲染）＋底部输入框。
/// 回车发送、⇧回车换行；发送中按钮置灰。入口：菜单栏菜单、主窗口顶栏，快捷键 ⌘K。
struct ChatView: View {
    @ObservedObject private var chat = ChatService.shared
    @ObservedObject private var auth = SupabaseAuth.shared
    @ObservedObject private var sync = SyncManager.shared     // 任务变了，卡上的目标/撤销状态跟着重画
    @State private var input = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("聊聊").font(.system(size: 15, weight: .semibold))
                Spacer()
                if !chat.modelName.isEmpty {
                    Text("当前模型：\(chat.modelName)")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Divider()
            if auth.isLoggedIn {
                messageList
                if let n = chat.notice {
                    Text(n)
                        .font(.system(size: 11))
                        .foregroundColor(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                }
                Divider()
                inputBar
            } else {
                Spacer()
                Text("先登录").font(.system(size: 18, weight: .semibold))
                Text("在主窗口「设置 → 账号」里登录后就能聊。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
                Spacer()
            }
        }
        .frame(minWidth: 380, minHeight: 420)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(chat.messages) { m in
                        MessageRow(message: m).id(m.id)
                    }
                    if let live = chat.liveText {
                        Bubble(text: live.isEmpty ? "…" : live, isUser: false).id("live")
                    }
                    if let s = chat.statusLine {
                        Text(s)
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                            .id("status")
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(14)
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.messages.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: chat.liveText) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.statusLine) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextEditor(text: $input)
                .font(.system(size: 13))
                .frame(minHeight: 36, maxHeight: 90)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { return .ignored }   // ⇧回车：照常换行
                    sendInput()
                    return .handled
                }
            Button("发送") { sendInput() }
                .buttonStyle(.borderedProminent)
                .disabled(chat.busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(10)
    }

    private func sendInput() {
        guard !chat.busy else { return }
        let text = input
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        input = ""
        chat.send(text)
    }
}

// MARK: - 一条消息

private struct MessageRow: View {
    let message: ChatMessage

    var body: some View {
        VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 6) {
            Bubble(text: message.text, isUser: message.role == "user")
            if message.proposal != nil {
                ProposalCard(message: message)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
    }
}

private struct Bubble: View {
    let text: String
    let isUser: Bool

    var body: some View {
        Text(rendered)
            .font(.system(size: 13))
            .textSelection(.enabled)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10)
                .fill(isUser ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1)))
            .frame(maxWidth: 520, alignment: isUser ? .trailing : .leading)
    }

    /// 助手正文按 Markdown 渲染（行内语法＋保留换行），解析失败按原文显示。
    private var rendered: AttributedString {
        if isUser { return AttributedString(text) }
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: opts)) ?? AttributedString(text)
    }
}

// MARK: - 提案卡

private struct ProposalCard: View {
    let message: ChatMessage
    @ObservedObject private var chat = ChatService.shared

    private var p: [String: JSONValue] { message.proposal ?? [:] }
    private var action: String { p["action"]?.stringValue ?? "" }
    private var targetGone: Bool {
        (action == "update" || action == "delete") && message.propState == .pending && chat.target(of: message) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                Text(l).font(.system(size: 12))
            }
            ForEach(notes, id: \.self) { n in
                Text(n).font(.system(size: 11)).foregroundColor(.orange)
            }
            footer
        }
        .padding(10)
        .frame(maxWidth: 440, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35)))
        .opacity(targetGone ? 0.5 : 1)
    }

    @ViewBuilder
    private var footer: some View {
        if targetGone {
            Text("这个任务已经不在了").font(.system(size: 11)).foregroundColor(.secondary)
        } else {
            switch message.propState ?? .pending {
            case .pending:
                HStack {
                    Button(action == "delete" ? "确认删除" : "应用") { chat.applyProposal(message.id) }
                        .buttonStyle(.borderedProminent)
                    Button("不要") { chat.dismissProposal(message.id) }
                }
                .padding(.top, 2)
            case .applied:
                HStack {
                    Text("已应用").font(.system(size: 11)).foregroundColor(.green)
                    if chat.canUndo(message) {
                        Button("撤销") { chat.undoProposal(message.id) }
                            .font(.system(size: 11))
                    }
                }
            case .dismissed:
                Text("已忽略").font(.system(size: 11)).foregroundColor(.secondary)
            case .undone:
                Text("已撤销").font(.system(size: 11)).foregroundColor(.secondary)
            }
        }
    }

    private var lines: [String] {
        switch action {
        case "create":
            return ["新建「\(p["title"]?.stringValue ?? "")」"] + ChatProposal.fieldLines(p).map { "· \($0)" }
        case "update":
            let name = chat.target(of: message)?.title ?? "这个任务"
            var out = ["修改「\(name)」"]
            if let t = p["title"]?.stringValue, !t.isEmpty { out.append("· 改名为「\(t)」") }
            return out + ChatProposal.fieldLines(p).map { "· \($0)" }
        case "delete":
            let name = chat.target(of: message)?.title ?? "这个任务"
            return ["删除「\(name)」"]
        case "create_batch":
            let items = (p["tasks"]?.arrayValue ?? []).compactMap(\.objectValue)
            var out = ["新建 \(items.count) 件："]
            for o in items {
                let f = ChatProposal.fieldLines(o)
                out.append("· \(o["title"]?.stringValue ?? "")" + (f.isEmpty ? "" : "（\(f.joined(separator: "，"))）"))
            }
            if let sk = p["skipped"]?.arrayValue, !sk.isEmpty {
                out.append("另有 \(sk.count) 件没写标题或超出 \(ChatProposal.batchMax) 件上限，没收")
            }
            return out
        default:
            return []
        }
    }

    private var notes: [String] {
        var n: [String] = []
        if action == "delete" { n.append("删除后不能撤销") }
        if action == "create_batch" {
            let items = (p["tasks"]?.arrayValue ?? []).compactMap(\.objectValue)
            for note in Set(items.flatMap { ChatProposal.phoneOnlyNotes($0) }).sorted() { n.append(note) }
        } else {
            n += ChatProposal.phoneOnlyNotes(p)
        }
        return n
    }
}
