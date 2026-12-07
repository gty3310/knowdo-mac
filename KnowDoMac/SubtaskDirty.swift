import Foundation

/// 记下「本机编辑过子任务、尚未成功写回云端」的任务 id（存 UserDefaults，重启不丢）。
/// 只有这些任务写云端时才带 subtasks 列；写成功后清除。
enum SubtaskDirty {
    private static let key = "subtasksDirtyIds"

    static var ids: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func mark(_ id: String) {
        var s = ids; s.insert(id)
        UserDefaults.standard.set(Array(s), forKey: key)
    }

    /// written：本次写出的 id → 写出的 subtasks 值。只清掉「当前本地值仍等于写出值」的，
    /// 写的过程中用户又改了的那条保持脏，下一轮继续写。
    static func clear(written: [String: JSONValue?], current: [String: JSONValue?]) {
        var s = ids
        for (id, v) in written where current[id] == v { s.remove(id) }
        UserDefaults.standard.set(Array(s), forKey: key)
    }
}

// MARK: - 与桥 JSON 互转（经 JSONValue 手工组装，保证未知字段与 null 的写法与安卓一致）
