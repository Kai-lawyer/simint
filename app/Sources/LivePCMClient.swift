import Foundation
import Darwin

/// Sends clocked PCM frames to the worker live entry.
/// Logs metadata only: never writes samples to disk, logs, or JSON evidence.
final class LivePCMClient: @unchecked Sendable {
    let host: String
    let port: UInt16
    private var fd: Int32 = -1
    private let lock = NSLock()
    private(set) var framesSent: Int = 0
    private(set) var samplesSent: Int = 0
    private(set) var bytesPayloadSent: Int = 0
    private(set) var samplesSentBySource: [String: Int] = [:]
    private(set) var sendFailures: Int = 0
    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return fd >= 0
    }

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func connectWithRetry(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if connectOnce() { return true }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return false
    }

    private func connectOnce() -> Bool {
        var hints = addrinfo(
            ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
            ai_addr: nil, ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let err = getaddrinfo(host, String(port), &hints, &res)
        guard err == 0, let info = res else { return false }
        defer { freeaddrinfo(res) }
        let s = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard s >= 0 else { return false }
        let c = Darwin.connect(s, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if c != 0 {
            Darwin.close(s)
            return false
        }
        var nodelay: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))
        lock.lock(); fd = s; lock.unlock()
        return true
    }

    func sendFrame(source: String, sourceLabel: String, sessionId: String, sampleId: String, chunk: PCMChunk, sampleRate: Int, flags: UInt32, utteranceId: String = "", segmentReason: String = "", sessionKind: String = "live") throws {
        var meta: [String: Any] = [
            "source": source,
            "source_label": sourceLabel,
            "session_id": sessionId,
            "session_kind": sessionKind,
            "sample_id": sampleId,
            "utterance_id": utteranceId.isEmpty ? chunk.utteranceId : utteranceId,
            "sample_rate": sampleRate,
            "n_samples": chunk.nSamples,
            "host_time_ns": NSNumber(value: chunk.hostTimeNs),
            "rel_time_s": chunk.relTimeS,
            "duration_s": chunk.durationS,
            "flags": flags,
            "t_generate_host_ns": NSNumber(value: chunk.tGenerateHostNs),
            "t_enter_ring_host_ns": NSNumber(value: chunk.tEnterRingHostNs),
            "t_exit_ring_host_ns": NSNumber(value: chunk.tExitRingHostNs),
            "t_send_host_ns": NSNumber(value: chunk.tSendHostNs),
            "t_send_wall_unix": Date().timeIntervalSince1970
        ]
        if !segmentReason.isEmpty { meta["segment_reason"] = segmentReason }
        let metaData = try JSONSerialization.data(withJSONObject: meta, options: [])
        let pcm = chunk.samples
        let pcmBytes = pcm.count * MemoryLayout<Int16>.size
        lock.lock()
        let sock = fd
        lock.unlock()
        guard sock >= 0 else {
            lock.lock(); sendFailures += 1; lock.unlock()
            throw CaptureRefused("live pcm socket not connected")
        }
        do {
        try writeU32(sock, UInt32(metaData.count))
        try writeAll(sock, metaData)
        try writeU32(sock, UInt32(pcmBytes))
        if pcmBytes > 0 {
            try pcm.withUnsafeBytes { raw in
                try writeAll(sock, Data(raw))
            }
        }
        lock.lock()
        framesSent += 1
        samplesSent += chunk.nSamples
        bytesPayloadSent += pcmBytes
        if chunk.nSamples > 0 {
            samplesSentBySource[source, default: 0] += chunk.nSamples
        }
        lock.unlock()
        } catch {
            lock.lock(); sendFailures += 1; lock.unlock()
            throw error
        }
    }

    func sendControl(source: String, sourceLabel: String, sessionId: String, sampleId: String, flags: UInt32, clock: UnifiedClock, utteranceId: String = "", segmentReason: String = "") throws {
        let now = clock.nowHostNs()
        let empty = PCMChunk(
            relTimeS: clock.relSeconds(hostNs: now),
            hostTimeNs: now,
            samples: [],
            tGenerateHostNs: now,
            tEnterRingHostNs: now,
            tExitRingHostNs: now,
            tSendHostNs: now,
            utteranceId: utteranceId,
            sourceTag: source
        )
        try sendFrame(source: source, sourceLabel: sourceLabel, sessionId: sessionId, sampleId: sampleId, chunk: empty, sampleRate: 16000, flags: flags, utteranceId: utteranceId, segmentReason: segmentReason)
    }

    func close() {
        lock.lock()
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        lock.unlock()
    }

    private func writeU32(_ sock: Int32, _ v: UInt32) throws {
        var be = v.bigEndian
        try withUnsafeBytes(of: &be) { raw in
            try writeAll(sock, Data(raw))
        }
    }

    private func writeAll(_ sock: Int32, _ data: Data) throws {
        var sent = 0
        while sent < data.count {
            let n = data.withUnsafeBytes { raw -> Int in
                let ptr = raw.bindMemory(to: UInt8.self)
                return Darwin.send(sock, ptr.baseAddress! + sent, data.count - sent, 0)
            }
            if n <= 0 { throw CaptureRefused("live pcm send failed errno=\(errno)") }
            sent += n
        }
    }
}
