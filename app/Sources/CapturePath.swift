import Foundation
import AVFoundation
import AVFAudio
import ScreenCaptureKit
import CoreMedia
import CoreAudio
import Darwin

/// Dual-path in-memory capture. Default off.
/// This type contains real AVAudioEngine + ScreenCaptureKit code.
/// The API-touching start path must not run in this assignment:
/// start() is not invoked by the regression, and an interlock refuses
/// before any AV/SCK call unless SIMINT_ALLOW_CAPTURE=1 (not set this round).
enum CaptureSource: String {
    case nearendMic = "nearend-mic"
    case systemAudio = "system-audio"
}

enum CapturePathStatus: String {
    case idleOff = "idle_off"
    case starting = "starting"
    case running = "running"
    case stopping = "stopping"
    case stopped = "stopped"
    case failed = "failed"
}

/// Shared plan used by performStart, the UI/CLI entry, and no-device verification.
/// startNearend/startSystem are the only device branches; both false is impossible for the three public modes.
struct CaptureStartPlan: Equatable {
    let mode: CaptureStartMode
    let startNearend: Bool
    let startSystem: Bool
    var deviceAPINames: [String] {
        var n: [String] = []
        if startNearend { n.append("AVAudioEngine.inputNode") }
        if startSystem { n.append("ScreenCaptureKit.SCShareableContent") }
        return n
    }
    func asRecord() -> [String: Any] {
        [
            "mode": mode.rawValue,
            "would_start_nearend": startNearend,
            "would_start_system": startSystem,
            "device_apis": deviceAPINames,
            "note": "Plan shared with performStart. This record is not a device start."
        ]
    }
}

/// Clocked chunk stored only in memory. Never written to a URL or log as samples.
struct PCMChunk {
    let relTimeS: Double
    let hostTimeNs: UInt64
    let samples: [Int16]
    var tGenerateHostNs: UInt64
    var tEnterRingHostNs: UInt64
    var tExitRingHostNs: UInt64
    var tSendHostNs: UInt64
    var utteranceId: String
    var sourceTag: String
    var nSamples: Int { samples.count }
    var durationS: Double { Double(samples.count) / 16000.0 }
}

struct RingMeta: Equatable {
    var nSamples: Int
    var nChunks: Int
    var droppedOldest: Int
    var appended: Int
    var firstRelTimeS: Double?
    var lastRelTimeS: Double?
    var durationHeldS: Double
}

/// Bounded 16 kHz mono Int16 ring. Memory only: no URL, no file, no dump.
/// Each chunk keeps a unified monotonic clock and can be read back.
final class MemoryPCMRing: @unchecked Sendable {
    let sourceTag: String
    let sampleRate: Int = 16000
    let maxSeconds: Double
    private let lock = NSLock()
    private var chunks: [PCMChunk] = []
    private var totalSamples: Int = 0
    private var nextUnread: Int = 0
    private(set) var droppedOldest: Int = 0
    private(set) var appended: Int = 0

    init(source: CaptureSource, maxSeconds: Double = 60) {
        self.sourceTag = source.rawValue
        self.maxSeconds = maxSeconds
    }

    init(sourceTag: String, maxSeconds: Double = 60) {
        self.sourceTag = sourceTag
        self.maxSeconds = maxSeconds
    }

    var maxSamples: Int { Int(maxSeconds * Double(sampleRate)) }

    func append(_ chunk: [Int16], relTimeS: Double, hostTimeNs: UInt64, tGenerateHostNs: UInt64 = 0, utteranceId: String = "") {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        chunks.append(PCMChunk(
            relTimeS: relTimeS,
            hostTimeNs: hostTimeNs,
            samples: chunk,
            tGenerateHostNs: tGenerateHostNs == 0 ? now : tGenerateHostNs,
            tEnterRingHostNs: now,
            tExitRingHostNs: 0,
            tSendHostNs: 0,
            utteranceId: utteranceId,
            sourceTag: self.sourceTag
        ))
        appended += chunk.count
        totalSamples += chunk.count
        while totalSamples > maxSamples, !chunks.isEmpty {
            let gone = chunks.removeFirst()
            totalSamples -= gone.nSamples
            droppedOldest += gone.nSamples
            if nextUnread > 0 { nextUnread -= 1 }
        }
        if nextUnread < 0 { nextUnread = 0 }
    }

    func readAllChunks() -> [PCMChunk] {
        lock.lock(); defer { lock.unlock() }
        nextUnread = chunks.count
        return chunks
    }

    func readNewChunks() -> [PCMChunk] {
        lock.lock(); defer { lock.unlock() }
        guard nextUnread < chunks.count else { return [] }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var out: [PCMChunk] = []
        for i in nextUnread..<chunks.count {
            var c = chunks[i]
            c.tExitRingHostNs = now
            chunks[i] = c
            out.append(c)
        }
        nextUnread = chunks.count
        return out
    }

    func snapshotCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return totalSamples
    }

    /// Samples not yet read by the pump. Distinct from appended totals.
    func unreadSampleCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard nextUnread < chunks.count else { return 0 }
        var n = 0
        for i in nextUnread..<chunks.count { n += chunks[i].nSamples }
        return n
    }

    func snapshotMeta() -> RingMeta {
        lock.lock(); defer { lock.unlock() }
        return RingMeta(
            nSamples: totalSamples,
            nChunks: chunks.count,
            droppedOldest: droppedOldest,
            appended: appended,
            firstRelTimeS: chunks.first?.relTimeS,
            lastRelTimeS: chunks.last.map { $0.relTimeS + $0.durationS },
            durationHeldS: Double(totalSamples) / Double(sampleRate)
        )
    }

    func discardAll() {
        lock.lock()
        chunks.removeAll(keepingCapacity: false)
        totalSamples = 0
        nextUnread = 0
        appended = 0
        droppedOldest = 0
        lock.unlock()
    }
}

/// Shared monotonic clock for both paths. Created at a future authorized start, not at launch.
final class UnifiedClock {
    let t0HostNs: UInt64
    let t0WallUnix: TimeInterval

    init() {
        t0HostNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        t0WallUnix = Date().timeIntervalSince1970
    }

    func nowHostNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    func relSeconds(hostNs: UInt64) -> Double {
        Double(hostNs &- t0HostNs) / 1_000_000_000.0
    }
}

/// Linear resample to 16 kHz mono Int16. No third-party resample library.
enum PCMConvertEmptyReason: String {
    case no_format
    case no_asbd
    case abl_size_status
    case abl_copy_status
    case no_block_buf
    case frames_le_0
    case nil_mdata
    case bad_src_rate
    case unsupported_format
    case bounds_failed
}

/// Self-test injection only. Production always leaves this reset.
/// Injected paths are labeled in the self-test report and are not real SCK evidence.
enum PCMConvertTestHook {
    static var enabled = false
    static var forceNoFormat = false
    static var forceNoASBD = false
    static var forceSizingStatus: OSStatus? = nil
    static var forceSizingNeeded: Int? = nil
    static var forceCopyStatus: OSStatus? = nil
    static var forceNilBlockBuffer = false
    static var forceNilMData = false
    static var forceFrames: Int? = nil
    static func reset() {
        enabled = false
        forceNoFormat = false
        forceNoASBD = false
        forceSizingStatus = nil
        forceSizingNeeded = nil
        forceCopyStatus = nil
        forceNilBlockBuffer = false
        forceNilMData = false
        forceFrames = nil
    }
}

enum PCMConvert {
    private static let lock = NSLock()
    private static var _calls = 0
    private static var _outSamples = 0
    private static var _empty = 0
    private static var _errors = 0
    private static var _srcFramesSum = 0
    private static var _emptyReasons: [String: Int] = [:]
    private static var _ablStatusFirst: [String: Int] = [:]
    private static var _ablStatusSecond: [String: Int] = [:]
    private static var _formatIDs: [String: Int] = [:]
    private static var _layoutCounts: [String: Int] = [:]
    private static var _lastMeta: [String: Any] = [:]
    private static var _lastEmptyReason = ""

    static func resetCounters() {
        lock.lock()
        _calls = 0
        _outSamples = 0
        _empty = 0
        _errors = 0
        _srcFramesSum = 0
        _emptyReasons = [:]
        _ablStatusFirst = [:]
        _ablStatusSecond = [:]
        _formatIDs = [:]
        _layoutCounts = [:]
        _lastMeta = [:]
        _lastEmptyReason = ""
        lock.unlock()
        PCMConvertTestHook.reset()
    }

    static func counters() -> (calls: Int, out: Int, empty: Int, errors: Int) {
        lock.lock(); defer { lock.unlock() }
        return (_calls, _outSamples, _empty, _errors)
    }

    /// Counts and format metadata only. Never includes PCM, base64, or raw samples.
    static func classificationRecord() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "schema": "simint_pcmconvert_classification_v1",
            "convert_calls": _calls,
            "convert_output_samples": _outSamples,
            "convert_empty_output": _empty,
            "convert_errors": _errors,
            "src_frames_sum": _srcFramesSum,
            "empty_reasons": _emptyReasons,
            "last_empty_reason": _lastEmptyReason,
            "abl_osstatus_first": _ablStatusFirst,
            "abl_osstatus_second": _ablStatusSecond,
            "format_ids": _formatIDs,
            "layouts": _layoutCounts,
            "last_format_meta": _lastMeta,
            "note": "Aggregate counts and ASBD/ABL metadata only. No PCM, no base64, no raw samples. Classified empty is not unknown. unsupported_format is distinct from measured-zero success."
        ]
    }

    static func noteInMemoryPassthrough(sampleCount: Int) {
        lock.lock()
        _calls += 1
        if sampleCount <= 0 { _empty += 1 } else { _outSamples += sampleCount }
        lock.unlock()
    }

    private static func bump(_ bag: inout [String: Int], _ key: String) {
        bag[key, default: 0] += 1
    }

    private static func statusKey(_ st: OSStatus) -> String { String(st) }

    private static func fourCC(_ id: UInt32) -> String {
        let chars: [UInt8] = [
            UInt8((id >> 24) & 0xff),
            UInt8((id >> 16) & 0xff),
            UInt8((id >> 8) & 0xff),
            UInt8(id & 0xff)
        ]
        if chars.allSatisfy({ $0 >= 32 && $0 < 127 }) {
            return String(bytes: chars, encoding: .ascii) ?? String(id)
        }
        return String(id)
    }

    private static func noteEmpty(_ reason: PCMConvertEmptyReason, incrementError: Bool, meta: [String: Any] = [:]) -> [Int16] {
        lock.lock()
        _calls += 1
        _empty += 1
        if incrementError { _errors += 1 }
        bump(&_emptyReasons, reason.rawValue)
        _lastEmptyReason = reason.rawValue
        if !meta.isEmpty { _lastMeta = meta }
        lock.unlock()
        return []
    }

    private static func noteSuccess(_ samples: [Int16], srcFrames: Int, meta: [String: Any]) -> [Int16] {
        lock.lock()
        _calls += 1
        if samples.isEmpty {
            _empty += 1
            bump(&_emptyReasons, "empty_unclassified")
            _lastEmptyReason = "empty_unclassified"
        } else {
            _outSamples += samples.count
            _srcFramesSum += srcFrames
            _lastEmptyReason = ""
        }
        _lastMeta = meta
        lock.unlock()
        return samples
    }

    private static func recordFirstStatus(_ st: OSStatus) {
        lock.lock(); bump(&_ablStatusFirst, statusKey(st)); lock.unlock()
    }

    private static func recordSecondStatus(_ st: OSStatus) {
        lock.lock(); bump(&_ablStatusSecond, statusKey(st)); lock.unlock()
    }

    private static func recordFormatId(_ id: AudioFormatID, layout: String) {
        lock.lock()
        bump(&_formatIDs, fourCC(id))
        bump(&_layoutCounts, layout)
        lock.unlock()
    }

    static func monoInt16(from buffer: AVAudioPCMBuffer, sourceRate: Double, targetRate: Double = 16000) -> [Int16] {
        let frames = Int(buffer.frameLength)
        guard frames > 0, sourceRate.isFinite, sourceRate > 0 else {
            let reason: PCMConvertEmptyReason = (frames <= 0) ? .frames_le_0 : .bad_src_rate
            return noteEmpty(reason, incrementError: false, meta: ["path": "avaudio", "frames": frames, "src_rate": sourceRate])
        }
        let ch = Int(buffer.format.channelCount)
        var mono = [Float](repeating: 0, count: frames)
        if let f = buffer.floatChannelData {
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<max(ch, 1) { s += f[c][i] }
                mono[i] = s / Float(max(ch, 1))
            }
        } else if let i16 = buffer.int16ChannelData {
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<max(ch, 1) { s += Float(i16[c][i]) / 32768.0 }
                mono[i] = s / Float(max(ch, 1))
            }
        } else {
            return noteEmpty(.unsupported_format, incrementError: false, meta: ["path": "avaudio", "frames": frames])
        }
        return noteSuccess(resample(mono, src: sourceRate, dst: targetRate), srcFrames: frames, meta: ["path": "avaudio", "frames": frames, "src_rate": sourceRate])
    }

    /// System-audio path. Does not add a flags=0 retry: the SDK flag documents
    /// alignment of the sample *data* the API may copy into the retained
    /// CMBlockBuffer, not alignment of the caller-allocated AudioBufferList
    /// struct. A retry would have CMBlockBuffer retain side effects and is not
    /// justified by the public contract or field evidence.
    static func monoInt16(from sampleBuffer: CMSampleBuffer, targetRate: Double = 16000) -> [Int16] {
        if PCMConvertTestHook.enabled && PCMConvertTestHook.forceNoFormat {
            return noteEmpty(.no_format, incrementError: false, meta: ["injected": true])
        }
        guard let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return noteEmpty(.no_format, incrementError: false)
        }
        if PCMConvertTestHook.enabled && PCMConvertTestHook.forceNoASBD {
            return noteEmpty(.no_asbd, incrementError: false, meta: ["injected": true])
        }
        guard let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else {
            return noteEmpty(.no_asbd, incrementError: false)
        }
        let asbd = asbdPtr.pointee
        let srcRate = asbd.mSampleRate
        let ch = Int(asbd.mChannelsPerFrame)
        let formatID = asbd.mFormatID
        let flags = asbd.mFormatFlags
        let bits = Int(asbd.mBitsPerChannel)
        let bytesPerFrameASBD = Int(asbd.mBytesPerFrame)
        let interleaved = (flags & kAudioFormatFlagIsNonInterleaved) == 0
        var meta: [String: Any] = [
            "mSampleRate": srcRate,
            "mChannelsPerFrame": ch,
            "mFormatID": fourCC(formatID),
            "mFormatFlags": Int(flags),
            "mBytesPerFrame": bytesPerFrameASBD,
            "mBitsPerChannel": bits,
            "mFramesPerPacket": Int(asbd.mFramesPerPacket),
            "interleaved": interleaved
        ]
        recordFormatId(formatID, layout: (interleaved ? "interleaved" : "non_interleaved") + "_\(bits)")

        guard srcRate.isFinite, srcRate > 0 else {
            meta["reason_detail"] = "src_rate_not_finite_positive"
            return noteEmpty(.bad_src_rate, incrementError: false, meta: meta)
        }
        guard ch >= 1 else {
            meta["reason_detail"] = "channels_lt_1"
            return noteEmpty(.unsupported_format, incrementError: false, meta: meta)
        }

        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
        let nativeBig = (kAudioFormatFlagsNativeEndian & kAudioFormatFlagIsBigEndian) != 0
        if isBigEndian != nativeBig {
            meta["reason_detail"] = "non_native_endian"
            return noteEmpty(.unsupported_format, incrementError: false, meta: meta)
        }
        if formatID != kAudioFormatLinearPCM {
            meta["reason_detail"] = "format_id_not_lpcm"
            return noteEmpty(.unsupported_format, incrementError: false, meta: meta)
        }
        let sampleKind: String
        let bytesPerSample: Int
        if isFloat && bits == 32 {
            sampleKind = "f32"
            bytesPerSample = 4
        } else if !isFloat && (flags & kAudioFormatFlagIsSignedInteger) != 0 && bits == 16 {
            sampleKind = "i16"
            bytesPerSample = 2
        } else {
            meta["reason_detail"] = "only_lpcm_f32_or_signed_i16_supported"
            return noteEmpty(.unsupported_format, incrementError: false, meta: meta)
        }
        meta["sample_kind"] = sampleKind

        var needed: Int = 0
        var pre = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &needed,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        if PCMConvertTestHook.enabled, let forced = PCMConvertTestHook.forceSizingStatus {
            pre = forced
            meta["sizing_injected"] = true
        }
        if PCMConvertTestHook.enabled, let forcedNeeded = PCMConvertTestHook.forceSizingNeeded {
            needed = forcedNeeded
            meta["needed_injected"] = true
        }
        recordFirstStatus(pre)
        meta["abl_osstatus_first"] = Int(pre)
        meta["needed"] = needed
        // Public header: kCMSampleBufferError_ArrayTooSmall applies when
        // bufferListOut is non-NULL and bufferListSize is insufficient.
        // A sizing call with bufferListOut == nil is allowed; needed may still
        // be filled. Fail closed only when the status is an error AND needed
        // is not a usable positive size.
        if needed <= 0 {
            return noteEmpty(.abl_size_status, incrementError: pre != noErr, meta: meta)
        }
        if pre != noErr && needed <= 0 {
            return noteEmpty(.abl_size_status, incrementError: true, meta: meta)
        }

        let listSize = needed
        meta["listSize"] = listSize
        // 16-byte allocation is hygiene for the ABL *struct*. It is not a claim
        // that UInt8.allocate (alignof 1) produced an unaligned pointer, and
        // the SDK flag does not require the ABL struct itself to be 16-byte
        // aligned. malloc/allocate on this OS commonly returns 16-byte-aligned
        // addresses regardless of the typed alignment.
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: listSize)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuf: CMBlockBuffer?
        var sz = listSize
        var st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &sz,
            bufferListOut: abl,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuf
        )
        if PCMConvertTestHook.enabled, let forced = PCMConvertTestHook.forceCopyStatus {
            st = forced
            meta["copy_injected"] = true
        }
        recordSecondStatus(st)
        meta["abl_osstatus_second"] = Int(st)
        if st != noErr {
            // If the API filled blockBuf on a failing path, ARC releases it
            // when this scope ends. No flags=0 retry (would be a second
            // potentially retained CMBlockBuffer without a contract-backed need).
            return noteEmpty(.abl_copy_status, incrementError: true, meta: meta)
        }
        if PCMConvertTestHook.enabled && PCMConvertTestHook.forceNilBlockBuffer {
            return noteEmpty(.no_block_buf, incrementError: true, meta: ["injected": true].merging(meta) { _, n in n })
        }
        guard let heldBlock = blockBuf else {
            return noteEmpty(.no_block_buf, incrementError: true, meta: meta)
        }
        // heldBlock must stay retained while we read ABL mData pointers.
        // Header: the retained CMBlockBuffer "references (and manages the
        // lifetime of) the data in that AudioBufferList."
        defer { _ = heldBlock }

        var frames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        if PCMConvertTestHook.enabled, let forcedFrames = PCMConvertTestHook.forceFrames {
            frames = forcedFrames
            meta["frames_injected"] = true
        }
        meta["frames"] = frames
        guard frames > 0 else {
            return noteEmpty(.frames_le_0, incrementError: false, meta: meta)
        }

        let ptrs = UnsafeMutableAudioBufferListPointer(abl)
        let nBuf = ptrs.count
        meta["mNumberBuffers"] = nBuf
        if nBuf <= 0 {
            return noteEmpty(.nil_mdata, incrementError: false, meta: meta)
        }

        if PCMConvertTestHook.enabled && PCMConvertTestHook.forceNilMData {
            return noteEmpty(.nil_mdata, incrementError: false, meta: ["injected": true].merging(meta) { _, n in n })
        }

        var mono = [Float](repeating: 0, count: frames)
        if interleaved {
            let buf = ptrs[0]
            guard let mData = buf.mData else {
                return noteEmpty(.nil_mdata, incrementError: false, meta: meta)
            }
            let bytesPerFrame = bytesPerFrameASBD > 0 ? bytesPerFrameASBD : (bytesPerSample * ch)
            let needBytes = frames * bytesPerFrame
            if bytesPerFrame < bytesPerSample * ch || Int(buf.mDataByteSize) < needBytes {
                meta["mDataByteSize"] = Int(buf.mDataByteSize)
                meta["need_bytes"] = needBytes
                return noteEmpty(.bounds_failed, incrementError: true, meta: meta)
            }
            if sampleKind == "f32" {
                let p = mData.assumingMemoryBound(to: Float.self)
                for i in 0..<frames {
                    var s: Float = 0
                    for c in 0..<ch { s += p[i * ch + c] }
                    mono[i] = s / Float(ch)
                }
            } else {
                let p = mData.assumingMemoryBound(to: Int16.self)
                for i in 0..<frames {
                    var s: Float = 0
                    for c in 0..<ch { s += Float(p[i * ch + c]) / 32768.0 }
                    mono[i] = s / Float(ch)
                }
            }
        } else {
            if nBuf < ch {
                meta["reason_detail"] = "nbuf_lt_channels"
                return noteEmpty(.bounds_failed, incrementError: true, meta: meta)
            }
            let needBytes = frames * (bytesPerFrameASBD > 0 ? bytesPerFrameASBD : bytesPerSample)
            var channelPtrs: [UnsafeRawPointer] = []
            channelPtrs.reserveCapacity(ch)
            for c in 0..<ch {
                let buf = ptrs[c]
                guard let mData = buf.mData else {
                    return noteEmpty(.nil_mdata, incrementError: false, meta: meta)
                }
                if Int(buf.mDataByteSize) < needBytes {
                    meta["mDataByteSize"] = Int(buf.mDataByteSize)
                    meta["need_bytes"] = needBytes
                    meta["buffer_index"] = c
                    return noteEmpty(.bounds_failed, incrementError: true, meta: meta)
                }
                channelPtrs.append(UnsafeRawPointer(mData))
            }
            if sampleKind == "f32" {
                for i in 0..<frames {
                    var s: Float = 0
                    for c in 0..<ch {
                        s += channelPtrs[c].assumingMemoryBound(to: Float.self)[i]
                    }
                    mono[i] = s / Float(ch)
                }
            } else {
                for i in 0..<frames {
                    var s: Float = 0
                    for c in 0..<ch {
                        s += Float(channelPtrs[c].assumingMemoryBound(to: Int16.self)[i]) / 32768.0
                    }
                    mono[i] = s / Float(ch)
                }
            }
        }
        return noteSuccess(resample(mono, src: srcRate, dst: targetRate), srcFrames: frames, meta: meta)
    }

    static func resample(_ mono: [Float], src: Double, dst: Double) -> [Int16] {
        if mono.isEmpty { return [] }
        if abs(src - dst) < 0.5 {
            return mono.map { Int16(max(-1, min(1, $0)) * 32767.0) }
        }
        // src is validated finite and > 0 on the CMSampleBuffer path before this
        // call. Keep the same length formula as v13 so fixtures can assert it.
        let outCount = max(1, Int(round(Double(mono.count) * dst / src)))
        var out = [Int16](repeating: 0, count: outCount)
        let ratio = src / dst
        let last = mono.count - 1
        for i in 0..<outCount {
            let x = Double(i) * ratio
            let i0 = Int(x)
            let i1 = min(i0 + 1, last)
            let frac = Float(x - Double(i0))
            let s = mono[min(i0, last)] * (1 - frac) + mono[i1] * frac
            out[i] = Int16(max(-1, min(1, s)) * 32767.0)
        }
        return out
    }
}


struct CaptureRefused: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

final class CapturePath: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = CapturePath()

    private(set) var status: CapturePathStatus = .idleOff
    private(set) var startedThisProcess: Bool = false
    private(set) var lastError: String = ""
    private(set) var interlockBlockedStart: Int = 0

    private var clock: UnifiedClock?
    private var micRing: MemoryPCMRing?
    private var sysRing: MemoryPCMRing?
    private var engine: AVAudioEngine?
    private var stream: SCStream?
    private let audioQueue = DispatchQueue(label: "com.simint.app.capture-audio")
    private let lock = NSLock()
    private(set) var pump: CapturePump?
    var liveClient: LivePCMClient?
    private var ownsLiveClient: Bool = false
    private var syntheticRings: [MemoryPCMRing] = []
    private var pumpSessionId: String = "sess-v6-live"
    private var pumpSourceLabel: String = "capture"
    var transportHost: String = "127.0.0.1"
    var transportPort: UInt16 = 30983
    var transportTimeout: TimeInterval = 8
    private(set) var deviceApiEntered: Bool = false
    private(set) var pumpStarted: Bool = false
    /// Sticky for the current session: survive stop/finish so termination diagnostics stay measured.
    /// Cleared only by resetForIsolatedSelfTest (not by production stop).
    private(set) var pumpStartedThisSession: Bool = false
    private(set) var deviceApiEnteredThisSession: Bool = false
    private(set) var transportObservedThisSession: Bool = false
    var ingestClosed = false
    var ingestStoppedAt: Date?
    private(set) var firstSuccessfulStartAt: Date? = nil
    private var pipelineCounts = PipelineCounters()
    private let countLock = NSLock()
    private(set) var lifecycleLog: [[String: Any]] = []
    /// Test-only: after transport is up, start waits here so stop/quit during .starting can be exercised.
    var startHoldForTest: DispatchSemaphore? = nil
    /// Test-only: after a successful transport, take the production device-stage catch without calling AV/SCK.
    var testDeviceStageFailureMessage: String? = nil
    private var startEpoch: UInt64 = 0
    /// Selected by UI or --capture-mode. start() uses this; default both does not auto-start.
    var preferredStartMode: CaptureStartMode = .both
    /// Actual mode currently capturing; used by mid-session source switching.
    private(set) var activeMode: CaptureStartMode?
    /// Last successful mic engine state (diagnostic/UI only; never contains audio).
    private(set) var micDeviceName: String = ""
    private(set) var speakerGuardActive: Bool = false
    private var lastSystemAudioActivityHostNs: UInt64 = 0
    private var lastNearSpeechHostNs: UInt64 = 0
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    let sessionBudget = SessionBudget()

    func abortInFlightStart() {
        lock.lock()
        startEpoch &+= 1
        let hold = startHoldForTest
        lock.unlock()
        hold?.signal()
    }

    private func waitIfStartHeldForTest() {
        let hold: DispatchSemaphore?
        lock.lock(); hold = startHoldForTest; lock.unlock()
        hold?.wait()
    }

    private func isStartCancelled(_ epoch: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return startEpoch != epoch
    }

    func configureTransport(host: String, port: UInt16, timeout: TimeInterval, sessionId: String) {
        transportHost = host
        transportPort = port
        transportTimeout = timeout
        pumpSessionId = sessionId
        logLife("configure_transport", ["host": host, "port": Int(port), "session_id": sessionId, "device_api_entered": deviceApiEntered, "pump_started": pumpStarted])
    }

    @discardableResult
    func configureSessionBudget(exportDir: String, sessionId: String, limitS: TimeInterval) -> String? {
        let err = sessionBudget.bind(exportDir: exportDir, sessionId: sessionId, limitS: limitS)
        if let stored = sessionBudget.restoreFirstSuccessToCapturePath() {
            lock.lock()
            if firstSuccessfulStartAt == nil { firstSuccessfulStartAt = stored }
            lock.unlock()
        }
        logLife("configure_session_budget", [
            "export_dir": exportDir,
            "session_id": sessionId,
            "limit_s": limitS,
            "bind_error": err ?? "",
            "loaded_from_disk": sessionBudget.loadedFromDisk
        ])
        return err
    }

    func budgetGate() -> StartRequestResult? {
        // Claim exclusive session run-ownership before any pump or device API.
        switch sessionBudget.tryClaimRun() {
        case .allowed:
            return nil
        case .refusedExhausted(_, let reason):
            lastError = reason
            logLife("start_refused_budget_exhausted", ["reason": reason])
            return .refusedBudgetExhausted(reason: reason)
        case .refusedRunHeld(let pid, let reason):
            lastError = reason
            logLife("start_refused_run_held", ["owner_pid": Int(pid), "reason": reason])
            return .refusedRunHeld(reason: reason)
        case .refusedNoExportDir:
            lastError = "export_dir_required_for_session_budget"
            logLife("start_refused_no_export_dir", [:])
            return .refusedNoSessionPrep(reason: "export_dir_required_for_session_budget")
        case .refusedSessionMismatch(let stored):
            lastError = "session_id_mismatch_stored=\(stored)"
            logLife("start_refused_session_mismatch", ["stored_session_id": stored])
            return .refusedNoSessionPrep(reason: "session_id_mismatch_stored=\(stored)")
        case .refusedInvalid(let s):
            lastError = s
            return .failed(s)
        }
    }

    private func logLife(_ step: String, _ extra: [String: Any] = [:]) {
        var rec: [String: Any] = [
            "step": step,
            "cst": CapturePath.cstNow(),
            "device_api_entered": deviceApiEntered,
            "pump_started": pumpStarted,
            "status": status.rawValue
        ]
        for (k,v) in extra { rec[k] = v }
        lifecycleLog.append(rec)
    }

    static func cstNow() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return f.string(from: Date()).replacingOccurrences(of: "GMT+8", with: "CST")
    }

    /// Env interlock: this build will not enter AV/SCK APIs unless the variable is exactly "1".
    /// This round must not set it. Lifting it is not an authorized entry of this assignment.
    static var captureAllowedByInterlock: Bool {
        ProcessInfo.processInfo.environment["SIMINT_ALLOW_CAPTURE"] == "1"
    }

    /// Sole append entry for mic tap, SCK callback, and synthetic 1x feeder.
    /// Must not send, run models, or block on the network.
    func appendFromCaptureCallback(into ring: MemoryPCMRing, samples: [Int16], relTimeS: Double, hostTimeNs: UInt64, tGenerateHostNs: UInt64, utteranceId: String = "") {
        countLock.lock()
        let closed = ingestClosed
        pipelineCounts.callbackInvocations += 1
        if closed {
            if samples.isEmpty {
                pipelineCounts.callbackEmpty += 1
            } else {
                pipelineCounts.lateCallbackSamplesIgnored += samples.count
                pipelineCounts.lateCallbackSamplesIgnoredBySource[ring.sourceTag, default: 0] += samples.count
            }
            countLock.unlock()
            return
        }
        if !samples.isEmpty {
            if ring.sourceTag == CaptureSource.systemAudio.rawValue {
                // Track system-audio activity as the reference for 外放防重复.
                if UtteranceSegmenter.rms(samples) >= CapturePath.speakerGuardRmsThreshold {
                    let wasActive: Bool = {
                        guard lastSystemAudioActivityHostNs > 0, hostTimeNs >= lastSystemAudioActivityHostNs else { return false }
                        return Double(hostTimeNs &- lastSystemAudioActivityHostNs) / 1_000_000_000.0 < CapturePath.speakerGuardHoldS
                    }()
                    if !wasActive, speakerGuardActive, let mic = micRing,
                       lastNearSpeechHostNs > 0, hostTimeNs >= lastNearSpeechHostNs,
                       Double(hostTimeNs &- lastNearSpeechHostNs) / 1_000_000_000.0 < 2.0 {
                        // The speaker just became active while a near utterance was still
                        // open. Append a short silence block so the pump emits its end marker
                        // instead of holding the user's last sentence until the next speech.
                        let flush = [Int16](repeating: 0, count: 10_400)
                        mic.append(flush, relTimeS: relTimeS, hostTimeNs: hostTimeNs, tGenerateHostNs: hostTimeNs, utteranceId: "")
                    }
                    lastSystemAudioActivityHostNs = hostTimeNs
                }
            } else if ring.sourceTag == CaptureSource.nearendMic.rawValue {
                let last = lastSystemAudioActivityHostNs
                if speakerGuardActive, last > 0, hostTimeNs >= last,
                   Double(hostTimeNs &- last) / 1_000_000_000.0 < CapturePath.speakerGuardHoldS {
                    // The speaker is currently playing: drop this mic chunk instead of
                    // transcribing the same remote voice a second time.
                    pipelineCounts.nearSuppressedSamplesForSpeakerGuard += samples.count
                    countLock.unlock()
                    return
                }
                if UtteranceSegmenter.rms(samples) >= CapturePath.speakerGuardRmsThreshold {
                    lastNearSpeechHostNs = hostTimeNs
                }
            }
        }
        if samples.isEmpty {
            pipelineCounts.callbackEmpty += 1
        } else {
            pipelineCounts.callbackSamplesAppended += samples.count
            pipelineCounts.callbackBySource[ring.sourceTag, default: 0] += samples.count
            pipelineCounts.ringAppendedSamplesBySource[ring.sourceTag, default: 0] += samples.count
        }
        countLock.unlock()
        ring.append(samples, relTimeS: relTimeS, hostTimeNs: hostTimeNs, tGenerateHostNs: tGenerateHostNs, utteranceId: utteranceId)
    }

    /// Used only by prepareLiveTransport. Tests must not call this to bypass prepare.
    func attachLiveClient(_ client: LivePCMClient?) {
        lock.lock(); liveClient = client; lock.unlock()
        pump?.attachClient(client)
        if client != nil { transportObservedThisSession = true }
        logLife("attach_live_client", ["attached": client != nil])
    }

    func absorbPumpStatsIntoCounters(_ p: CapturePump?) {
        guard let p else { return }
        let st = p.snapshotStats()
        countLock.lock()
        pipelineCounts.pumpFramesSent = (st["frames_sent"] as? Int) ?? pipelineCounts.pumpFramesSent
        pipelineCounts.pumpSamplesSent = (st["samples_sent"] as? Int) ?? pipelineCounts.pumpSamplesSent
        pipelineCounts.pumpDropped = (st["dropped"] as? Int) ?? (st["dropped_queue"] as? Int) ?? pipelineCounts.pumpDropped
        pipelineCounts.pumpSendsAfterStop = (st["sends_after_stop"] as? Int) ?? pipelineCounts.pumpSendsAfterStop
        pipelineCounts.pumpBlockedNoClient = (st["blocked_no_client"] as? Int) ?? pipelineCounts.pumpBlockedNoClient
        if let by = st["samples_sent_by_source"] as? [String: Int] {
            pipelineCounts.pumpSamplesSentBySource = by
        }
        countLock.unlock()
    }

    func persistLiveTransportCounts() {
        guard let lc = liveClient else { return }
        countLock.lock()
        pipelineCounts.transportFramesSent = lc.framesSent
        pipelineCounts.transportSamplesSent = lc.samplesSent
        pipelineCounts.transportSamplesSentBySource = lc.samplesSentBySource
        pipelineCounts.transportSendFailures = lc.sendFailures
        pipelineCounts.transportPersistedThisSession = true
        countLock.unlock()
        transportObservedThisSession = true
    }

    func unreadBySourceFromRings() -> [String: Int] {
        var out: [String: Int] = [:]
        if let r = micRing { out[r.sourceTag] = r.unreadSampleCount() }
        if let r = sysRing { out[r.sourceTag] = r.unreadSampleCount() }
        for r in syntheticRings { out[r.sourceTag] = r.unreadSampleCount() }
        return out
    }

    /// Stop accepting new capture into rings, then stop device APIs, without discarding already-buffered samples.
    func stopIngestKeepingRings() {
        lock.lock()
        if ingestClosed {
            lock.unlock()
            return
        }
        ingestClosed = true
        let stoppedAt = Date()
        ingestStoppedAt = stoppedAt
        lock.unlock()
        countLock.lock()
        pipelineCounts.ingestStoppedAtCst = CapturePath.cstDate(stoppedAt)
        countLock.unlock()
        stopMicPathOnly()
        stopSystemAudioPathOnly()
        logLife("ingest_stopped_rings_kept", ["cst": CapturePath.cstDate(stoppedAt)])
    }


    /// Shared production prepare: create + connect live client, then attach.
    /// On connect failure: no device API, no pump, no silent frame drop.
    /// Used by performStart (real devices after this) and beginSyntheticSession (no devices).
    @discardableResult
    func prepareLiveTransport(host: String? = nil, port: UInt16? = nil, timeout: TimeInterval? = nil, sessionId: String? = nil) throws -> LivePCMClient {
        let h = host ?? transportHost
        let p = port ?? transportPort
        let tm = timeout ?? transportTimeout
        if let sessionId { pumpSessionId = sessionId }
        logLife("prepare_live_transport_begin", ["host": h, "port": Int(p)])
        if deviceApiEntered || pumpStarted {
            logLife("prepare_refused_already_running", [:])
            throw CaptureRefused("prepareLiveTransport refused: device or pump already running")
        }
        let client = LivePCMClient(host: h, port: p)
        logLife("live_client_created", ["port": Int(p)])
        let ok = client.connectWithRetry(timeout: tm)
        if !ok {
            client.close()
            lastError = "live_client_connect_failed"
            logLife("live_client_connect_failed", ["device_api_entered": false, "pump_started": false, "devices_not_started": true])
            throw CaptureRefused(
                "Live client connect failed to \(h):\(p). Devices and pump were not started; no silent drop path."
            )
        }
        ownsLiveClient = true
        attachLiveClient(client)
        logLife("live_client_connected_and_attached", ["port": Int(p)])
        return client
    }

    /// Same prepare, then start the production pump on provided rings. Does not call any AV/SCK API.
    func beginSyntheticSession(rings: [MemoryPCMRing], clock: UnifiedClock, sessionId: String, sourceLabels: [String: String], silenceHoldS: Double, maxUtteranceS: Double) throws {
        lock.lock()
        if status == .starting || status == .running {
            let st = status.rawValue
            lock.unlock()
            logLife("start_refused_already_active", ["via": "synthetic", "status": st])
            throw CaptureRefused("repeat/concurrent start refused; session already active status=\(st); first success deadline must not be extended")
        }
        lock.unlock()
        if let gate = budgetGate() {
            switch gate {
            case .refusedBudgetExhausted(let reason), .refusedNoSessionPrep(let reason), .refusedRunHeld(let reason):
                throw CaptureRefused(reason)
            case .failed(let s):
                throw CaptureRefused(s)
            default:
                throw CaptureRefused("session_budget_refused")
            }
        }
        lock.lock()
        if status == .starting || status == .running {
            let st = status.rawValue
            lock.unlock()
            sessionBudget.releaseClaimIfUnstarted()
            logLife("start_refused_already_active", ["via": "synthetic", "status": st])
            throw CaptureRefused("repeat/concurrent start refused; session already active status=\(st); first success deadline must not be extended")
        }
        status = .starting
        ingestClosed = false
        ingestStoppedAt = nil
        startEpoch &+= 1
        let epoch = startEpoch
        lock.unlock()
        logLife("begin_synthetic_session", ["n_rings": rings.count, "session_id": sessionId, "uses_prepareLiveTransport": true, "start_epoch": Int(epoch)])
        do {
        _ = try prepareLiveTransport(sessionId: sessionId)
        waitIfStartHeldForTest()
        if isStartCancelled(epoch) {
            logLife("synthetic_start_aborted_after_transport", ["start_epoch": Int(epoch)])
            throw CaptureRefused("start_aborted_by_stop_or_quit")
        }
        self.clock = clock
        self.syntheticRings = rings
        try startProductionPump(rings: rings, clock: clock, sessionId: sessionId, sourceLabels: sourceLabels, silenceHoldS: silenceHoldS, maxUtteranceS: maxUtteranceS)
        if isStartCancelled(epoch) {
            logLife("synthetic_start_aborted_after_pump", ["start_epoch": Int(epoch)])
            throw CaptureRefused("start_aborted_by_stop_or_quit")
        }
        } catch {
            lock.lock()
            if status == .starting { status = .idleOff }
            lock.unlock()
            sessionBudget.releaseClaimIfUnstarted()
            throw error
        }
        lock.lock()
        let cancelledBeforeRunning = (startEpoch != epoch)
        if cancelledBeforeRunning {
            lock.unlock()
            logLife("synthetic_start_aborted_before_running", ["start_epoch": Int(epoch)])
            throw CaptureRefused("start_aborted_by_stop_or_quit")
        }
        if firstSuccessfulStartAt == nil { firstSuccessfulStartAt = Date() }
        sessionBudget.noteSuccessfulStart()
        status = .running
        lock.unlock()
        logLife("synthetic_pump_started", ["device_api_entered": deviceApiEntered, "first_success_at_set": firstSuccessfulStartAt != nil])
    }

    /// Start the production pump (timer + bounded send on a non-audio queue).
    /// Called from performStart after devices, and from beginSyntheticSession without devices.
    func startProductionPump(rings: [MemoryPCMRing], clock: UnifiedClock, sessionId: String, sourceLabels: [String: String], silenceHoldS: Double, maxUtteranceS: Double, emitReasons: Bool = true) throws {
        guard liveClient != nil else {
            logLife("pump_refused_no_client", [:])
            throw CaptureRefused("startProductionPump refused: live client not attached; would have been a silent drop")
        }
        lock.lock()
        pump?.cancelWithoutFlush()
        let p = CapturePump(
            rings: rings,
            clock: clock,
            clientProvider: { [weak self] in self?.liveClient },
            sessionId: sessionId,
            sourceLabels: sourceLabels,
            silenceHoldS: silenceHoldS,
            maxUtteranceS: maxUtteranceS,
            emitReasons: emitReasons
        )
        self.pump = p
        self.clock = clock
        self.pumpSessionId = sessionId
        lock.unlock()
        p.start()
        pumpStarted = true
        pumpStartedThisSession = true
        logLife("production_pump_started", ["n_rings": rings.count, "sources": rings.map { $0.sourceTag }])
    }

    /// Flush stop reason if speech remains, cancel timer, no further sends.
    @discardableResult
    func stopPumpAndFlush() -> [String: Any] {
        lock.lock(); let p = pump; lock.unlock()
        let stats = p?.requestStopFlushAndCancel() ?? ["note": "no pump"]
        absorbPumpStatsIntoCounters(p)
        let unread = unreadBySourceFromRings()
        countLock.lock()
        pipelineCounts.ringUnreadSamplesAtFlushBySource = unread
        countLock.unlock()
        logLife("stop_pump_and_flush", ["sends_after_stop": (stats["sends_after_stop"] as? Int) ?? -1, "unread_by_source": unread])
        return stats
    }

    /// Production end: flush pump, send session flags, then close owned client and release devices/PCM.
    @discardableResult
    func finishSession(endFlags: UInt32) -> [String: Any] {
        stopIngestKeepingRings()
        let stats = stopPumpAndFlush()
        persistLiveTransportCounts()
        if let c = liveClient {
            let clk = clock ?? UnifiedClock()
            try? c.sendControl(
                source: "session",
                sourceLabel: "session-end",
                sessionId: pumpSessionId,
                sampleId: "session",
                flags: endFlags,
                clock: clk,
                utteranceId: "",
                segmentReason: ""
            )
            logLife("session_end_flags_sent", ["flags": Int(endFlags)])
        }
        stop()
        return stats
    }

    func releaseMemoryAndDevices() {
        // Prefer stop() for the full production order. This remains a last-resort release.
        lock.lock()
        pump?.cancelWithoutFlush()
        pump = nil
        pumpStarted = false
        let client = liveClient
        let owned = ownsLiveClient
        lock.unlock()
        if owned { client?.close(); liveClient = nil; ownsLiveClient = false }
        performStopAndRelease()
        deviceApiEntered = false
    }

    // MARK: - Public start/stop

    static func startPlan(for mode: CaptureStartMode) -> CaptureStartPlan {
        switch mode {
        case .nearendOnly: return CaptureStartPlan(mode: mode, startNearend: true, startSystem: false)
        case .systemOnly: return CaptureStartPlan(mode: mode, startNearend: false, startSystem: true)
        case .both: return CaptureStartPlan(mode: mode, startNearend: true, startSystem: true)
        }
    }

    func start() throws { try start(mode: preferredStartMode) }

    var liveClientConnected: Bool { liveClient?.isConnected ?? false }
    var micPathActive: Bool { engine != nil }
    var systemPathActive: Bool { stream != nil }

    func firstSuccessAbsoluteDeadline(limitS: TimeInterval) -> Date? {
        lock.lock(); let t = firstSuccessfulStartAt; lock.unlock()
        guard let t, limitS > 0 else { return nil }
        return t.addingTimeInterval(limitS)
    }

    /// UI and tests share this entry. Active session: refuse, do not extend the first-success deadline.
    @discardableResult
    func requestStart(mode: CaptureStartMode) -> StartRequestResult {
        lock.lock()
        if status == .starting || status == .running {
            let st = status.rawValue
            lock.unlock()
            return .refusedAlreadyActive(status: st)
        }
        lock.unlock()
        if let gate = budgetGate() { return gate }
        do {
            try start(mode: mode)
            return .started
        } catch let e as CaptureRefused {
            if e.description.contains("already active") || e.description.contains("already running") || e.description.contains("repeat/concurrent") {
                return .refusedAlreadyActive(status: status.rawValue)
            }
            return .failed(e.description)
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// Synthetic transport-only start used by the non-device self-test (no AV/SCK).
    func requestStartSyntheticForTest(sessionId: String) -> StartRequestResult {
        lock.lock()
        if status == .starting || status == .running {
            let st = status.rawValue
            lock.unlock()
            logLife("start_refused_already_active", ["via": "synthetic_test", "status": st])
            return .refusedAlreadyActive(status: st)
        }
        lock.unlock()
        if let gate = budgetGate() { return gate }
        let clock = UnifiedClock()
        let ring = MemoryPCMRing(source: .systemAudio, maxSeconds: 30)
        do {
            try beginSyntheticSession(
                rings: [ring],
                clock: clock,
                sessionId: sessionId,
                sourceLabels: [CaptureSource.systemAudio.rawValue: "synthetic-system"],
                silenceHoldS: 0.3,
                maxUtteranceS: 8
            )
            return .started
        } catch {
            sessionBudget.releaseClaimIfUnstarted()
            return .failed(String(describing: error))
        }
    }

    /// Production-path in-memory inject for non-device budget process tests. Uses the live synthetic ring and callback/convert counters. Not a device or worker test.
    func injectInMemoryToneForBudgetTest() {
        let ring = syntheticRings.first ?? sysRing ?? micRing
        guard let ring else {
            logLife("budget_test_inject_skipped_no_ring", [:])
            return
        }
        let tone = InMemoryTone.sine(seconds: 0.1, hz: 440)
        let clk = clock ?? UnifiedClock()
        let t0 = clk.nowHostNs()
        appendFromCaptureCallback(into: ring, samples: tone, relTimeS: 0, hostTimeNs: t0, tGenerateHostNs: t0, utteranceId: "utt-budget-persist")
        PCMConvert.noteInMemoryPassthrough(sampleCount: tone.count)
    }

    /// Exercises the production device-stage catch in performStart without calling AV/SCK or setting the interlock.
    func failDuringDeviceStageForTest(mode: CaptureStartMode) -> StartRequestResult {
        testDeviceStageFailureMessage = "simulated_device_stage_failure"
        defer { testDeviceStageFailureMessage = nil }
        do {
            try performStart(mode: mode)
            return .started
        } catch {
            return .failed(String(describing: error))
        }
    }

    @discardableResult
    func finishCaptureSession(reason: String, sendEndAll: Bool) -> [String: Any] {
        let flags: UInt32 = sendEndAll ? (LiveFlags.endOfSession | LiveFlags.endAll) : LiveFlags.endOfSession
        logLife("finish_capture_session", ["reason": reason, "send_end_all": sendEndAll, "flags": Int(flags)])
        let stats = finishSession(endFlags: flags)
        sessionBudget.noteRunEnded(now: ingestStoppedAt ?? Date())
        // Keep firstSuccessfulStartAt so the same session cannot reset its budget.
        return stats
    }

    @discardableResult
    func finalizeForAppExit() -> [String: Any] {
        // Keep tail text; never unconditionally send END_ALL.
        return finishCaptureSession(reason: "app_exit", sendEndAll: false)
    }

    func pipelineSnapshot() -> [String: Any] {
        var c: PipelineCounters
        countLock.lock(); c = pipelineCounts; countLock.unlock()
        let conv = PCMConvert.counters()
        c.convertCalls = conv.calls
        c.convertOutputSamples = conv.out
        c.convertEmptyOutput = conv.empty
        c.convertErrors = conv.errors
        if let lc = liveClient {
            c.transportFramesSent = lc.framesSent
            c.transportSamplesSent = lc.samplesSent
            c.transportSamplesSentBySource = lc.samplesSentBySource
            c.transportSendFailures = lc.sendFailures
            c.transportConnected = lc.isConnected
        } else {
            c.transportConnected = false
            // Keep persisted transport totals. Do not replace them with default zeros after teardown.
        }
        if let p = pump {
            let st = p.snapshotStats()
            c.pumpFramesSent = (st["frames_sent"] as? Int) ?? 0
            c.pumpSamplesSent = (st["samples_sent"] as? Int) ?? 0
            c.pumpDropped = (st["dropped"] as? Int) ?? (st["dropped_queue"] as? Int) ?? 0
            c.pumpSendsAfterStop = (st["sends_after_stop"] as? Int) ?? 0
            c.pumpBlockedNoClient = (st["blocked_no_client"] as? Int) ?? 0
            if let by = st["samples_sent_by_source"] as? [String: Int] {
                c.pumpSamplesSentBySource = by
            }
        }
        var rec = c.asRecord()
        rec["status"] = status.rawValue
        rec["device_api_entered"] = deviceApiEntered
        rec["pump_started"] = pumpStarted
        rec["first_successful_start_at"] = firstSuccessfulStartAt.map { CapturePath.cstDate($0) } ?? ""
        rec["live_client_connected"] = liveClientConnected
        rec["observation"] = DiagnosticExport.observationState(
            deviceApiEntered: deviceApiEntered || deviceApiEnteredThisSession,
            pumpStarted: pumpStarted || pumpStartedThisSession,
            liveClientPresent: liveClient != nil || transportObservedThisSession
        )
        rec["pump_started_this_session"] = pumpStartedThisSession
        rec["device_api_entered_this_session"] = deviceApiEnteredThisSession
        rec["transport_observed_this_session"] = transportObservedThisSession
        rec["budget"] = sessionBudget.snapshot()
        rec["convert_classification"] = PCMConvert.classificationRecord()
        return rec
    }

    func debugState() -> [String: Any] {
        [
            "status": status.rawValue,
            "device_api_entered": deviceApiEntered,
            "pump_started": pumpStarted,
            "live_connected": liveClientConnected,
            "first_success_set": firstSuccessfulStartAt != nil
        ]
    }

    /// Self-test only: fully drop session bookkeeping. Not used in production capture.
    func resetForIsolatedSelfTest() {
        _ = finishSession(endFlags: LiveFlags.endOfSession)
        lock.lock()
        firstSuccessfulStartAt = nil
        startedThisProcess = false
        status = .idleOff
        lastError = ""
        lock.unlock()
        lock.lock()
        ingestClosed = false
        ingestStoppedAt = nil
        lock.unlock()
        countLock.lock(); pipelineCounts = PipelineCounters(); countLock.unlock()
        PCMConvert.resetCounters()
        lifecycleLog.removeAll()
        startHoldForTest = nil
        testDeviceStageFailureMessage = nil
        pumpStartedThisSession = false
        deviceApiEnteredThisSession = false
        transportObservedThisSession = false
        sessionBudget.unbindForIsolatedSelfTest()
        logLife("reset_for_isolated_self_test", [:])
    }

    static func cstDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss 'CST'"
        return f.string(from: date)
    }

    /// Explicit single- or dual-path start.
    func start(mode: CaptureStartMode) throws {
        lock.lock()
        if status == .starting || status == .running {
            let st = status.rawValue
            lock.unlock()
            logLife("start_refused_already_active", ["mode": mode.rawValue, "status": st])
            throw CaptureRefused("repeat/concurrent start refused; session already active status=\(st); first success deadline must not be extended")
        }
        let stale = (liveClient != nil) || (pump != nil) || deviceApiEntered || pumpStarted
        lock.unlock()
        if stale {
            logLife("start_cleanup_stale_before_new", [:])
            stop(abortInFlight: false)
        }
        if let gate = budgetGate() {
            switch gate {
            case .refusedBudgetExhausted(let reason), .refusedNoSessionPrep(let reason), .refusedRunHeld(let reason):
                throw CaptureRefused(reason)
            case .failed(let s):
                throw CaptureRefused(s)
            default:
                throw CaptureRefused("session_budget_refused")
            }
        }
        lock.lock()
        // Claim starting so concurrent callers are refused.
        status = .starting
        ingestClosed = false
        ingestStoppedAt = nil
        lock.unlock()
        // Interlock first: no AVAudioEngine, no inputNode, no SCShareableContent, no permission APIs.
        guard Self.captureAllowedByInterlock else {
            interlockBlockedStart += 1
            lastError = "interlock_refused_before_any_capture_api"
            logLife("interlock_refused_before_prepare", ["mode": mode.rawValue, "device_api_entered": deviceApiEntered, "pump_started": pumpStarted])
            lock.lock(); status = .idleOff; lock.unlock()
            sessionBudget.releaseClaimIfUnstarted()
            throw CaptureRefused(
                "Capture start refused before prepareLiveTransport and before any AVAudioEngine/ScreenCaptureKit call. "
                + "mode=\(mode.rawValue). SIMINT_ALLOW_CAPTURE is not set. Default remains idle_off."
            )
        }
        logLife("interlock_passed", ["mode": mode.rawValue])
        do {
            try performStart(mode: mode)
        } catch {
            sessionBudget.releaseClaimIfUnstarted()
            throw error
        }
        lock.lock()
        if firstSuccessfulStartAt == nil { firstSuccessfulStartAt = Date() }
        lock.unlock()
        sessionBudget.noteSuccessfulStart()
    }

    func stop() { stop(abortInFlight: true) }

    func stop(abortInFlight: Bool) {
        if abortInFlight { abortInFlightStart() }
        lock.lock()
        let wasRunning = (status == .running || status == .starting)
        status = .stopping
        let p = pump
        let client = liveClient
        let owned = ownsLiveClient
        lock.unlock()
        logLife("stop_begin", ["owns_client": owned])
        // Order: close ingest (keep rings), flush already-captured audio, persist transport, then close the client and discard rings. Do not extend capture to drain.
        if !ingestClosed { stopIngestKeepingRings() }
        _ = p?.requestStopFlushAndCancel()
        logLife("stop_pump_cancelled", [:])
        persistLiveTransportCounts()
        if owned {
            client?.close()
            logLife("stop_owned_client_closed", [:])
        }
        performStopAndRelease()
        logLife("stop_devices_and_pcm_released", [:])
        lock.lock()
        absorbPumpStatsIntoCounters(pump)
        pump = nil
        if owned { liveClient = nil; ownsLiveClient = false }
        pumpStarted = false
        deviceApiEntered = false
        if wasRunning { sessionBudget.noteRunEnded(now: ingestStoppedAt ?? Date()) }
        // Do not clear firstSuccessfulStartAt; session budget must survive stop.
        status = wasRunning ? .stopped : .idleOff
        lock.unlock()
    }

    /// Real dual-path start. Referenced from start() after the interlock.
    /// Must not be called this round.
    func performStartBothPaths() throws { try performStart(mode: .both) }

    func performStart(mode: CaptureStartMode) throws {
        lock.lock()
        status = .starting
        ingestClosed = false
        ingestStoppedAt = nil
        startEpoch &+= 1
        let epoch = startEpoch
        deviceApiEntered = false
        pumpStarted = false
        lock.unlock()
        let plan = Self.startPlan(for: mode)
        logLife("performStart_begin", ["mode": plan.mode.rawValue, "would_start_nearend": plan.startNearend, "would_start_system": plan.startSystem, "device_apis": plan.deviceAPINames.joined(separator: ","), "start_epoch": Int(epoch)])
        // Transport first. Failure must not touch device APIs or start the pump.
        do {
            _ = try prepareLiveTransport(sessionId: pumpSessionId)
        } catch {
            status = .idleOff
            logLife("performStart_aborted_before_devices", ["mode": plan.mode.rawValue, "error": String(describing: error), "device_api_entered": deviceApiEntered, "pump_started": pumpStarted])
            throw error
        }
        waitIfStartHeldForTest()
        if isStartCancelled(epoch) {
            if ownsLiveClient { liveClient?.close(); liveClient = nil; ownsLiveClient = false }
            performStopAndRelease()
            pumpStarted = false
            deviceApiEntered = false
            status = .idleOff
            logLife("performStart_aborted_by_stop_or_quit", ["mode": plan.mode.rawValue, "start_epoch": Int(epoch)])
            throw CaptureRefused("start_aborted_by_stop_or_quit")
        }
        let clk = UnifiedClock()
        clock = clk
        do {
            if let injected = testDeviceStageFailureMessage, !injected.isEmpty {
                deviceApiEntered = true
                deviceApiEnteredThisSession = true
                logLife("device_api_injected_begin", ["mode": plan.mode.rawValue, "injected": injected, "av_sck_called": false])
                throw CaptureRefused(injected)
            }
            // Keep both in-memory rings for the whole session. The inactive ring
            // simply receives no samples; this lets the user switch 麦克风/系统音频/双路
            // mid-session without restarting the session or colliding utterance IDs.
            let mic = MemoryPCMRing(source: .nearendMic, maxSeconds: 60)
            let sys = MemoryPCMRing(source: .systemAudio, maxSeconds: 60)
            micRing = mic
            sysRing = sys
            countLock.lock()
            speakerGuardActive = AudioSettings.externalSpeakerGuardEnabled
            lastSystemAudioActivityHostNs = 0
            lastNearSpeechHostNs = 0
            countLock.unlock()
            installDefaultOutputListener()
            if plan.startNearend {
                deviceApiEntered = true
                deviceApiEnteredThisSession = true
                logLife("device_api_nearend_begin", ["mode": plan.mode.rawValue])
                try startMicPath(clock: clk, ring: mic)
            }
            if plan.startSystem {
                deviceApiEntered = true
                deviceApiEnteredThisSession = true
                logLife("device_api_system_begin", ["mode": plan.mode.rawValue])
                try startSystemAudioPath(clock: clk, ring: sys)
            }
        } catch {
            lastError = String(describing: error)
            logLife("device_api_failed", ["error": lastError])
            _ = pump?.requestStopFlushAndCancel()
            if ownsLiveClient { liveClient?.close(); liveClient = nil; ownsLiveClient = false }
            performStopAndRelease()
            pumpStarted = false
            deviceApiEntered = false
            status = .failed
            throw error
        }
        var rings: [MemoryPCMRing] = []
        if let micRing { rings.append(micRing) }
        if let sysRing { rings.append(sysRing) }
        let labels: [String: String] = [
            CaptureSource.nearendMic.rawValue: "近端麦克风",
            CaptureSource.systemAudio.rawValue: "系统音频"
        ]
        if isStartCancelled(epoch) {
            _ = pump?.requestStopFlushAndCancel()
            if ownsLiveClient { liveClient?.close(); liveClient = nil; ownsLiveClient = false }
            performStopAndRelease()
            pumpStarted = false
            deviceApiEntered = false
            status = .idleOff
            logLife("performStart_aborted_before_running", ["start_epoch": Int(epoch)])
            throw CaptureRefused("start_aborted_by_stop_or_quit")
        }
        if !rings.isEmpty {
            try startProductionPump(
                rings: rings,
                clock: clk,
                sessionId: pumpSessionId,
                sourceLabels: labels,
                silenceHoldS: 0.6,
                maxUtteranceS: 12.0
            )
        }
        if isStartCancelled(epoch) {
            _ = pump?.requestStopFlushAndCancel()
            if ownsLiveClient { liveClient?.close(); liveClient = nil; ownsLiveClient = false }
            performStopAndRelease()
            pumpStarted = false
            deviceApiEntered = false
            status = .idleOff
            logLife("performStart_aborted_after_pump", ["start_epoch": Int(epoch)])
            throw CaptureRefused("start_aborted_by_stop_or_quit")
        }
        startedThisProcess = true
        activeMode = mode
        status = .running
        logLife("performStart_running", ["n_rings": rings.count, "mode": mode.rawValue, "mic_device": micDeviceName, "speaker_guard": speakerGuardActive])
    }

    // MARK: - Mid-session source/device switching (same session, same live connection)

    /// Threshold/hold for the half-duplex speaker guard. A system-audio chunk with RMS
    /// above the threshold marks the speaker as active; mic chunks are dropped for the
    /// hold period. No audio is written or stored by this bookkeeping.
    static let speakerGuardRmsThreshold: Float = 0.004
    static let speakerGuardHoldS: Double = 0.35

    /// Apply 外放防重复 immediately (no engine restart needed).
    func setExternalSpeakerGuardEnabled(_ enabled: Bool) {
        countLock.lock()
        speakerGuardActive = enabled
        countLock.unlock()
        logLife("speaker_guard_set", ["enabled": enabled, "system_path_active": stream != nil])
    }

    /// Switch 麦克风/系统音频/双路 while a session is running. New paths are started
    /// before old ones are stopped; if the new path cannot start, the old mode stays.
    /// Returns nil on success, otherwise a user-facing error string.
    @discardableResult
    func switchCaptureMode(_ mode: CaptureStartMode) -> String? {
        guard status == .running else {
            preferredStartMode = mode
            return nil
        }
        if activeMode == mode { return nil }
        guard let clk = clock, let mic = micRing, let sys = sysRing else {
            return "当前会话的音频通道尚未准备好"
        }
        let plan = Self.startPlan(for: mode)
        logLife("switch_mode_begin", ["from": activeMode?.rawValue ?? "?", "to": mode.rawValue])
        do {
            if plan.startNearend && engine == nil {
                try startMicPath(clock: clk, ring: mic)
            }
            if plan.startSystem && stream == nil {
                try startSystemAudioPath(clock: clk, ring: sys)
            }
        } catch {
            lastError = String(describing: error)
            logLife("switch_mode_failed", ["to": mode.rawValue, "error": lastError])
            return "切换失败：\(error)"
        }
        if !plan.startNearend && engine != nil { stopMicPathOnly() }
        if !plan.startSystem && stream != nil { stopSystemAudioPathOnly() }
        activeMode = mode
        preferredStartMode = mode
        logLife("switch_mode_running", ["mode": mode.rawValue, "mic_device": micDeviceName, "speaker_guard": speakerGuardActive])
        return nil
    }

    /// Apply a new microphone device or echo-cancellation setting while the mic is live.
    /// Returns nil when there is no active mic path or the restart succeeded.
    @discardableResult
    func restartMicPathForSettingsChange() -> String? {
        guard engine != nil, status == .running, let clk = clock, let mic = micRing else { return nil }
        logLife("mic_restart_begin", ["selected_uid": AudioSettings.inputDeviceUID, "speaker_guard": AudioSettings.externalSpeakerGuardEnabled])
        stopMicPathOnly()
        do {
            try startMicPath(clock: clk, ring: mic)
            logLife("mic_restart_running", ["device": micDeviceName, "speaker_guard": speakerGuardActive])
            return nil
        } catch {
            lastError = String(describing: error)
            logLife("mic_restart_failed", ["error": lastError])
            return "麦克风切换失败：\(error)"
        }
    }

    private func installDefaultInputListener() {
        guard defaultInputListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.handleDefaultInputChanged()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            defaultInputListener = block
        } else {
            logLife("default_input_listener_failed", ["status": Int(status)])
        }
    }

    private func removeDefaultInputListener() {
        guard let block = defaultInputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        defaultInputListener = nil
    }

    private func installDefaultOutputListener() {
        guard defaultOutputListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.handleDefaultOutputChanged()
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        if status == noErr {
            defaultOutputListener = block
        } else {
            logLife("default_output_listener_failed", ["status": Int(status)])
        }
    }

    private func removeDefaultOutputListener() {
        guard let block = defaultOutputListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        defaultOutputListener = nil
    }

    /// Output route changed mid-session. In auto mode, re-evaluate 外放防重复 for the
    /// new route (external speakers on, headset off). An explicit user toggle wins.
    private func handleDefaultOutputChanged() {
        guard status == .running else { return }
        let output = AudioDeviceCatalog.defaultOutputDescription()
        let autoMode = AudioSettings.externalSpeakerGuardExplicit == nil
        logLife("default_output_changed", [
            "output": output,
            "auto_mode": autoMode,
            "speaker_guard_setting": AudioSettings.externalSpeakerGuardEnabled
        ])
        if autoMode {
            let effective = AudioSettings.externalSpeakerGuardEnabled
            setExternalSpeakerGuardEnabled(effective)
        }
        NotificationCenter.default.post(name: AudioDeviceCatalog.devicesChangedNotification, object: nil)
    }

    /// macOS switched its default input (e.g. a wired headset was plugged in).
    /// Follow it when the user selected 跟随系统默认, or when the pinned device vanished.
    private func handleDefaultInputChanged() {
        guard engine != nil else { return }
        let selectedUID = AudioSettings.inputDeviceUID
        let selectedExists = selectedUID.isEmpty || AudioDeviceCatalog.device(forUID: selectedUID) != nil
        logLife("default_input_changed", [
            "selected_uid": selectedUID,
            "selected_exists": selectedExists,
            "system_default": AudioDeviceCatalog.defaultInputName(),
            "mic_device": micDeviceName
        ])
        NotificationCenter.default.post(name: AudioDeviceCatalog.devicesChangedNotification, object: nil)
        if selectedUID.isEmpty || !selectedExists {
            if !selectedUID.isEmpty {
                // The pinned device is gone; fall back to following the system default.
                AudioSettings.setInputDeviceUID("")
            }
            if let err = restartMicPathForSettingsChange() {
                logLife("default_input_follow_failed", ["error": err])
            }
        }
    }

    /// Production pump: read newly appended clocked chunks and send via the live client.
    /// Used by synthetic inject this round; would be used by a future authorized capture tap.
    func pumpNewChunks(from ring: MemoryPCMRing, via client: LivePCMClient, sampleId: String, sourceLabel: String, sessionId: String, flags: UInt32 = 0) throws -> [String: Any] {
        let chunks = ring.readNewChunks()
        var sentSamples = 0
        var sentChunks = 0
        for c in chunks {
            try client.sendFrame(
                source: ring.sourceTag,
                sourceLabel: sourceLabel,
                sessionId: sessionId,
                sampleId: sampleId,
                chunk: c,
                sampleRate: ring.sampleRate,
                flags: flags
            )
            sentSamples += c.nSamples
            sentChunks += 1
        }
        let meta = ring.snapshotMeta()
        return [
            "source": ring.sourceTag,
            "sample_id": sampleId,
            "sent_chunks": sentChunks,
            "sent_samples": sentSamples,
            "ring_n_samples": meta.nSamples,
            "ring_dropped_oldest": meta.droppedOldest,
            "first_rel_s": meta.firstRelTimeS as Any,
            "last_rel_s": meta.lastRelTimeS as Any,
            "duration_held_s": meta.durationHeldS
        ]
    }

    // MARK: - Near-end: AVAudioEngine input tap (memory only)

    /// Open the selected input device (or macOS default) and enable the system
    /// voice-processing unit (echo cancellation) when requested. Falls back to the
    /// default device / no AEC if the preferred combination cannot be started.
    func startMicPath(clock: UnifiedClock, ring: MemoryPCMRing) throws {
        let wantedUID = AudioSettings.inputDeviceUID
        logLife("mic_start_primary_begin", ["selected_uid": wantedUID, "speaker_guard": AudioSettings.externalSpeakerGuardEnabled])
        do {
            try startMicEngine(clock: clock, ring: ring, wantedUID: wantedUID)
        } catch {
            logLife("mic_start_primary_failed", ["error": String(describing: error)])
            logLife("mic_start_fallback_begin", ["selected_uid": ""])
            try startMicEngine(clock: clock, ring: ring, wantedUID: "")
        }
    }

    private func startMicEngine(clock: UnifiedClock, ring: MemoryPCMRing, wantedUID: String) throws {
        let eng = AVAudioEngine()
        let input = eng.inputNode

        // Bind the input device before reading the node format: this makes the tap
        // follow the user's selected microphone rather than only the launch-time default.
        let devices = AudioDeviceCatalog.allInputDevices()
        let wanted: AudioInputDevice?
        if wantedUID.isEmpty {
            wanted = AudioDeviceCatalog.resolveInputDevice()
        } else {
            wanted = devices.first { $0.uid == wantedUID } ?? AudioDeviceCatalog.resolveInputDevice()
        }
        var appliedName = "系统默认"
        if let target = wanted {
            if let au = input.audioUnit {
                var deviceID = target.deviceID
                let status = AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &deviceID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if status == noErr {
                    appliedName = target.name
                    logLife("mic_device_bound", ["name": target.name, "uid": target.uid, "channels": target.inputChannels])
                } else {
                    logLife("mic_device_bind_failed", ["name": target.name, "uid": target.uid, "status": Int(status)])
                }
            } else {
                logLife("mic_device_au_missing", ["name": target.name])
            }
        } else {
            logLife("mic_device_none", ["note": "no input device; using system default"])
        }

        let inFmt = input.inputFormat(forBus: 0)
        let srcRate = inFmt.sampleRate
        guard srcRate > 0, inFmt.channelCount > 0 else {
            eng.stop()
            throw CaptureRefused("mic input format unavailable (rate=\(srcRate), channels=\(inFmt.channelCount))")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: inFmt) { [weak self] buffer, when in
            guard let self else { return }
            let tGen = clock.nowHostNs()
            let rel = clock.relSeconds(hostNs: tGen)
            let pcm = PCMConvert.monoInt16(from: buffer, sourceRate: srcRate)
            // Callback: append only. No send, no model, no network.
            self.appendFromCaptureCallback(into: ring, samples: pcm, relTimeS: rel, hostTimeNs: tGen, tGenerateHostNs: tGen)
            _ = when
        }
        do {
            try eng.start()
        } catch {
            input.removeTap(onBus: 0)
            eng.stop()
            throw error
        }
        self.engine = eng
        self.micDeviceName = appliedName
        countLock.lock()
        self.speakerGuardActive = AudioSettings.externalSpeakerGuardEnabled
        countLock.unlock()
        self.installDefaultInputListener()
        logLife("mic_running", ["device": appliedName, "speaker_guard": speakerGuardActive, "rate": srcRate, "channels": Int(inFmt.channelCount)])
    }

    private func stopMicPathOnly() {
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        micDeviceName = ""
        countLock.lock()
        speakerGuardActive = false
        lastSystemAudioActivityHostNs = 0
        lastNearSpeechHostNs = 0
        countLock.unlock()
        removeDefaultInputListener()
    }

    // MARK: - System audio: ScreenCaptureKit audio stream (memory only, no recording output / no file)

    func startSystemAudioPath(clock: UnifiedClock, ring: MemoryPCMRing) throws {
        let sem = DispatchSemaphore(value: 0)
        var contentBox: SCShareableContent?
        var errBox: Error?
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            contentBox = content
            errBox = error
            sem.signal()
        }
        sem.wait()
        if let errBox { throw errBox }
        guard let content = contentBox, let display = content.displays.first else {
            throw CaptureRefused("no shareable display for system-audio filter")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.width = 2
        cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        cfg.showsCursor = false
        let sc = SCStream(filter: filter, configuration: cfg, delegate: self)
        try sc.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        let sem2 = DispatchSemaphore(value: 0)
        var startErr: Error?
        sc.startCapture { error in
            startErr = error
            sem2.signal()
        }
        sem2.wait()
        if let startErr { throw startErr }
        self.stream = sc
        _ = clock
        _ = ring
        // Sample buffers are appended in stream:didOutputSampleBuffer:ofType:
    }

    // SCStreamOutput — audio only handled; never writes files.
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, let ring = sysRing, let clock = clock else { return }
        let tGen = clock.nowHostNs()
        let rel = clock.relSeconds(hostNs: tGen)
        let pcm = PCMConvert.monoInt16(from: sampleBuffer)
        // Callback: append only. No send, no model, no network.
        appendFromCaptureCallback(into: ring, samples: pcm, relTimeS: rel, hostTimeNs: tGen, tGenerateHostNs: tGen)
        _ = stream
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lastError = String(describing: error)
        _ = stream
    }

    private func stopSystemAudioPathOnly() {
        if let sc = stream {
            let sem = DispatchSemaphore(value: 0)
            sc.stopCapture { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 2)
        }
        stream = nil
    }

    func performStopAndRelease() {
        if !ingestClosed {
            stopIngestKeepingRings()
        }
        activeMode = nil
        removeDefaultOutputListener()
        micRing?.discardAll()
        sysRing?.discardAll()
        for r in syntheticRings { r.discardAll() }
        syntheticRings.removeAll()
        micRing = nil
        sysRing = nil
        clock = nil
    }
}
