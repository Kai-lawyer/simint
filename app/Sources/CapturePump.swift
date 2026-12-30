import Foundation
import Darwin

enum SegmentReason: String {
    case none = "none"
    case silence = "silence"
    case maxDuration = "max_duration"
    case stopFlush = "stop_flush"
}

/// Energy + hangover + max-duration segmenter. Digital-zero silence is not room-tone VAD.
final class UtteranceSegmenter {
    let silenceRmsThreshold: Float
    let silenceHoldS: Double
    let maxUtteranceS: Double
    let minSpeechS: Double
    private var speechSeen = false
    private var speechAccumS: Double = 0
    private var silenceRunS: Double = 0
    private var utteranceS: Double = 0
    private(set) var samplesInUtt: Int = 0

    init(silenceRmsThreshold: Float = 0.01, silenceHoldS: Double = 0.6, maxUtteranceS: Double = 12.0, minSpeechS: Double = 0.20) {
        self.silenceRmsThreshold = silenceRmsThreshold
        self.silenceHoldS = silenceHoldS
        self.maxUtteranceS = maxUtteranceS
        self.minSpeechS = minSpeechS
    }

    var hasActiveSpeech: Bool { samplesInUtt > 0 && speechSeen }

    func reset() {
        speechSeen = false
        speechAccumS = 0
        silenceRunS = 0
        utteranceS = 0
        samplesInUtt = 0
    }

    func observe(chunk: PCMChunk) -> SegmentReason {
        let dur = chunk.durationS
        let rms = Self.rms(chunk.samples)
        utteranceS += dur
        samplesInUtt += chunk.nSamples
        if rms >= silenceRmsThreshold {
            speechSeen = true
            speechAccumS += dur
            silenceRunS = 0
        } else {
            silenceRunS += dur
        }
        if speechSeen && speechAccumS >= minSpeechS && silenceRunS >= silenceHoldS {
            return .silence
        }
        // Hard cap even when speech has not been seen. Otherwise a long low-energy
        // run never fires silence/max_duration and a single utterance can grow to
        // tens of seconds, flooding the shared caption chain with empty windows.
        if utteranceS >= maxUtteranceS {
            return .maxDuration
        }
        return .none
    }

    static func rms(_ s: [Int16]) -> Float {
        if s.isEmpty { return 0 }
        var acc: Float = 0
        for x in s {
            let f = Float(x) / 32768.0
            acc += f * f
        }
        return sqrtf(acc / Float(s.count))
    }
}

final class RingPumpState {
    let ring: MemoryPCMRing
    let sourceLabel: String
    let segmenter: UtteranceSegmenter
    var uttSeq = 1
    var currentUtt: String

    init(ring: MemoryPCMRing, sourceLabel: String, silenceHoldS: Double, maxUtteranceS: Double) {
        self.ring = ring
        self.sourceLabel = sourceLabel
        self.segmenter = UtteranceSegmenter(silenceHoldS: silenceHoldS, maxUtteranceS: maxUtteranceS)
        self.currentUtt = "u01"
    }
}

struct RhythmRecord: Equatable {
    var sourceTag: String
    var utteranceId: String
    var nSamples: Int
    var contentRelS: Double
    var tGenerateHostNs: UInt64
    var tEnterRingHostNs: UInt64
    var tExitRingHostNs: UInt64
    var tSendHostNs: UInt64
    var droppedQueue: Bool
}

/// Production consumer: one timer pumps every ring; each frame and end-of-utterance keeps that ring's sourceTag.
final class CapturePump {
    private let ringStates: [RingPumpState]
    private let clock: UnifiedClock
    private let clientProvider: () -> LivePCMClient?
    private let sessionId: String
    private let emitReasons: Bool
    private let queue = DispatchQueue(label: "com.simint.app.pump")
    private var timer: DispatchSourceTimer?
    private let maxPendingChunks: Int
    private var pending = 0
    private var stopped = false
    private var sentAfterStop = 0
    private var framesSent = 0
    private var samplesSent = 0
    private var droppedQueue = 0
    private var blockedNoClient = 0
    private var segmentEvents: [[String: Any]] = []
    private var rhythm: [RhythmRecord] = []
    private let rhythmCap = 4000

    init(
        rings: [MemoryPCMRing],
        clock: UnifiedClock,
        clientProvider: @escaping () -> LivePCMClient?,
        sessionId: String,
        sourceLabels: [String: String],
        silenceHoldS: Double,
        maxUtteranceS: Double,
        emitReasons: Bool,
        maxPendingChunks: Int = 8
    ) {
        self.clock = clock
        self.clientProvider = clientProvider
        self.sessionId = sessionId
        self.emitReasons = emitReasons
        self.maxPendingChunks = maxPendingChunks
        self.ringStates = rings.map { r in
            RingPumpState(
                ring: r,
                sourceLabel: sourceLabels[r.sourceTag] ?? r.sourceTag,
                silenceHoldS: silenceHoldS,
                maxUtteranceS: maxUtteranceS
            )
        }
    }

    func attachClient(_ client: LivePCMClient?) { _ = client }

    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.stopped = false
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.05, repeating: 0.10, leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    private func tick() {
        if stopped { return }
        for state in ringStates {
            let chunks = state.ring.readNewChunks()
            for var c in chunks {
                if stopped {
                    sentAfterStop += 1
                    continue
                }
                if pending >= maxPendingChunks {
                    droppedQueue += 1
                    record(c, source: state.ring.sourceTag, sendNs: 0, dropped: true)
                    continue
                }
                pending += 1
                let reason = state.segmenter.observe(chunk: c)
                c.utteranceId = state.currentUtt
                c.sourceTag = state.ring.sourceTag
                do {
                    try send(c, state: state, flags: LiveFlags.none, reason: nil)
                } catch {
                    droppedQueue += 1
                    record(c, source: state.ring.sourceTag, sendNs: 0, dropped: true)
                }
                pending = max(0, pending - 1)
                if reason != .none {
                    emitEnd(state, reason)
                }
            }
        }
    }

    private func send(_ chunk: PCMChunk, state: RingPumpState, flags: UInt32, reason: SegmentReason?) throws {
        guard let client = clientProvider() else {
            blockedNoClient += 1
            record(chunk, source: state.ring.sourceTag, sendNs: 0, dropped: true)
            throw CaptureRefused("send aborted: no live client for source=\(state.ring.sourceTag)")
        }
        if stopped {
            sentAfterStop += 1
            return
        }
        var c = chunk
        let now = clock.nowHostNs()
        c.tSendHostNs = now
        c.sourceTag = state.ring.sourceTag
        try client.sendFrame(
            source: state.ring.sourceTag,
            sourceLabel: state.sourceLabel,
            sessionId: sessionId,
            sampleId: state.currentUtt,
            chunk: c,
            sampleRate: state.ring.sampleRate,
            flags: flags,
            utteranceId: state.currentUtt,
            segmentReason: reason?.rawValue ?? "",
            sessionKind: "live"
        )
        if c.nSamples > 0 {
            framesSent += 1
            samplesSent += c.nSamples
        }
        record(c, source: state.ring.sourceTag, sendNs: now, dropped: false)
    }

    private func emitEnd(_ state: RingPumpState, _ reason: SegmentReason) {
        let ev: [String: Any] = [
            "source": state.ring.sourceTag,
            "source_label": state.sourceLabel,
            "utterance_id": state.currentUtt,
            "reason": reason.rawValue,
            "t_cst": CapturePump.cstNow(),
            "t_host_ns": NSNumber(value: clock.nowHostNs()),
            "utt_samples": state.segmenter.samplesInUtt,
            "note": reason == .stopFlush ? "stop flush is not a silence cut" : "production pump auto-segment"
        ]
        segmentEvents.append(ev)
        if emitReasons {
            try? sendControl(state: state, reason: reason)
        }
        state.segmenter.reset()
        state.uttSeq += 1
        state.currentUtt = String(format: "u%02d", state.uttSeq)
    }

    private func sendControl(state: RingPumpState, reason: SegmentReason) throws {
        let now = clock.nowHostNs()
        let empty = PCMChunk(
            relTimeS: clock.relSeconds(hostNs: now),
            hostTimeNs: now,
            samples: [],
            tGenerateHostNs: now,
            tEnterRingHostNs: now,
            tExitRingHostNs: now,
            tSendHostNs: now,
            utteranceId: state.currentUtt,
            sourceTag: state.ring.sourceTag
        )
        try send(empty, state: state, flags: LiveFlags.endOfUtterance, reason: reason)
    }

    @discardableResult
    func requestStopFlushAndCancel() -> [String: Any] {
        var out: [String: Any] = [:]
        queue.sync {
            self.tick()
            for state in self.ringStates {
                if state.segmenter.hasActiveSpeech || state.segmenter.samplesInUtt > 0 {
                    self.emitEnd(state, .stopFlush)
                }
            }
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            out = self.snapshotStats()
        }
        return out
    }

    func cancelWithoutFlush() {
        queue.sync {
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
        }
    }

    func snapshotStats() -> [String: Any] {
        let ringMetas = ringStates.map { st -> [String: Any] in
            let m = st.ring.snapshotMeta()
            return [
                "source": st.ring.sourceTag,
                "source_label": st.sourceLabel,
                "n_samples": m.nSamples,
                "n_chunks": m.nChunks,
                "dropped_oldest": m.droppedOldest,
                "appended": m.appended,
                "duration_held_s": m.durationHeldS,
                "last_utterance_id": st.currentUtt
            ]
        }
        let rh: [[String: Any]] = rhythm.suffix(rhythmCap).map { r in
            [
                "source": r.sourceTag,
                "utterance_id": r.utteranceId,
                "n_samples": r.nSamples,
                "content_rel_s": r.contentRelS,
                "t_generate_host_ns": NSNumber(value: r.tGenerateHostNs),
                "t_enter_ring_host_ns": NSNumber(value: r.tEnterRingHostNs),
                "t_exit_ring_host_ns": NSNumber(value: r.tExitRingHostNs),
                "t_send_host_ns": NSNumber(value: r.tSendHostNs),
                "dt_generate_to_enter_s": r.tEnterRingHostNs > 0 && r.tGenerateHostNs > 0
                    ? Double(r.tEnterRingHostNs &- r.tGenerateHostNs) / 1e9 : NSNull(),
                "dt_enter_to_exit_s": r.tExitRingHostNs > 0 && r.tEnterRingHostNs > 0
                    ? Double(r.tExitRingHostNs &- r.tEnterRingHostNs) / 1e9 : NSNull(),
                "dt_exit_to_send_s": r.tSendHostNs > 0 && r.tExitRingHostNs > 0
                    ? Double(r.tSendHostNs &- r.tExitRingHostNs) / 1e9 : NSNull(),
                "dropped_queue": r.droppedQueue
            ]
        }
        var bySource: [String: Int] = [:]
        for r in rhythm where !r.droppedQueue { bySource[r.sourceTag, default: 0] += r.nSamples }
        let gens = rhythm.map { $0.tGenerateHostNs }.filter { $0 > 0 }
        var genSpan: Double? = nil
        var medianHop: Double? = nil
        if let first = gens.first, let last = gens.last, gens.count >= 2 {
            genSpan = Double(last &- first) / 1e9
            var hops: [Double] = []
            for i in 1..<gens.count { hops.append(Double(gens[i] &- gens[i-1]) / 1e9) }
            hops.sort()
            medianHop = hops[hops.count / 2]
        }
        return [
            "frames_sent": framesSent,
            "samples_sent": samplesSent,
            "samples_sent_by_source": bySource,
            "dropped_queue": droppedQueue,
            "blocked_no_client": blockedNoClient,
            "sends_after_stop": sentAfterStop,
            "segment_events": segmentEvents,
            "n_rhythm_records": rhythm.count,
            "rhythm": rh,
            "ring_metas": ringMetas,
            "generate_span_s": genSpan as Any,
            "median_generate_hop_s": medianHop as Any,
            "session_id": sessionId,
            "pcm_logged": false,
            "queue_cap_note": "maxPendingChunks implemented; not a stress-test proof"
        ]
    }

    private func record(_ c: PCMChunk, source: String, sendNs: UInt64, dropped: Bool) {
        if rhythm.count >= rhythmCap { return }
        rhythm.append(RhythmRecord(
            sourceTag: source,
            utteranceId: c.utteranceId,
            nSamples: c.nSamples,
            contentRelS: c.relTimeS,
            tGenerateHostNs: c.tGenerateHostNs,
            tEnterRingHostNs: c.tEnterRingHostNs,
            tExitRingHostNs: c.tExitRingHostNs,
            tSendHostNs: sendNs == 0 ? c.tSendHostNs : sendNs,
            droppedQueue: dropped
        ))
    }

    static func cstNow() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return f.string(from: Date()).replacingOccurrences(of: "GMT+8", with: "CST")
    }
}

enum LiveFlags {
    static let none: UInt32 = 0
    static let endOfUtterance: UInt32 = 1
    static let endOfSession: UInt32 = 2
    static let reset: UInt32 = 4
    static let endAll: UInt32 = 8
}
