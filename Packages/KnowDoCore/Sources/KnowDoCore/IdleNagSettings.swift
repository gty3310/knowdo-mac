import Foundation

// MARK: - 空档催促设置（云端 user_state.idle_nag，双端共用同一份）

/// 强度档位（行为分档）：
/// gentle 不催；standard 催但有上限且不出声；strict 按间隔不停催（默认，可选出声）；custom 重复策略与数字自调。
public struct IdleNagSettings: Equatable {
    public var enabled = true
    public var profile = "strict"
    public var idleMinutes = 5          // 空档持续几分钟起催
    public var ringSeconds = 60         // 每轮响多久
    public var secondGapMinutes = 1     // first_repeat_minutes：第一轮结束后隔多久来第二轮
    public var laterGapMinutes = 5      // repeat_minutes：之后每轮间隔
    public var sound = true
    public var maxRounds = 3            // standard / custom 的轮数上限：-1＝无限、0＝不催（strict 恒无限，不看存值）

    /// 实际生效的行为（由档位推出）。
    /// 对齐安卓 nagActive：总开关开着且有效轮数不是 0（gentle 与「自定义 0 轮」都不催）。
    public var nagActive: Bool { enabled && effectiveMaxRounds != 0 }
    /// 设置页是否显示各项调节：开着且不是温和档。自定义 0 轮虽不催，也要能把轮数调回来。
    public var showsTuning: Bool { enabled && profile != "gentle" }
    public var effectiveSound: Bool { profile == "strict" || profile == "custom" ? sound : false }
    /// 对齐安卓 effectiveMaxRounds：gentle→0（不催）、strict→无限、standard/custom→存值（-1 无限、0 不催）。
    public var effectiveMaxRounds: Int? {       // nil＝不限
        switch profile {
        case "gentle": return 0
        case "standard", "custom": return maxRounds < 0 ? nil : maxRounds
        default: return nil
        }
    }

    /// 温和档连即时守卫页一起压（安卓 IdleNag.suppressIdlePage）。云端没读到时按默认 strict，不会误压。
    public var suppressIdlePage: Bool { profile == "gentle" }

    public init() {}

    public init(json o: [String: JSONValue]) {
        if let v = o["enabled"]?.boolValue { enabled = v }
        if let v = o["profile"]?.stringValue, ["gentle", "standard", "strict", "custom"].contains(v) { profile = v }
        if let v = o["idle_minutes"]?.intValue, v > 0 { idleMinutes = v }
        if let v = o["ring_seconds"]?.intValue, v > 0 { ringSeconds = v }
        if let v = o["first_repeat_minutes"]?.intValue, v >= 0 { secondGapMinutes = v }
        if let v = o["repeat_minutes"]?.intValue, v > 0 { laterGapMinutes = v }
        if let v = o["sound"]?.boolValue { sound = v }
        if let v = o["max_rounds"]?.intValue, v >= -1 { maxRounds = v }
    }

    /// 写回时叠加到云端原对象上（不认识的键原样保留）。
    public func apply(to o: inout [String: JSONValue]) {
        o["enabled"] = .bool(enabled)
        o["profile"] = .string(profile)
        o["idle_minutes"] = .number(Double(idleMinutes))
        o["ring_seconds"] = .number(Double(ringSeconds))
        o["first_repeat_minutes"] = .number(Double(secondGapMinutes))
        o["repeat_minutes"] = .number(Double(laterGapMinutes))
        o["sound"] = .bool(sound)
        o["max_rounds"] = .number(Double(maxRounds))
        // Mac 早期版本误写的旧键名，安卓不读，写回时顺手清掉
        o["second_gap_minutes"] = nil
        o["later_gap_minutes"] = nil
    }
}
