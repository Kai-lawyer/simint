import Foundation
import CoreAudio
import AVFoundation

enum CaptureStartMode: String {
    case nearendOnly = "nearend_only"
    case systemOnly = "system_only"
    case both = "both"
    static func parse(_ raw: String) -> CaptureStartMode? {
        CaptureStartMode(rawValue: raw)
    }
}

/// One CoreAudio input device the user can choose for the near-end microphone path.
struct AudioInputDevice: Identifiable, Equatable {
    let uid: String
    let name: String
    let deviceID: AudioDeviceID
    let inputChannels: Int
    let isDefault: Bool

    var id: String { uid }
    var displayName: String { isDefault ? "\(name)（系统默认）" : name }
}

/// Audio preferences persisted per Mac (UserDefaults only; no audio or secrets).
enum AudioSettings {
    static let inputUIDKey = "v31.audioInputUID"
    static let speakerGuardKey = "v31.externalSpeakerGuard"
    static let sourceModeKey = "v31.defaultSourceMode"

    private static var d: UserDefaults { UserDefaults.standard }

    /// Empty string means "follow the macOS default input device".
    static var inputDeviceUID: String {
        (d.string(forKey: inputUIDKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setInputDeviceUID(_ uid: String) {
        let v = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { d.removeObject(forKey: inputUIDKey) } else { d.set(v, forKey: inputUIDKey) }
    }

    /// "外放防重复": while system audio is active, pause the near-end mic so speaker
    /// output is not transcribed a second time. No explicit setting => auto mode keyed
    /// to the current default output device (built-in/HDMI/DisplayPort/AirPlay = 外放).
    static var externalSpeakerGuardExplicit: Bool? {
        guard d.object(forKey: speakerGuardKey) != nil else { return nil }
        return d.bool(forKey: speakerGuardKey)
    }

    static var externalSpeakerGuardEnabled: Bool {
        if let explicit = externalSpeakerGuardExplicit { return explicit }
        return AudioDeviceCatalog.defaultOutputIsLikelySpeaker()
    }

    /// Stores an explicit user choice; pass nil in tests to fall back to auto mode.
    static func setExternalSpeakerGuardEnabled(_ enabled: Bool?) {
        if let enabled { d.set(enabled, forKey: speakerGuardKey) } else { d.removeObject(forKey: speakerGuardKey) }
    }

    static var defaultSourceMode: CaptureStartMode {
        guard let raw = d.string(forKey: sourceModeKey), let mode = CaptureStartMode(rawValue: raw) else {
            return .both
        }
        return mode
    }

    static func setDefaultSourceMode(_ mode: CaptureStartMode) {
        d.set(mode.rawValue, forKey: sourceModeKey)
    }
}

/// CoreAudio device discovery + default-device resolution. Read-only: never changes system settings.
enum AudioDeviceCatalog {
    static let devicesChangedNotification = Notification.Name("SimIntAudioDevicesChanged")

    private static func propertyAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = propertyAddress(selector)
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        let text = value as String
        return text.isEmpty ? nil : text
    }

    private static func uint32Property(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = propertyAddress(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func inputChannelCount(_ id: AudioObjectID) -> Int {
        var address = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    static func isAlive(_ id: AudioDeviceID) -> Bool {
        guard id != kAudioObjectUnknown else { return false }
        return (uint32Property(id, kAudioDevicePropertyDeviceIsAlive) ?? 0) != 0
    }

    static func allInputDevices() -> [AudioInputDevice] {
        var address = propertyAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size
        ) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address, 0, nil, &size, &ids
        ) == noErr else { return [] }

        let defaultID = defaultInputDeviceID()
        var out: [AudioInputDevice] = []
        for id in ids {
            guard isAlive(id) else { continue }
            let channels = inputChannelCount(id)
            guard channels > 0 else { continue }
            let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) ?? "device-\(id)"
            let name = stringProperty(id, kAudioObjectPropertyName) ?? "未命名输入设备"
            out.append(AudioInputDevice(
                uid: uid,
                name: name,
                deviceID: id,
                inputChannels: channels,
                isDefault: id == defaultID
            ))
        }
        return out.sorted { a, b in
            if a.isDefault != b.isDefault { return a.isDefault }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    static func device(forUID uid: String) -> AudioInputDevice? {
        let wanted = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        return allInputDevices().first { $0.uid == wanted }
    }

    /// The device the mic path will actually open. Missing/disconnected selections fall back
    /// to the macOS default input device instead of silently using nothing.
    static func resolveInputDevice() -> AudioInputDevice? {
        if let selected = device(forUID: AudioSettings.inputDeviceUID) { return selected }
        guard let defaultID = defaultInputDeviceID() else { return nil }
        return allInputDevices().first { $0.deviceID == defaultID }
    }

    static func defaultInputName() -> String {
        guard let id = defaultInputDeviceID() else { return "无可用输入设备" }
        return stringProperty(id, kAudioObjectPropertyName) ?? "未命名输入设备"
    }

    static func resolvedInputName() -> String {
        resolveInputDevice()?.name ?? defaultInputName()
    }

    // MARK: - Default output (used only to choose a sensible 外放防重复 default)

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    static func defaultOutputName() -> String {
        guard let id = defaultOutputDeviceID() else { return "无可用输出设备" }
        return stringProperty(id, kAudioObjectPropertyName) ?? "未命名输出设备"
    }

    static func defaultOutputTransport() -> UInt32? {
        guard let id = defaultOutputDeviceID() else { return nil }
        return uint32Property(id, kAudioDevicePropertyTransportType)
    }

    /// Built-in speakers, monitor speakers over HDMI/DisplayPort, and AirPlay targets are
    /// treated as 外放 by default. USB/Bluetooth output is ambiguous (often a headset),
    /// so it defaults to off; the user can still enable the guard manually.
    static func defaultOutputIsLikelySpeaker() -> Bool {
        let lower = defaultOutputName().lowercased()
        let headsetHints = ["headphone", "headset", "earphone", "earbud", "airpods", "耳机", "耳麦"]
        if headsetHints.contains(where: { lower.contains($0) }) { return false }
        let speakerHints = ["speaker", "soundbar", "扬声器", "音箱", "喇叭"]
        if speakerHints.contains(where: { lower.contains($0) }) { return true }
        guard let t = defaultOutputTransport() else { return false }
        switch t {
        case kAudioDeviceTransportTypeBuiltIn,
             kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeAirPlay:
            return true
        default:
            return false
        }
    }

    static func defaultOutputDescription() -> String {
        let name = defaultOutputName()
        return defaultOutputIsLikelySpeaker() ? "\(name)（外放）" : "\(name)（耳机或其他输出）"
    }
}
