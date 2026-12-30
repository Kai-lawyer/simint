import Foundation
/// Production presentation policy; no audio, network, AppKit or preference I/O.
enum FontScope { case main, subtitle }
enum IndependentFontPolicy {
    static func normalized(_ value: Double, scope: FontScope) -> Double {
        let fallback = scope == .main ? 18.0 : 20.0
        let range = scope == .main ? 11.0...42.0 : 13.0...44.0
        return value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
    static func adjusted(_ value: Double, by delta: Double, scope: FontScope) -> Double {
        normalized(value + delta, scope: scope)
    }
}
struct CaptureControlPresentation: Equatable {
    let isOn: Bool
    let enabled: Bool
    let label: String
    static func resolve(status: String, pending: Bool) -> Self {
        if status == "running" { return Self(isOn: true, enabled: true, label: "正在采集") }
        if status == "stopping" { return Self(isOn: false, enabled: false, label: "正在停止") }
        if pending || status == "starting" { return Self(isOn: false, enabled: false, label: "正在启动") }
        return Self(isOn: false, enabled: true, label: "已停止")
    }
}
struct AutoFollowPolicy {
    private(set) var following = true
    mutating func observeUserPosition(bottomGap: Double) { following = bottomGap <= 12 }
    mutating func returnToLatest() { following = true }
}
struct CaptionUIRow { let source: String; let original: String; let translation: String }
enum CaptionTextPolicy {
    static func sourceKind(_ source: String) -> String {
        let key = source.lowercased()
        if key == "nearend-mic" || key == "nearend" { return "near" }
        if key == "system-audio" || key == "system" { return "system" }
        return "other"
    }
    static func shortLabel(_ source: String) -> String {
        switch sourceKind(source) { case "near": return "近端"; case "system": return "系统"; default: return "其他" }
    }
    static func visibleRows(_ rows: [CaptionUIRow]) -> [CaptionUIRow] {
        rows.filter { !$0.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    static func block(_ row: CaptionUIRow) -> String { shortLabel(row.source) + "\n" + row.original + "\n" + row.translation + "\n\n" }
    static func conversation(_ rows: [CaptionUIRow]) -> String {
        let visible = visibleRows(rows)
        return visible.isEmpty ? "（尚无字幕）" : visible.map { block($0) }.joined()
    }
    static func subtitle(_ row: CaptionUIRow) -> String { shortLabel(row.source) + "\n" + row.original + "\n" + row.translation }
}
enum NoticeVisibility {
    static func isImportant(_ message: String) -> Bool {
        if ["失败", "拒绝", "无法", "缺少", "未完整", "未保存", "已部分保存", "正在处理或保存"].contains(where: { message.contains($0) }) { return true }
        if ["状态：已提交", "状态：协议事件", "状态：视图=", "状态：已选采集模式", "状态：已连接", "状态：连接 worker"].contains(where: { message.hasPrefix($0) }) { return false }
        return ["失败", "拒绝", "无法", "缺少", "处理", "等待", "部分", "未完整", "未保存", "预算", "限时", "启动", "已完整保存", "诊断导出"].contains(where: { message.contains($0) })
    }
}
