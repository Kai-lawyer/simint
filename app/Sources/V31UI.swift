import SwiftUI
import AppKit
import Combine
import Security

/// Version metadata shown in the sidebar, Settings and the app menu.
enum ProductInfo {
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }
    static var build: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "100"
    }
    static var releaseDate: String {
        (Bundle.main.infoDictionary?["SimIntReleaseDate"] as? String) ?? "2026-12-30"
    }
}

// MARK: - Local API settings (BYOK, never an official account/quota)

enum V31SettingsStore {
    static let keychainService = "com.simint.app.bailian"
    static let keychainAccount = "DASHSCOPE_API_KEY"
    static let hostDefaultsKey = "v31.apiHost"
    static let asrDefaultsKey = "v31.asrModel"
    static let mtDefaultsKey = "v31.mtModel"

    static let defaultHost = "dashscope.aliyuncs.com"
    static let defaultASR = "qwen-audio-3.1-asr-flash-streaming"
    static let defaultMT = "qwen-mt-flash"

    static func keychainKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
        return value
    }

    static func saveKeychainKey(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func deleteKeychainKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func environmentKey() -> String? {
        guard let v = ProcessInfo.processInfo.environment["DASHSCOPE_API_KEY"],
              !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return v
    }

    static func activeKey() -> String? {
        if let k = keychainKey() { return k.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let k = environmentKey() { return k.trimmingCharacters(in: .whitespacesAndNewlines) }
        return nil
    }

    static func keySourceLabel() -> String {
        if keychainKey() != nil { return "Keychain" }
        if environmentKey() != nil { return "环境变量" }
        return "未配置"
    }

    static func isValidKey(_ key: String) -> Bool {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.hasPrefix("sk-") && k.count >= 20
    }

    static var isConfigured: Bool {
        guard let k = activeKey() else { return false }
        return isValidKey(k)
    }

    static func normalizeHost(_ raw: String) -> String {
        var h = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        h = h.replacingOccurrences(of: "https://", with: "")
        h = h.replacingOccurrences(of: "http://", with: "")
        if let slash = h.firstIndex(of: "/") { h = String(h[..<slash]) }
        return h
    }

    static func currentConfig() -> (host: String, asr: String, mt: String) {
        let d = UserDefaults.standard
        let h = normalizeHost(d.string(forKey: hostDefaultsKey) ?? "")
        let a = (d.string(forKey: asrDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let m = (d.string(forKey: mtDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (h.isEmpty ? defaultHost : h, a.isEmpty ? defaultASR : a, m.isEmpty ? defaultMT : m)
    }

    static func saveConfig(host: String, asr: String, mt: String) {
        let d = UserDefaults.standard
        let h = normalizeHost(host)
        let a = asr.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = mt.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.isEmpty || h == defaultHost { d.removeObject(forKey: hostDefaultsKey) } else { d.set(h, forKey: hostDefaultsKey) }
        if a.isEmpty || a == defaultASR { d.removeObject(forKey: asrDefaultsKey) } else { d.set(a, forKey: asrDefaultsKey) }
        if m.isEmpty || m == defaultMT { d.removeObject(forKey: mtDefaultsKey) } else { d.set(m, forKey: mtDefaultsKey) }
    }

    /// Puts the key + optional endpoint/model overrides into the process environment.
    /// The worker is launched as a child process and inherits these; no key is written to disk
    /// by this method (the Keychain copy is managed separately).
    static func applyEnvironment() {
        if let k = activeKey(), !k.isEmpty {
            setenv("DASHSCOPE_API_KEY", k, 1)
        }
        let c = currentConfig()
        if c.host != defaultHost { setenv("SIMINT_BAILIAN_HOST", c.host, 1) } else { unsetenv("SIMINT_BAILIAN_HOST") }
        if c.asr != defaultASR { setenv("SIMINT_BAILIAN_ASR_MODEL", c.asr, 1) } else { unsetenv("SIMINT_BAILIAN_ASR_MODEL") }
        if c.mt != defaultMT { setenv("SIMINT_BAILIAN_MT_MODEL", c.mt, 1) } else { unsetenv("SIMINT_BAILIAN_MT_MODEL") }
    }
}

// MARK: - History models / loader (text only; no audio)

struct V31HistoryRow: Identifiable {
    let id: Int
    let sourceKind: String
    let sourceLabel: String
    let original: String
    let translation: String
    let timeText: String
}

struct V31HistorySession: Identifiable {
    let id: String
    let title: String
    let dateText: String
    let rows: [V31HistoryRow]
    var count: Int { rows.count }
}

enum V31HistoryLoader {
    static func num(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    static func mmss(_ seconds: Double?) -> String {
        guard let s = seconds, s.isFinite, s >= 0 else { return "" }
        let i = Int(s)
        return String(format: "%d:%02d", i / 60, i % 60)
    }

    static func readFinals(_ path: String) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return (obj["finals"] as? [[String: Any]]) ?? []
    }

    static func dateText(folderName: String) -> String {
        let p = folderName.split(separator: "-")
        guard p.count >= 4 else { return folderName }
        let day = "\(p[0])-\(p[1])-\(p[2])"
        let t = String(p[3])
        if t.count >= 4 {
            let hh = t.prefix(2)
            let mm = t.dropFirst(2).prefix(2)
            return "\(day) \(hh):\(mm)"
        }
        return day
    }

    static func load(root: String) -> [V31HistorySession] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        var sessions: [V31HistorySession] = []
        for name in names.sorted(by: >) {
            let dir = (root as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            let live = (dir as NSString).appendingPathComponent("session_transcript_live.json")
            let all = (dir as NSString).appendingPathComponent("session_transcript.json")
            var finals = readFinals(live)
            if finals.isEmpty { finals = readFinals(all) }
            if finals.isEmpty { continue }

            let sorted = finals.enumerated().sorted { a, b in
                let ka = num(a.element["t_content_start_rel_s"]) ?? Double.greatestFiniteMagnitude
                let kb = num(b.element["t_content_start_rel_s"]) ?? Double.greatestFiniteMagnitude
                if ka != kb { return ka < kb }
                return a.offset < b.offset
            }
            var rows: [V31HistoryRow] = []
            for (idx, pair) in sorted.enumerated() {
                let d = pair.element
                let original = (d["original"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let translation = (d["translation"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if original.isEmpty && translation.isEmpty { continue }
                let source = d["source"] as? String ?? ""
                let kind = CaptionTextPolicy.sourceKind(source)
                let label = (d["source_label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (kind == "near" ? "近端麦克风" : (kind == "system" ? "系统音频" : "音频"))
                // Developer self-test rows from older prototypes are not user history.
                if label.contains("自测") || label.contains("合成") || source.contains("synthetic") { continue }
                rows.append(V31HistoryRow(
                    id: idx,
                    sourceKind: kind,
                    sourceLabel: label,
                    original: original,
                    translation: translation,
                    timeText: mmss(num(d["t_content_start_rel_s"]))
                ))
            }
            if rows.isEmpty { continue }
            let hasNear = rows.contains { $0.sourceKind == "near" }
            let hasSystem = rows.contains { $0.sourceKind == "system" }
            let title = (hasNear && hasSystem) ? "双路同传记录" : "同传记录"
            sessions.append(V31HistorySession(
                id: name,
                title: title,
                dateText: dateText(folderName: name),
                rows: rows
            ))
            if sessions.count >= 100 { break }
        }
        return sessions
    }
}

// MARK: - App state

final class V31AppState: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case quick, dialog, history, settings
        var id: String { rawValue }
        var title: String {
            switch self {
            case .quick: return "快速"
            case .dialog: return "对话"
            case .history: return "历史记录"
            case .settings: return "设置"
            }
        }
        var icon: String {
            switch self {
            case .quick: return "bolt.fill"
            case .dialog: return "bubble.left.and.bubble.right"
            case .history: return "clock.arrow.circlepath"
            case .settings: return "gearshape"
            }
        }
    }

    @Published var page: Page = .quick
    @Published var captureMode: CaptureStartMode = .both
    @Published var running = false
    @Published var pending = false
    @Published var statusLabel = "已停止"
    @Published var statusNote = ""
    @Published var rows: [CaptionUIRow] = []
    @Published var fontSize: CGFloat = 18
    @Published var showFloating = false
    @Published var sessionStartedAt: Date?
    @Published var workerReady = false
    @Published var sessionEnding = false
    @Published var sessionEnded = false
    @Published var apiKeyConfigured = false
    @Published var apiKeySource = "未配置"
    @Published var settingsNotice = ""
    @Published var apiTestResult = ""
    @Published var keyDraft = ""
    @Published var hostDraft = ""
    @Published var asrDraft = ""
    @Published var mtDraft = ""
    @Published var settingsLoaded = false
    @Published var history: [V31HistorySession] = []
    @Published var selectedHistoryID: String?

    // MARK: Audio device/source state (v1.0)
    @Published var inputDevices: [AudioInputDevice] = []
    @Published var selectedInputUID: String = AudioSettings.inputDeviceUID
    @Published var defaultInputName: String = AudioDeviceCatalog.defaultInputName()
    @Published var speakerGuard: Bool = AudioSettings.externalSpeakerGuardEnabled
    @Published var outputDescription: String = AudioDeviceCatalog.defaultOutputDescription()
    @Published var audioNotice: String = ""
    private var audioObserver: NSObjectProtocol?

    init() {
        refreshAudioDevices()
        audioObserver = NotificationCenter.default.addObserver(
            forName: AudioDeviceCatalog.devicesChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshAudioDevices()
        }
    }

    deinit {
        if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
    }

    var sourceModeHelp: String {
        switch captureMode {
        case .nearendOnly:
            return "麦克风：只采集你本人的声音，不采集电脑播放的声音。"
        case .systemOnly:
            return "系统音频：只采集电脑正在播放的会议、视频或直播声音，不使用麦克风。"
        case .both:
            return "双路：同时采集近端麦克风与电脑播放的声音。外放时建议开启「外放防重复」，避免麦克风把喇叭里的远端声音重复收进来。"
        }
    }

    var selectedMicDescription: String {
        if selectedInputUID.isEmpty {
            return "近端麦克风：跟随系统默认（\(defaultInputName)）"
        }
        if let d = inputDevices.first(where: { $0.uid == selectedInputUID }) {
            return "近端麦克风：\(d.name)"
        }
        return "近端麦克风：所选设备已断开，回退到系统默认（\(defaultInputName)）"
    }

    /// Refresh the CoreAudio input list. A stored device that disappeared falls back to
    /// "follow system default" instead of leaving the mic path pointed at nothing.
    func refreshAudioDevices() {
        let list = AudioDeviceCatalog.allInputDevices()
        inputDevices = list
        defaultInputName = AudioDeviceCatalog.defaultInputName()
        speakerGuard = AudioSettings.externalSpeakerGuardEnabled
        outputDescription = AudioDeviceCatalog.defaultOutputDescription()
        let stored = AudioSettings.inputDeviceUID
        if !stored.isEmpty && !list.contains(where: { $0.uid == stored }) {
            AudioSettings.setInputDeviceUID("")
            selectedInputUID = ""
            audioNotice = "原麦克风已断开，已改为跟随系统默认"
        } else {
            selectedInputUID = stored
        }
    }

    func loadSettingsDraftsIfNeeded() {
        if settingsLoaded { return }
        let c = V31SettingsStore.currentConfig()
        hostDraft = c.host
        asrDraft = c.asr
        mtDraft = c.mt
        settingsLoaded = true
    }

    var selectedHistory: V31HistorySession? {
        if let id = selectedHistoryID, let hit = history.first(where: { $0.id == id }) { return hit }
        return history.first
    }

    func refreshAPIState() {
        apiKeyConfigured = V31SettingsStore.isConfigured
        apiKeySource = V31SettingsStore.keySourceLabel()
    }

    func loadHistory() {
        let list = V31HistoryLoader.load(root: ProductSession.sessionsRoot)
        history = list
        if let id = selectedHistoryID, list.contains(where: { $0.id == id }) { return }
        selectedHistoryID = list.first?.id
    }
}

// MARK: - Theme and small views

enum V31Theme {
    // Restored v0.30 palette (also used by the original 凯总同传 captions):
    // muted blue for near-end speech, muted mauve for system audio, with light
    // tinted cards behind each caption block.
    static let accent = Color(red: 0.28, green: 0.43, blue: 0.60)
    static let systemAccent = Color(red: 0.59, green: 0.37, blue: 0.47)
    static let nearTint = Color(red: 0.94, green: 0.965, blue: 0.99)
    static let systemTint = Color(red: 0.985, green: 0.945, blue: 0.96)
    static let card = Color(nsColor: .textBackgroundColor)
    static let line = Color.primary.opacity(0.08)
    static let sidebar = Color(nsColor: .controlBackgroundColor)

    static func sourceColor(_ kind: String) -> Color {
        if kind == "system" { return systemAccent }
        if kind == "near" { return accent }
        return .primary
    }

    static func captionTint(_ kind: String, scheme: ColorScheme) -> Color {
        if scheme == .dark {
            if kind == "system" || kind == "near" { return sourceColor(kind).opacity(0.18) }
            return Color.primary.opacity(0.06)
        }
        if kind == "system" { return systemTint }
        if kind == "near" { return nearTint }
        return Color.primary.opacity(0.04)
    }
}

struct V31StatementItem: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct V31Card<Content: View>: View {
    let title: String?
    let content: () -> Content

    init(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(V31Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(V31Theme.line, lineWidth: 1))
    }
}

struct V31PrimaryButtonStyle: ButtonStyle {
    var color: Color = .primary
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .padding(.horizontal, 24)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(color.opacity(configuration.isPressed ? 0.78 : 1)))
            .foregroundStyle(Color(nsColor: .windowBackgroundColor))
    }
}

struct V31Tag: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }
}

struct V31NoticeBanner: View {
    let text: String
    var tone: Color = .orange
    var iconName: String = "exclamationmark.triangle.fill"
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 12))
                .foregroundStyle(tone)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(tone.opacity(0.10)))
    }
}

struct V31SourcePicker: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate
    var options: [(CaptureStartMode, String)] = [
        (.nearendOnly, "麦克风"),
        (.systemOnly, "系统音频"),
        (.both, "双路")
    ]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                let selected = state.captureMode == opt.0
                Button {
                    app.v31SelectCaptureMode(opt.0)
                } label: {
                    Text(opt.1)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .foregroundStyle(selected ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Color.primary : Color.clear))
                }
                .buttonStyle(.plain)
                .disabled(state.pending || state.sessionEnding)
                .accessibilityLabel("音源：\(opt.1)")
            }
        }
        .padding(5)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.06)))
    }
}

/// Reused in 设置 → 音频 and inside a live session (v1.0).
struct V31AudioControls: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            V31SourcePicker(state: state, app: app)
            if !compact {
                Text(state.sourceModeHelp)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("近端麦克风")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Picker("近端麦克风", selection: Binding<String>(
                    get: { state.selectedInputUID },
                    set: { app.v31SelectAudioInputDevice($0) }
                )) {
                    Text("跟随系统默认（\(state.defaultInputName)）").tag("")
                    ForEach(state.inputDevices) { d in
                        Text(d.displayName).tag(d.uid)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 300)
                .accessibilityLabel("近端麦克风设备")
                Button {
                    app.v31RefreshAudioDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("刷新输入设备")
                Spacer(minLength: 0)
            }
            Text(state.selectedMicDescription)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Toggle("外放防重复（喇叭声期间暂停近端）", isOn: Binding(
                    get: { state.speakerGuard },
                    set: { app.v31SetExternalSpeakerGuard($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("外放防重复（喇叭声期间暂停近端）")
                Spacer(minLength: 0)
            }
            Text("当前输出：\(state.outputDescription)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !compact {
                Text("开启后：系统音频一有声音，就暂停近端麦克风采集，避免把外放的远端声音重复识别；远端安静时仍采集你的声音。使用耳机/耳麦通常无需开启。若音源选「系统音频」，本项不生效。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.captureMode == .both && !state.speakerGuard {
                V31NoticeBanner(text: "当前为双路且未开启外放防重复：外放时麦克风会再次收进喇叭的声音，可能出现重复字幕。请开启外放防重复，或改用「系统音频」。", tone: .orange)
            }
            if !state.audioNotice.isEmpty {
                Text(state.audioNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct V31ElapsedView: View {
    let start: Date?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, context.date.timeIntervalSince(start ?? context.date))
            Text(String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}

struct V31CaptionRowView: View {
    @Environment(\.colorScheme) private var colorScheme
    let row: CaptionUIRow
    let fontSize: CGFloat
    var showLabel = true

    private var kind: String { CaptionTextPolicy.sourceKind(row.source) }
    private var labelColor: Color { V31Theme.sourceColor(kind) }
    private var tint: Color { V31Theme.captionTint(kind, scheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showLabel {
                V31Tag(text: CaptionTextPolicy.shortLabel(row.source), color: labelColor)
            }
            if !row.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(row.original)
                    .font(.system(size: max(11, fontSize - 3)))
                    .foregroundStyle(labelColor)
                    .textSelection(.enabled)
            }
            if !row.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(row.translation)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(labelColor.opacity(0.10), lineWidth: 1))
    }
}

// MARK: - Root

struct V31RootView: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                switch state.page {
                case .quick:
                    V31QuickPage(state: state, app: app)
                case .dialog:
                    V31DialogPage(state: state, app: app)
                case .history:
                    V31HistoryPage(state: state, app: app)
                case .settings:
                    V31SettingsPage(state: state, app: app)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 980, minHeight: 640)
        .onAppear {
            state.fontSize = app.fontSize
            state.captureMode = app.captureMode
            state.refreshAPIState()
            state.refreshAudioDevices()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("凯总同传")
                        .font(.system(size: 18, weight: .bold))
                    Text("本地实时同传")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)

            VStack(spacing: 3) {
                ForEach(V31AppState.Page.allCases) { page in
                    let selected = state.page == page
                    Button {
                        state.page = page
                        if page == .history { state.loadHistory() }
                        if page == .settings { state.refreshAPIState() }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: page.icon)
                                .frame(width: 18)
                            Text(page.title)
                                .font(.system(size: 14, weight: .semibold))
                            Spacer()
                        }
                        .foregroundStyle(selected ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Color.primary : Color.clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("导航：\(page.title)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            Spacer(minLength: 12)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(state.running ? Color.red : Color.secondary.opacity(0.35))
                        .frame(width: 7, height: 7)
                    Text(state.running ? "同传中" : (state.pending ? "正在启动" : "未开始"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(state.running ? V31Theme.accent : .secondary)
                }
                HStack(spacing: 6) {
                    Image(systemName: state.apiKeyConfigured ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(state.apiKeyConfigured ? V31Theme.accent : .orange)
                    Text(state.apiKeyConfigured ? "自有 API 已配置" : "API 未配置")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Text("v\(ProductInfo.version) · \(ProductInfo.releaseDate)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("无账号 · 无官方额度 · 本地历史")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(V31Theme.accent.opacity(0.08)))
            .padding(.horizontal, 12)
            .padding(.bottom, 14)
        }
        .frame(width: 208)
        .background(V31Theme.sidebar)
    }
}

// MARK: - Quick page

struct V31QuickPage: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    var body: some View {
        Group {
            if state.running || state.pending {
                V31SessionView(state: state, app: app, lanes: false, title: "快速同传")
            } else {
                V31QuickSetupView(state: state, app: app)
            }
        }
    }
}

struct V31QuickSetupView: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    private var startTitle: String {
        if state.sessionEnding { return "正在保存会话…" }
        if state.sessionEnded { return "开始新会话" }
        if !state.workerReady { return "正在准备本地服务…" }
        return "开始同传"
    }

    private var startDisabled: Bool {
        state.pending || !state.apiKeyConfigured || state.sessionEnding || (!state.workerReady && !state.sessionEnded)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("快速同传")
                        .font(.system(size: 26, weight: .bold))
                    Text("选择音源和语言后开始；原文与译文实时显示。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }

                V31Card("音频") {
                    V31AudioControls(state: state, app: app)
                }

                V31QuickLanguageCard()

                if state.sessionEnded {
                    V31NoticeBanner(text: "本次会话已结束并保存到历史记录。点击「开始新会话」继续。", tone: V31Theme.accent, iconName: "checkmark.circle.fill")
                }
                if state.sessionEnding {
                    V31NoticeBanner(text: "正在收尾并保存本次会话…")
                }
                if state.sessionEnded {
                    V31NoticeBanner(text: "本次会话已结束并保存到历史记录。点击「开始新会话」继续。", tone: V31Theme.accent, iconName: "checkmark.circle.fill")
                }
                if state.sessionEnding {
                    V31NoticeBanner(text: "正在收尾并保存本次会话…")
                }
                if !state.apiKeyConfigured {
                    V31NoticeBanner(text: "还没有配置 API Key。请在「设置 → API」中填写你自己的阿里云百炼 Key；不需要登录官方账号，也不接入官方额度。")
                }
                if !state.statusNote.isEmpty {
                    Text(state.statusNote.replacingOccurrences(of: "状态：", with: ""))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                HStack {
                    Text("音频会发送到你在设置中指定的 API 服务。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(startTitle) {
                        if state.sessionEnded {
                            app.v31StartNewSession(mode: state.captureMode)
                        } else {
                            app.v31StartCapture(mode: state.captureMode)
                        }
                    }
                    .buttonStyle(V31PrimaryButtonStyle())
                    .disabled(startDisabled)
                    .opacity(startDisabled ? 0.5 : 1)
                    .accessibilityLabel(startTitle)
                }
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 24)
            .frame(maxWidth: 860, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct V31QuickLanguageCard: View {
    var body: some View {
        V31Card("语言") {
            HStack(spacing: 12) {
                Text("中文")
                    .font(.system(size: 14, weight: .semibold))
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("英语")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                V31Tag(text: "自动判断方向", color: V31Theme.accent)
            }
            Text("每一句根据识别到的语言自动翻译到另一语言（中译英 / 英译中）。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Dialog page (dual source: near mic + system audio)

struct V31DialogPage: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    var body: some View {
        Group {
            if state.running || state.pending {
                V31SessionView(state: state, app: app, lanes: true, title: "对话同传")
            } else {
                V31DialogSetupView(state: state, app: app)
            }
        }
    }
}

struct V31DialogSetupView: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    private var startTitle: String {
        if state.sessionEnding { return "正在保存会话…" }
        if state.sessionEnded { return "开始新会话" }
        if !state.workerReady { return "正在准备本地服务…" }
        return "开始对话"
    }

    private var startDisabled: Bool {
        state.pending || !state.apiKeyConfigured || state.sessionEnding || (!state.workerReady && !state.sessionEnded)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("对话同传")
                        .font(.system(size: 26, weight: .bold))
                    Text("近端麦克风 + 电脑声音，双路各自出字幕。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }

                V31Card("音源") {
                    HStack(spacing: 8) {
                        V31Tag(text: "近端麦克风", color: V31Theme.accent)
                        Text("+")
                            .foregroundStyle(.secondary)
                        V31Tag(text: "系统音频", color: .blue)
                        Spacer()
                        Text("双路")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text("两路音频各自识别、各自翻译；适合你在电脑前与远处的人交谈，或听线上会议并与本地的人交流。当前不是双人同麦的声源分离方案。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                V31QuickLanguageCard()

                if !state.apiKeyConfigured {
                    V31NoticeBanner(text: "还没有配置 API Key。请在「设置 → API」中填写你自己的阿里云百炼 Key；不需要登录官方账号，也不接入官方额度。")
                }
                if !state.statusNote.isEmpty {
                    Text(state.statusNote.replacingOccurrences(of: "状态：", with: ""))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                HStack {
                    Text("双路同传需要同时允许麦克风与屏幕/系统录音权限；请先确认两个来源都已打开。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(startTitle) {
                        if state.sessionEnded {
                            app.v31StartNewSession(mode: .both)
                        } else {
                            app.v31StartCapture(mode: .both)
                        }
                    }
                    .buttonStyle(V31PrimaryButtonStyle())
                    .disabled(startDisabled)
                    .opacity(startDisabled ? 0.5 : 1)
                    .accessibilityLabel(startTitle)
                }
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 24)
            .frame(maxWidth: 860, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Session view

struct V31SessionView: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate
    let lanes: Bool
    let title: String

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            V31AudioControls(state: state, app: app, compact: true)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(V31Theme.accent.opacity(0.04))
            Divider()
            if let note = visibleErrorNote {
                V31NoticeBanner(text: note)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }
            if lanes {
                lanesView
            } else {
                singleView
            }
            Divider()
            controls
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var visibleErrorNote: String? {
        let note = state.statusNote.replacingOccurrences(of: "状态：", with: "")
        guard !note.isEmpty else { return nil }
        if note.contains("失败") || note.contains("无法") || note.contains("未配置") || note.contains("未保存") || note.contains("拒绝") {
            return note
        }
        return nil
    }

    private var header: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(state.running ? Color.red : Color.orange)
                .frame(width: 8, height: 8)
            Text(state.running ? "同传中" : "正在启动")
                .font(.system(size: 15, weight: .semibold))
            if state.running {
                V31ElapsedView(start: state.sessionStartedAt)
            }
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                app.v31SetFloating(!state.showFloating)
            } label: {
                Label(state.showFloating ? "隐藏悬浮字幕" : "悬浮字幕", systemImage: "captions.bubble")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("保存") {
                app.v31SaveSessionFromUI()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 13)
    }

    private var singleView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if state.rows.isEmpty {
                        Text(state.running ? "等待字幕…" : "正在准备音频…")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 60)
                    }
                    ForEach(Array(state.rows.enumerated()), id: \.offset) { _, row in
                        V31CaptionRowView(row: row, fontSize: state.fontSize, showLabel: true)
                    }
                    Color.clear.frame(height: 1).id("v31-bottom")
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
            .onChange(of: state.rows.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("v31-bottom", anchor: .bottom) }
            }
            .onAppear { proxy.scrollTo("v31-bottom", anchor: .bottom) }
        }
    }

    private var lanesView: some View {
        HStack(spacing: 0) {
            V31LaneView(
                title: "我 · 麦克风",
                hint: "近端发言",
                rows: state.rows.filter { CaptionTextPolicy.sourceKind($0.source) == "near" },
                fontSize: state.fontSize
            )
            Divider()
            V31LaneView(
                title: "对方 · 系统声音",
                hint: "电脑播放的声音",
                rows: state.rows.filter { CaptionTextPolicy.sourceKind($0.source) == "system" },
                fontSize: state.fontSize
            )
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Text("字号")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Button("A−") { app.fontMinus() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Text("\(Int(state.fontSize))")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24)
            Button("A+") { app.fontPlus() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Spacer()
            Button {
                app.v31StopCapture()
            } label: {
                Label("结束同传", systemImage: "stop.fill")
                    .font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(state.pending)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }
}

struct V31LaneView: View {
    let title: String
    let hint: String
    let rows: [CaptionUIRow]
    let fontSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if rows.isEmpty {
                            Text("等待这一路的字幕…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .padding(.top, 30)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            V31CaptionRowView(row: row, fontSize: fontSize, showLabel: false)
                        }
                        Color.clear.frame(height: 1).id("lane-bottom-\(title)")
                    }
                    .padding(18)
                }
                .onChange(of: rows.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("lane-bottom-\(title)", anchor: .bottom) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - History page

struct V31HistoryPage: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("历史记录")
                        .font(.system(size: 22, weight: .bold))
                    Spacer()
                    Button {
                        state.loadHistory()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("刷新本地历史")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                Text("只保存原文与译文文字，不保存音频。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
                Divider()
                if state.history.isEmpty {
                    VStack(spacing: 8) {
                        Text("还没有会话记录")
                            .font(.system(size: 13, weight: .semibold))
                        Text("结束一次同传后，文字稿会出现在这里。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(state.history) { session in
                                let selected = state.selectedHistoryID == session.id
                                Button {
                                    state.selectedHistoryID = session.id
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(session.title)
                                                .font(.system(size: 13, weight: .semibold))
                                            Spacer()
                                            Text("\(session.count) 句")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(session.dateText)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(RoundedRectangle(cornerRadius: 9).fill(selected ? V31Theme.accent.opacity(0.14) : Color.clear))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .frame(width: 270)
            .background(V31Theme.sidebar)
            Divider()
            if let session = state.selectedHistory {
                V31HistoryDetail(session: session)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text("选择一条记录查看双语稿")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            if state.history.isEmpty { state.loadHistory() }
        }
    }
}

struct V31HistoryDetail: View {
    @Environment(\.colorScheme) private var colorScheme
    let session: V31HistorySession

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("同传记录")
                        .font(.system(size: 18, weight: .bold))
                    Text(session.dateText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(session.count) 句")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(session.rows) { row in
                        let labelColor = V31Theme.sourceColor(row.sourceKind)
                        let tint = V31Theme.captionTint(row.sourceKind, scheme: colorScheme)
                        HStack(alignment: .top, spacing: 12) {
                            Text(row.timeText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .leading)
                            VStack(alignment: .leading, spacing: 4) {
                                V31Tag(text: row.sourceLabel, color: labelColor)
                                if !row.original.isEmpty {
                                    Text(row.original)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(labelColor)
                                        .textSelection(.enabled)
                                }
                                if !row.translation.isEmpty {
                                    Text(row.translation)
                                        .font(.system(size: 15, weight: .medium))
                                        .textSelection(.enabled)
                                }
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(labelColor.opacity(0.10), lineWidth: 1))
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Settings page

struct V31SettingsPage: View {
    @ObservedObject var state: V31AppState
    unowned let app: AppDelegate

    private var busy: Bool { state.running || state.pending || state.sessionEnding }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("设置")
                    .font(.system(size: 22, weight: .bold))
                Text("版本 \(ProductInfo.version)（build \(ProductInfo.build)）· 发布时间 \(ProductInfo.releaseDate)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                V31Card("API") {
                    HStack(spacing: 8) {
                        Text("服务商")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 88, alignment: .leading)
                        Text("阿里云百炼（DashScope）")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(state.apiKeyConfigured ? V31Theme.accent : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(state.apiKeyConfigured ? "已配置 · \(state.apiKeySource)" : "未配置")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("API Key")
                            .font(.system(size: 12, weight: .semibold))
                        SecureField(state.apiKeyConfigured ? "留空则保持当前 Key" : "填写你的百炼 API Key（sk-…）", text: $state.keyDraft)
                            .textFieldStyle(.roundedBorder)
                        Text("保存后写入本机 Keychain，只在本机使用；本项目不内置任何 API Key。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("接口 Host（可选）")
                            .font(.system(size: 12, weight: .semibold))
                        TextField("dashscope.aliyuncs.com", text: $state.hostDraft)
                            .textFieldStyle(.roundedBorder)
                        Text("只用主机名，不含 https:// 与路径。保持默认即可；自建代理可填代理主机。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("ASR 模型")
                                .font(.system(size: 12, weight: .semibold))
                            TextField(V31SettingsStore.defaultASR, text: $state.asrDraft)
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("翻译模型")
                                .font(.system(size: 12, weight: .semibold))
                            TextField(V31SettingsStore.defaultMT, text: $state.mtDraft)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    if busy {
                        V31NoticeBanner(text: "同传进行中。结束同传后再保存 API 设置。", tone: .orange)
                    }
                    if !state.settingsNotice.isEmpty {
                        Text(state.settingsNotice)
                            .font(.system(size: 11.5))
                            .foregroundStyle(state.settingsNotice.contains("失败") || state.settingsNotice.contains("格式") ? .red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !state.apiTestResult.isEmpty {
                        Text(state.apiTestResult)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        Button("保存并应用") {
                            if app.v31SaveAPISettings(keyDraft: state.keyDraft, host: state.hostDraft, asr: state.asrDraft, mt: state.mtDraft) {
                                state.keyDraft = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                        .accessibilityLabel("保存并应用 API 设置")
                        Button("测试翻译接口") {
                            app.v31TestAPIConnection(keyDraft: state.keyDraft, host: state.hostDraft, asr: state.asrDraft, mt: state.mtDraft)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!state.apiKeyConfigured && state.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("测试翻译接口")
                        Spacer()
                    }
                    Text("“测试翻译接口”只验证 Key 与翻译模型；识别模型在开始同传后由本地服务验证。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text("未接入官方额度；单场沿用 v30 内部预算 24 小时（不会自动停）。实际可用性与费用由你的 API 账户决定。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                V31Card("音频") {
                    V31AudioControls(state: state, app: app)
                    Text("可在同传进行中直接切换音源、麦克风与外放防重复；无需结束当前会话。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                V31Card("字幕与显示") {
                    HStack(spacing: 10) {
                        Text("字幕字号")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Button("A−") { app.fontMinus() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Text("\(Int(state.fontSize))")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 28)
                        Button("A+") { app.fontPlus() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Spacer()
                    }
                    Toggle("显示悬浮字幕", isOn: Binding(
                        get: { state.showFloating },
                        set: { app.v31SetFloating($0) }
                    ))
                    .toggleStyle(.switch)
                    Text("悬浮字幕窗始终置顶；可在主窗口和悬浮字幕之间切换查看。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                V31Card("会话与存储") {
                    HStack(alignment: .firstTextBaseline) {
                        Text("会话目录")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 88, alignment: .leading)
                        Text(ProductSession.sessionsRoot)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    Text("历史只保存原文/译文文字（session_transcript*.json），不保存音频。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("打开会话文件夹") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: ProductSession.sessionsRoot))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                V31Card("项目声明") {
                    V31StatementItem(
                        title: "项目目标",
                        text: "把电脑正在播放的会议、视频声音与近端麦克风语音分别采集，实时生成双语字幕和可回溯的文字记录，用于线上会议、远程沟通和现场交流中的听写与翻译。"
                    )
                    Divider()
                    V31StatementItem(
                        title: "开源来源",
                        text: "界面布局、交互流程与设置项设计参考了 Luna Translator（VUI Labs，Apache-2.0 开源社区版）。本软件没有复制 Luna 的源代码，也没有整包使用其 Web 客户端、Go 后端或 macOS 客户端，只参考了界面与交互设计。"
                    )
                    Divider()
                    V31StatementItem(
                        title: "功能取舍",
                        text: "Luna 中的视觉翻译、译音/声音克隆、账号/额度、会议房间/分享、直播字幕/OBS、热词等功能，本软件没有采用，因为当前的会议同传场景不需要。本软件聚焦系统音频/麦克风双路采集、实时转写与翻译、会话历史和悬浮字幕。"
                    )
                }

                V31Card("关于") {
                    Text("凯总同传 v\(ProductInfo.version)（build \(ProductInfo.build)）")
                        .font(.system(size: 13, weight: .semibold))
                    Text("发布日期：\(ProductInfo.releaseDate)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text("使用你自己的 API Key；无官方账号、无官方额度、无会议房间服务。本项目不内置任何 API Key，也不接入 Luna 官方托管账号或额度。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("应用内嵌 Python 3.12 与 NumPy 2.6 运行时；组件许可与归属见上述说明文件。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        if let projectLicense = Bundle.main.url(forResource: "LICENSE", withExtension: nil) {
                            Button("项目许可（Apache-2.0）") {
                                NSWorkspace.shared.open(projectLicense)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let notice = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") {
                            Button("许可与归属说明") {
                                NSWorkspace.shared.open(notice)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if let license = Bundle.main.url(forResource: "Luna-Translator-LICENSE", withExtension: "txt", subdirectory: "licenses") {
                            Button("Apache-2.0 许可全文") {
                                NSWorkspace.shared.open(license)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 24)
            .frame(maxWidth: 880, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            state.loadSettingsDraftsIfNeeded()
            state.refreshAPIState()
        }
    }
}

// MARK: - API probe

enum V31BailianProbe {
    static func extractText(_ obj: Any?) -> String {
        guard let o = obj as? [String: Any] else { return "" }
        if let output = o["output"] as? [String: Any] {
            if let choices = output["choices"] as? [[String: Any]], let first = choices.first {
                if let msg = first["message"] as? [String: Any], let c = msg["content"] as? String, !c.isEmpty { return c }
                if let delta = first["delta"] as? [String: Any], let c = delta["content"] as? String, !c.isEmpty { return c }
                if let t = first["text"] as? String, !t.isEmpty { return t }
            }
            if let t = output["text"] as? String, !t.isEmpty { return t }
        }
        if let choices = o["choices"] as? [[String: Any]], let first = choices.first {
            if let delta = first["delta"] as? [String: Any], let c = delta["content"] as? String, !c.isEmpty { return c }
            if let msg = first["message"] as? [String: Any], let c = msg["content"] as? String, !c.isEmpty { return c }
        }
        return ""
    }

    /// Blocking probe (run off the main thread). Returns a short user-facing line; never includes the key.
    static func test(key: String, host: String, model: String) -> String {
        let urlString = "https://\(host)/api/v1/services/aigc/text-generation/generation"
        guard let url = URL(string: urlString) else { return "连接失败：Host 格式不对" }
        let body: [String: Any] = [
            "model": model,
            "input": ["messages": [["role": "user", "content": "Hello"]]],
            "parameters": [
                "result_format": "message",
                "incremental_output": true,
                "translation_options": ["source_lang": "auto", "target_lang": "Chinese"]
            ]
        ]
        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else { return "连接失败：请求构造失败" }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("enable", forHTTPHeaderField: "X-DashScope-SSE")
        req.httpBody = httpBody
        let semaphore = DispatchSemaphore(value: 0)
        var message = "连接超时"
        URLSession.shared.dataTask(with: req) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                message = "连接失败：\(error.localizedDescription)"
                return
            }
            guard let http = response as? HTTPURLResponse else {
                message = "连接失败：没有响应"
                return
            }
            guard http.statusCode == 200 else {
                message = "连接失败：HTTP \(http.statusCode)"
                return
            }
            guard let data, let text = String(data: data, encoding: .utf8) else {
                message = "连接失败：响应为空"
                return
            }
            var found = false
            if text.contains("data:") {
                for line in text.split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("data:") else { continue }
                    let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                    if payload == "[DONE]" { continue }
                    if let data = payload.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data),
                       !extractText(obj).isEmpty {
                        found = true
                        break
                    }
                }
            } else if let data = text.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data),
                      !extractText(obj).isEmpty {
                found = true
            }
            message = found ? "连接成功：Key 与翻译模型可用" : "已连接，但没有返回译文（请检查模型名）"
        }.resume()
        if semaphore.wait(timeout: .now() + 35) == .timedOut { return "连接超时" }
        return message
    }
}

// MARK: - AppDelegate v31 bridges

extension AppDelegate {
    @objc func showVersionInfo() {
        let alert = NSAlert()
        alert.messageText = "凯总同传"
        alert.informativeText = "版本：\(ProductInfo.version)（build \(ProductInfo.build)）\n发布日期：\(ProductInfo.releaseDate)\n开源许可：Apache-2.0"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc func v31OpenSettingsFromMenu() {
        v31ShowSettings()
    }

    func v31ShowSettings() {
        _ = ensureMainWindow(orderFront: true)
        NSApp.activate(ignoringOtherApps: true)
        uiState.page = .settings
        uiState.refreshAPIState()
    }

    func v31SelectCaptureMode(_ mode: CaptureStartMode) {
        let st = CapturePath.shared.status
        guard !uiState.sessionEnding else { return }
        if st == .running {
            if let err = CapturePath.shared.switchCaptureMode(mode) {
                uiState.audioNotice = err
                appendAppLog("v1.0 live capture mode switch failed to=\(mode.rawValue) error=\(err)")
                refreshUserFacingStatus()
                return
            }
            captureMode = mode
            uiState.captureMode = mode
            AudioSettings.setDefaultSourceMode(mode)
            uiState.audioNotice = ""
            recordUIAction("capture_mode_live", mode.rawValue)
            appendAppLog("v1.0 live capture mode switched \(mode.rawValue) mic_device=\(CapturePath.shared.micDeviceName) speaker_guard=\(CapturePath.shared.speakerGuardActive)")
            syncCaptureControl()
            refreshUserFacingStatus()
            return
        }
        guard st != .starting && st != .stopping else { return }
        captureMode = mode
        CapturePath.shared.preferredStartMode = mode
        uiState.captureMode = mode
        AudioSettings.setDefaultSourceMode(mode)
        recordUIAction("capture_mode", mode.rawValue)
        appendAppLog("v1.0 capture mode selected \(mode.rawValue) plan=\(CapturePath.startPlan(for: mode).deviceAPINames) mic_device=\(AudioDeviceCatalog.resolvedInputName()) speaker_guard=\(AudioSettings.externalSpeakerGuardEnabled)")
        syncCaptureControl()
        refreshUserFacingStatus()
    }

    func v31SelectAudioInputDevice(_ uid: String) {
        AudioSettings.setInputDeviceUID(uid)
        uiState.selectedInputUID = AudioSettings.inputDeviceUID
        uiState.audioNotice = ""
        appendAppLog("v1.0 audio input selected uid=\(uid.isEmpty ? "follow-default" : uid) resolved=\(AudioDeviceCatalog.resolvedInputName()) mic_active=\(CapturePath.shared.micPathActive)")
        if let err = CapturePath.shared.restartMicPathForSettingsChange() {
            uiState.audioNotice = err
            appendAppLog("v1.0 audio input switch failed: \(err)")
        }
        uiState.refreshAudioDevices()
        refreshUserFacingStatus()
    }

    func v31SetExternalSpeakerGuard(_ enabled: Bool) {
        AudioSettings.setExternalSpeakerGuardEnabled(enabled)
        uiState.speakerGuard = enabled
        CapturePath.shared.setExternalSpeakerGuardEnabled(enabled)
        uiState.audioNotice = ""
        appendAppLog("v1.0 external speaker guard=\(enabled) mic_active=\(CapturePath.shared.micPathActive)")
        uiState.refreshAudioDevices()
        refreshUserFacingStatus()
    }

    func v31RefreshAudioDevices() {
        uiState.audioNotice = ""
        uiState.refreshAudioDevices()
        appendAppLog("v1.0 audio devices refreshed count=\(uiState.inputDevices.count) default=\(uiState.defaultInputName)")
    }

    func v31StartCapture(mode: CaptureStartMode) {
        guard CapturePath.shared.status != .running else { return }
        guard V31SettingsStore.isConfigured else {
            setOperationalStatus("状态：尚未配置 API Key，无法开始。请在「设置 → API」中填写。")
            return
        }
        v31SelectCaptureMode(mode)
        captureToggleTapped()
    }

    func v31StopCapture() {
        guard CapturePath.shared.status == .running || CapturePath.shared.status == .starting else { return }
        uiState.sessionEnding = true
        uiState.sessionEnded = false
        captureStop()
    }

    /// One finished session is saved; start a fresh session directory + worker, then
    /// auto-start the requested input mode once the worker reports ready.
    func v31StartNewSession(mode: CaptureStartMode) {
        guard uiState.sessionEnded, !uiState.sessionEnding, !uiState.pending else { return }
        guard V31SettingsStore.isConfigured else {
            setOperationalStatus("状态：尚未配置 API Key，无法开始新会话。请在「设置 → API」中填写。")
            return
        }
        let st = CapturePath.shared.status
        guard st != .running && st != .starting && st != .stopping else { return }
        client?.close(); client = nil
        liveClient?.close(); liveClient = nil
        workerReady = false
        uiState.workerReady = false
        ProductSession.stopOwnedWorker(sessionDir: exportDir)
        utterances.removeAll(); submits.removeAll(); protocolTraces.removeAll(); lifecycleRecords.removeAll()
        receivedDone = false
        waitingForTail = false
        textPersistArmed = false
        lastSaveCompleteness = .none
        lastPersistError = ""
        firstSuccessDeadline = nil
        cancelAutoStop()
        uiState.rows = []
        uiState.sessionEnded = false
        uiState.sessionEnding = false
        uiState.sessionStartedAt = nil
        uiState.sessionEnded = false
        do {
            let pair = try ProductSession.prepareOpenSession()
            exportDir = pair.dir
            sessionId = pair.sid
            productOwnedSession = true
            submitLogPath = (pair.dir as NSString).appendingPathComponent("ui_submit.jsonl")
            sessionExportPath = (pair.dir as NSString).appendingPathComponent("session_transcript.txt")
            diagnosticExportPath = ""
            let appLog = (pair.dir as NSString).appendingPathComponent("logs/app.log")
            FileManager.default.createFile(atPath: appLog, contents: nil)
            setenv("SIMINT_APP_LOG", appLog, 1)
            appendAppLog("v1.0 new session prepared export=\(pair.dir) session=\(pair.sid)")
            if let err = CapturePath.shared.configureSessionBudget(exportDir: exportDir, sessionId: sessionId, limitS: effectiveBudgetLimitS()) {
                appendAppLog("v1.0 new session budget bind issue: \(err)")
            }
        } catch {
            appendAppLog("v1.0 new session prepare failed: \(error.localizedDescription)")
            setOperationalStatus("状态：新会话创建失败：\(error.localizedDescription)")
            return
        }
        v31PendingNewSessionStartMode = mode
        setOperationalStatus("状态：新会话已创建，正在准备本地服务…")
        v31StartWorkerForCurrentSession()
        connectWorker()
    }

    func v31SaveSessionFromUI() {
        saveSessionClicked()
    }

    func v31SetFloating(_ visible: Bool) {
        if visible {
            _ = ensureFloatPanel(orderFront: true)
            floatPanel?.orderFront(nil)
            viewMode = "both"
        } else {
            floatPanel?.orderOut(nil)
            viewMode = "full"
        }
        uiState.showFloating = floatPanel?.isVisible ?? false
        appendAppLog("v1.0 floating subtitles \(visible ? "shown" : "hidden")")
        syncCaptureControl()
        refreshText()
    }

    /// Starts the owned worker for the current product session. Reused at launch and after API settings changes.
    func v31StartWorkerForCurrentSession() {
        guard productOwnedSession, let proto = ProductSession.prototypeRoot(fromAppBundle: Bundle.main.bundlePath) else {
            appendAppLog("v1.0 owned worker not started: product session/prototype root missing")
            return
        }
        let worker = (proto as NSString).appendingPathComponent("worker/simint_worker.py")
        do {
            try ProductSession.startOwnedWorker(sessionDir: exportDir, workerScript: worker, eventPort: workerPort, livePort: livePort)
            appendAppLog("v1.0 started owned worker pid=\(ProductSession.ownedWorkerPid) script=\(worker)")
            connectTimeout = max(connectTimeout, 120)
            if let ports = ProductSession.waitForPublishedPorts(sessionDir: exportDir, timeoutS: 20) {
                workerPort = ports.event
                livePort = ports.live
                appendAppLog("v1.0 owned worker published event=\(workerPort) live=\(livePort)")
            } else {
                appendAppLog("v1.0 owned worker port files not published within 20s; connecting to defaults event=\(workerPort) live=\(livePort)")
            }
        } catch {
            appendAppLog("v1.0 owned worker start failed: \(error.localizedDescription)")
        }
    }

    func v31RestartWorker() {
        let st = CapturePath.shared.status
        guard st != .running && st != .starting && st != .stopping else {
            appendAppLog("v1.0 worker restart refused: capture is active")
            return
        }
        appendAppLog("v1.0 worker restart for API settings")
        client?.close(); client = nil
        liveClient?.close(); liveClient = nil
        workerReady = false
        uiState.workerReady = false
        ProductSession.stopOwnedWorker(sessionDir: exportDir)
        if !exportDir.isEmpty {
            for f in ["event.port", "live.port"] {
                let p = ((exportDir as NSString).appendingPathComponent("run") as NSString).appendingPathComponent(f)
                try? FileManager.default.removeItem(atPath: p)
            }
        }
        v31StartWorkerForCurrentSession()
        connectWorker()
    }

    @discardableResult
    func v31SaveAPISettings(keyDraft: String, host: String, asr: String, mt: String) -> Bool {
        let st = CapturePath.shared.status
        guard st != .running && st != .starting && st != .stopping else {
            uiState.settingsNotice = "同传进行中，请先结束再保存设置。"
            return false
        }
        guard !uiState.sessionEnding else {
            uiState.settingsNotice = "正在保存会话，请稍后再试。"
            return false
        }
        let newKey = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !newKey.isEmpty {
            guard V31SettingsStore.isValidKey(newKey) else {
                uiState.settingsNotice = "Key 格式看起来不对：通常以 sk- 开头且不少于 20 个字符。"
                return false
            }
            guard V31SettingsStore.saveKeychainKey(newKey) else {
                uiState.settingsNotice = "写入本机 Keychain 失败，请稍后重试。"
                return false
            }
        }
        let hostNormalized = V31SettingsStore.normalizeHost(host)
        if hostNormalized.isEmpty || hostNormalized.contains(" ") || hostNormalized.contains("://") {
            uiState.settingsNotice = "Host 格式不对：请只填写主机名（如 dashscope.aliyuncs.com）。"
            return false
        }
        V31SettingsStore.saveConfig(host: hostNormalized, asr: asr, mt: mt)
        V31SettingsStore.applyEnvironment()
        uiState.refreshAPIState()
        appendAppLog("v1.0 API settings saved keyChanged=\(!newKey.isEmpty) keySource=\(V31SettingsStore.keySourceLabel()) host=\(hostNormalized) asr=\(asr) mt=\(mt)")
        if uiState.sessionEnded {
            uiState.settingsNotice = "已保存；点击「开始新会话」时生效。"
            return true
        }
        uiState.settingsNotice = "已保存到本机，正在重启本地服务并重新连接…"
        v31RestartWorker()
        return true
    }

    func v31TestAPIConnection(keyDraft: String, host: String, asr: String, mt: String) {
        let draftKey = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = draftKey.isEmpty ? V31SettingsStore.activeKey() : draftKey
        guard let key, V31SettingsStore.isValidKey(key) else {
            uiState.apiTestResult = "未配置有效的 API Key"
            return
        }
        let h = V31SettingsStore.normalizeHost(host.isEmpty ? V31SettingsStore.currentConfig().host : host)
        guard !h.isEmpty else {
            uiState.apiTestResult = "Host 为空"
            return
        }
        let m = mt.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = m.isEmpty ? V31SettingsStore.currentConfig().mt : m
        uiState.apiTestResult = "正在测试翻译接口…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = V31BailianProbe.test(key: key, host: h, model: model)
            DispatchQueue.main.async {
                self?.uiState.apiTestResult = result
            }
        }
    }
}
