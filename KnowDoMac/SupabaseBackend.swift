import Foundation

// MARK: - Supabase 后端实现

final class SupabaseBackend: SyncBackend {
    // isConfigured/displayName 是同步属性；doSync() 在 @MainActor 上调用，assumeIsolated 安全。
    var isConfigured: Bool {
        MainActor.assumeIsolated { SupabaseAuth.shared.isLoggedIn }
    }
    var displayName: String {
        MainActor.assumeIsolated { SupabaseAuth.shared.userEmail ?? "Supabase" }
    }
    var sourceURL: URL? { nil }

    /// 服务端 tasks 表是否有 deadline_time / actual_minutes 两列（首次用到时探测，同安卓 hasExtraCols）。
    private var hasExtraCols: Bool?

    // MARK: - SyncBackend 协议

    func fetchLatest() async throws -> BackendData {
        let uid = await MainActor.run { SupabaseAuth.shared.userId }
        guard let uid else { throw AuthError.notLoggedIn }
        let local = await MainActor.run { SyncManager.shared.tasks }
        async let tasksFetch = fetchTasks(userId: uid, local: local)
        async let stateFetch = fetchUserState(userId: uid)
        let (tasks, meta) = try await (tasksFetch, stateFetch)
        return BackendData(tasks: tasks, meta: meta)
    }

    func write(_ data: BackendData) async throws {
        let uid = await MainActor.run { SupabaseAuth.shared.userId }
        guard let uid else { throw AuthError.notLoggedIn }
        let extra = await extraColsAvailable()
        let dirty = SubtaskDirty.ids
        let rows = data.tasks.map {
            SupabaseTaskRow(from: $0, userId: uid, withExtraCols: extra, includeSubtasks: dirty.contains($0.id))
        }
        let body = try JSONEncoder().encode(rows)
        _ = try await SupabaseHTTP.shared.restUpsert(path: "/rest/v1/tasks", body: body)
        // 写成功：清掉已写出的子任务脏标记（写的过程中又改过的保留）
        let written = Dictionary(data.tasks.filter { dirty.contains($0.id) }.map { ($0.id, $0.extras["subtasks"]) },
                                 uniquingKeysWith: { a, _ in a })
        if !written.isEmpty {
            await MainActor.run {
                let current = Dictionary(SyncManager.shared.tasks.filter { written[$0.id] != nil }
                    .map { ($0.id, $0.extras["subtasks"]) }, uniquingKeysWith: { a, _ in a })
                SubtaskDirty.clear(written: written, current: current)
            }
        }
    }

    func readBack() async throws -> BackendData {
        try await fetchLatest()
    }

    func configure(completion: @escaping (Bool) -> Void) {
        // 登录入口在 SettingsView；此处只回报当前状态
        completion(isConfigured)
    }

    // MARK: - 私有

    private func extraColsAvailable() async -> Bool {
        if let known = hasExtraCols { return known }
        let ok = (try? await SupabaseHTTP.shared.restGet(
            path: "/rest/v1/tasks?select=deadline_time,actual_minutes&limit=1")) != nil
        hasExtraCols = ok
        return ok
    }

    /// local：本地同 id 任务，行里没有的字段（无额外列时的 deadlineTime/actualMinutes，
    /// 以及桥里的未知 extras）从它保全，避免「远端较新」的整条覆盖把它们冲掉。
    private func fetchTasks(userId: String, local: [TaskItem]) async throws -> [TaskItem] {
        let data = try await SupabaseHTTP.shared.restGet(
            path: "/rest/v1/tasks?user_id=eq.\(userId)&select=*")
        let rows = try decode([SupabaseTaskRow].self, from: data)
        let byId = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return rows.map { $0.toTaskItem(preserveFrom: byId[$0.id]) }
    }

    private func fetchUserState(userId: String) async throws -> [String: JSONValue] {
        let data = try await SupabaseHTTP.shared.restGet(
            path: "/rest/v1/user_state?user_id=eq.\(userId)&select=schedule,guard_events")
        // PostgREST 返回数组
        guard let arr = try? JSONDecoder().decode([[String: JSONValue]].self, from: data),
              let row = arr.first else { return [:] }
        var meta: [String: JSONValue] = [:]
        if let sched = row["schedule"] { meta["schedule"] = sched }
        if let ge = row["guard_events"] { meta["guardEvents"] = ge }
        return meta
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw SupabaseError.decodeFailed(error.localizedDescription)
        }
    }
}
