import Foundation

/// 四铁律之三：按 id 合并。
public enum TaskMerge {
    /// 按 id 合并：updatedAtMs 新者胜；平局取本地（对齐安卓 SbSync.mergeTasks 的 >=，2026-12-10 用户定案「都按安卓」）；
    /// 顺序以远端为准，本地独有的追加在后。deleted 墓碑就是普通任务参与比较，
    /// 旧的未删版本 updatedAtMs 更小，自然压不过墓碑，不会复活。
    public static func merge(local: [TaskItem], remote: [TaskItem]) -> [TaskItem] {
        var byId: [String: TaskItem] = [:]
        var order: [String] = []
        for t in remote {
            if byId[t.id] == nil { order.append(t.id) }
            byId[t.id] = t
        }
        for t in local {
            if let r = byId[t.id] {
                if t.updatedAtMs >= r.updatedAtMs { byId[t.id] = t }
            } else {
                byId[t.id] = t
                order.append(t.id)
            }
        }
        return order.compactMap { byId[$0] }
    }
}
