import Foundation

// MARK: - 时间列互转（口径同安卓 SbMapper：本地时间字符串 ↔ 带时区 ISO）

public enum SbTime {
    private static func fmt(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = pattern
        return f
    }

    /// PostgREST 的 timestamptz 形如 2026-10-24T05:00:00.123456+00:00：小数位先截/补到 3 位再解析。
    public static func parseIsoMs(_ raw: String) -> Int64 {
        var v = raw.trimmingCharacters(in: .whitespaces)
        if v.isEmpty { return 0 }
        if let dot = v.firstIndex(of: ".") {
            var end = v.index(after: dot)
            while end < v.endIndex, v[end].isNumber { end = v.index(after: end) }
            var frac = String(v[v.index(after: dot)..<end].prefix(3))
            while frac.count < 3 { frac += "0" }
            v = String(v[..<dot]) + "." + frac + String(v[end...])
        }
        for p in ["yyyy-MM-dd'T'HH:mm:ss.SSSXXX", "yyyy-MM-dd'T'HH:mm:ssXXX",
                  "yyyy-MM-dd HH:mm:ss.SSSXXX", "yyyy-MM-dd HH:mm:ssXXX",
                  // 无偏移：按本机时区解析，对齐安卓 SbMapper（2026-12-10 用户定案「都按安卓」）
                  "yyyy-MM-dd HH:mm:ss"] {
            if let d = fmt(p).date(from: v) { return Int64(d.timeIntervalSince1970 * 1000) }
        }
        return 0
    }

    public static func isoFromMs(_ ms: Int64) -> String {
        fmt("yyyy-MM-dd'T'HH:mm:ss.SSSXXX").string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// deadline "YYYY-MM-DD"（本地日期）→ 本地零点的 timestamptz
    public static func dateToTs(_ date: String?) -> String? {
        guard let date = date, !date.isEmpty, let d = fmt("yyyy-MM-dd").date(from: date) else { return nil }
        return isoFromMs(Int64(d.timeIntervalSince1970 * 1000))
    }

    /// timestamptz → 本地日历日期（按本机时区取，不被 UTC 偏移带偏一天）
    public static func tsToDate(_ ts: String?) -> String? {
        guard let ts = ts else { return nil }
        let ms = parseIsoMs(ts)
        return ms == 0 ? nil : fmt("yyyy-MM-dd").string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// nextStartAt "YYYY-MM-DDTHH:mm"（本地）→ timestamptz
    public static func nextStartToTs(_ s: String?) -> String? {
        guard let s = s, !s.isEmpty, let d = fmt("yyyy-MM-dd'T'HH:mm").date(from: s) else { return nil }
        return isoFromMs(Int64(d.timeIntervalSince1970 * 1000))
    }

    /// timestamptz → "YYYY-MM-DDTHH:mm"（本地）
    public static func tsToNextStart(_ ts: String?) -> String? {
        guard let ts = ts else { return nil }
        let ms = parseIsoMs(ts)
        return ms == 0 ? nil : fmt("yyyy-MM-dd'T'HH:mm").string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }
}

// MARK: - Supabase tasks 表行（snake_case ↔ TaskItem camelCase）

public struct SupabaseTaskRow: Codable {
    public var id: String
    public var user_id: String
    public var title: String
    public var note: String
    public var scenarios: [String]
    public var deadline: String?           // timestamptz（桥里是本地日期，经 SbTime 互转）
    public var `repeat`: String            // column name is "repeat"
    public var duration_minutes: Int
    public var priority: String?
    public var status: String
    public var auto_start: Bool
    public var focus_rule: String
    public var focus_mode: String
    public var blocked_apps: [String]
    public var allowed_apps: [String]
    public var primary_app: String?
    public var done_dates: [String]
    public var deleted: Bool
    public var next_start_at: String?      // timestamptz（桥里是本地 YYYY-MM-DDTHH:mm）
    public var created_at: String?
    public var updated_at: String?         // 只读：写入时不带，交给服务端
    public var deadline_time: String?      // 额外列，服务端没有时不带
    public var actual_minutes: Int?
    private var withExtraCols = false
    public var subtasks: [JSONValue]?          // 子任务列：读时有列才有值；写时只对本机编辑过子任务的任务带上

    private enum CodingKeys: String, CodingKey {
        case id, user_id, title, note, scenarios, deadline, `repeat`, duration_minutes, priority,
             status, auto_start, focus_rule, focus_mode, blocked_apps, allowed_apps, primary_app,
             done_dates, deleted, next_start_at, created_at, updated_at, deadline_time, actual_minutes, subtasks
    }

    public init(from item: TaskItem, userId: String, withExtraCols: Bool, includeSubtasks: Bool = false) {
        id = item.id
        user_id = userId
        title = item.title
        note = item.note
        scenarios = item.scenarios
        deadline = SbTime.dateToTs(item.deadline)
        `repeat` = item.repeatMode
        duration_minutes = item.durationMinutes
        priority = item.priority
        status = item.status
        auto_start = item.autoStart
        focus_rule = item.focusRule
        focus_mode = item.focusMode
        blocked_apps = item.blockedApps
        allowed_apps = item.allowedApps
        primary_app = item.primaryApp
        done_dates = item.doneDates
        deleted = item.deleted
        next_start_at = SbTime.nextStartToTs(item.nextStartAt)
        created_at = item.createdAtMs > 0 ? SbTime.isoFromMs(item.createdAtMs) : nil
        updated_at = nil
        deadline_time = item.deadlineTime
        actual_minutes = item.actualMinutes
        // 只有本机编辑过子任务（SubtaskDirty）才写这一列；清空写 []。其余任务不带该列，不碰云端子任务
        subtasks = includeSubtasks ? (item.extras["subtasks"]?.arrayValue ?? []) : nil
        self.withExtraCols = withExtraCols
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        user_id = try c.decodeIfPresent(String.self, forKey: .user_id) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        scenarios = try c.decodeIfPresent([String].self, forKey: .scenarios) ?? []
        deadline = try c.decodeIfPresent(String.self, forKey: .deadline)
        `repeat` = try c.decodeIfPresent(String.self, forKey: .repeat) ?? "none"
        duration_minutes = try c.decodeIfPresent(Int.self, forKey: .duration_minutes) ?? 30
        priority = try c.decodeIfPresent(String.self, forKey: .priority)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "todo"
        auto_start = try c.decodeIfPresent(Bool.self, forKey: .auto_start) ?? false
        focus_rule = try c.decodeIfPresent(String.self, forKey: .focus_rule) ?? ""
        focus_mode = try c.decodeIfPresent(String.self, forKey: .focus_mode) ?? "off"
        blocked_apps = try c.decodeIfPresent([String].self, forKey: .blocked_apps) ?? []
        allowed_apps = try c.decodeIfPresent([String].self, forKey: .allowed_apps) ?? []
        primary_app = try c.decodeIfPresent(String.self, forKey: .primary_app)
        done_dates = try c.decodeIfPresent([String].self, forKey: .done_dates) ?? []
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        next_start_at = try c.decodeIfPresent(String.self, forKey: .next_start_at)
        created_at = try c.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try c.decodeIfPresent(String.self, forKey: .updated_at)
        deadline_time = try c.decodeIfPresent(String.self, forKey: .deadline_time)
        actual_minutes = try c.decodeIfPresent(Int.self, forKey: .actual_minutes)
        hasExtraKeys = c.contains(.deadline_time)
        hasSubtasksKey = c.contains(.subtasks)
        subtasks = try? c.decodeIfPresent([JSONValue].self, forKey: .subtasks)
    }

    /// 解码时该行是否带了额外列（没带就从本地保全）
    private var hasExtraKeys = false
    private var hasSubtasksKey = false

    /// 显式写出 null：upsert 要靠 null 把云端的 deadline / next_start_at 等清掉。
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(user_id, forKey: .user_id)
        try c.encode(title, forKey: .title)
        try c.encode(note, forKey: .note)
        try c.encode(scenarios, forKey: .scenarios)
        try c.encode(deadline, forKey: .deadline)
        try c.encode(`repeat`, forKey: .repeat)
        try c.encode(duration_minutes, forKey: .duration_minutes)
        try c.encode(priority, forKey: .priority)
        try c.encode(status, forKey: .status)
        try c.encode(auto_start, forKey: .auto_start)
        try c.encode(focus_rule, forKey: .focus_rule)
        try c.encode(focus_mode, forKey: .focus_mode)
        try c.encode(blocked_apps, forKey: .blocked_apps)
        try c.encode(allowed_apps, forKey: .allowed_apps)
        try c.encode(primary_app, forKey: .primary_app)
        try c.encode(done_dates, forKey: .done_dates)
        try c.encode(deleted, forKey: .deleted)
        try c.encode(next_start_at, forKey: .next_start_at)
        if let created_at { try c.encode(created_at, forKey: .created_at) }
        if let subtasks { try c.encode(subtasks, forKey: .subtasks) }
        if withExtraCols {
            try c.encode(deadline_time, forKey: .deadline_time)
            try c.encode(actual_minutes ?? 0, forKey: .actual_minutes)
        }
    }

    public func toTaskItem(preserveFrom local: TaskItem?) -> TaskItem {
        var t = TaskItem()
        t.id = id
        t.title = title
        t.note = note
        t.scenarios = scenarios
        t.deadline = SbTime.tsToDate(deadline)
        t.repeatMode = `repeat`
        t.durationMinutes = duration_minutes
        t.priority = priority
        t.status = status
        t.autoStart = auto_start
        t.focusRule = focus_rule
        t.focusMode = focus_mode
        t.blockedApps = blocked_apps
        t.allowedApps = allowed_apps
        t.primaryApp = primary_app
        t.doneDates = done_dates
        t.deleted = deleted
        t.nextStartAt = SbTime.tsToNextStart(next_start_at)
        t.createdAtMs = SbTime.parseIsoMs(created_at ?? "")
        t.updatedAtMs = SbTime.parseIsoMs(updated_at ?? "")
        t.createdAtISO = t.createdAtMs > 0 ? isoString(ms: t.createdAtMs) : ""
        t.updatedAtISO = t.updatedAtMs > 0 ? isoString(ms: t.updatedAtMs) : ""
        if hasExtraKeys {
            t.deadlineTime = deadline_time
            t.actualMinutes = actual_minutes ?? 0
        } else if let local {
            t.deadlineTime = local.deadlineTime
            t.actualMinutes = local.actualMinutes
        }
        // 桥里的未知字段云端放不下，沿用本地的，日后切回 Drive 写桥时不丢
        if let local { t.extras = local.extras }
        // 子任务：行里带了列就以云端为准（空/null 即清掉），没带列沿用本地
        if hasSubtasksKey {
            if let subs = subtasks, !subs.isEmpty { t.extras["subtasks"] = .array(subs) }
            else { t.extras.removeValue(forKey: "subtasks") }
        }
        return t
    }
}
