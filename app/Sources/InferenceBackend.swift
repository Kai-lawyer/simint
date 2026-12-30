import Foundation
import AppKit

/// v31: local model is still not started. The API is Aliyun Bailian (or a
/// user-configured compatible host). The v31 UI can store the key in the local
/// Keychain and inject it into the process environment for the worker; the key is
/// never logged, shown, or written into session output by this type.
enum InferenceBackend: String {
    case api = "api"

    var menuTitle: String { "阿里云百炼" }

    static let unconfiguredAPIMessage = "未配置 API Key。请在「设置 → API」中填写阿里云百炼的 Key。不会出假字，也不会改用本机模型。"
    static let configuredAPIMessage = "已选择阿里云百炼。会议音频将发送到阿里云北京（或你在设置中指定的 Host）。"
    static let failedAPIMessage = "已选阿里云百炼，但接通失败。请检查 Key、模型与网络；不会出假字，也不会改用本机模型。"
    static let configHelpMessage = "可在「设置 → API」中填写 Key（保存到本机 Keychain，也支持本机环境变量）。地域默认北京；当前支持阿里云百炼及兼容 Host。"

    /// Presence-only check. Never logs or returns the secret value.
    static var dashscopeKeyConfigured: Bool {
        guard let k = ProcessInfo.processInfo.environment["DASHSCOPE_API_KEY"] else { return false }
        return k.hasPrefix("sk-") && k.count >= 20
    }
}

enum InferenceBackendIO {
    static func filePath(sessionDir: String) -> String {
        (sessionDir as NSString).appendingPathComponent("run/inference_backend.txt")
    }

    static func write(backend: InferenceBackend, sessionDir: String) {
        guard !sessionDir.isEmpty else { return }
        let path = filePath(sessionDir: sessionDir)
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? (backend.rawValue + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}
