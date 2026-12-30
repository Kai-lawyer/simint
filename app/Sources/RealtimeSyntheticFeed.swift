import Foundation
import AVFoundation
import Darwin

/// Build in-memory 16 kHz mono sequences (existing wav + digital silence). No file write, no playback.
enum RealtimeSyntheticFeed {
    struct Piece {
        var samples: [Int16]
        var label: String
    }

    static func load(_ url: URL) throws -> [Int16] {
        try SyntheticInject.loadMonoInt16(url: url).samples
    }

    static func silence(seconds: Double) -> [Int16] {
        let n = max(0, Int((seconds * 16000.0).rounded()))
        return [Int16](repeating: 0, count: n)
    }

    static func concat(_ parts: [[Int16]]) -> [Int16] {
        var out: [Int16] = []
        out.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for p in parts { out.append(contentsOf: p) }
        return out
    }

    /// Feed at real 1x wall clock into the SAME callback append used by AV/SCK taps.
    /// Does not call readAllChunks, does not send, does not emit endOfUtterance.
    @discardableResult
    static func feed1x(
        samples: [Int16],
        into capture: CapturePath,
        ring: MemoryPCMRing,
        clock: UnifiedClock,
        hopS: Double = 0.10,
        startOffsetS: Double = 0
    ) -> [[String: Any]] {
        let hop = max(1, Int((hopS * 16000.0).rounded()))
        var i = 0
        var records: [[String: Any]] = []
        let wall0 = Date().addingTimeInterval(-startOffsetS)
        var idx = 0
        while i < samples.count {
            let end = min(i + hop, samples.count)
            let slice = Array(samples[i..<end])
            let contentRel = Double(i) / 16000.0
            let due = wall0.addingTimeInterval(contentRel)
            let now = Date()
            if due > now {
                Thread.sleep(until: due)
            }
            let tGen = clock.nowHostNs()
            let rel = clock.relSeconds(hostNs: tGen)
            capture.appendFromCaptureCallback(
                into: ring,
                samples: slice,
                relTimeS: rel,
                hostTimeNs: tGen,
                tGenerateHostNs: tGen
            )
            records.append([
                "idx": idx,
                "n_samples": slice.count,
                "content_rel_s": contentRel,
                "t_generate_host_ns": NSNumber(value: tGen),
                "t_generate_wall_unix": Date().timeIntervalSince1970,
                "wall_lag_s": Date().timeIntervalSince(due)
            ])
            i = end
            idx += 1
        }
        return records
    }


    /// Parallel 1x wall-clock feed into two rings via the same callback append. Not alternating sessions.
    static func feedTwoRings1x(
        aSamples: [Int16], aRing: MemoryPCMRing,
        bSamples: [Int16], bRing: MemoryPCMRing,
        into capture: CapturePath,
        clock: UnifiedClock,
        hopS: Double = 0.10
    ) -> [[String: Any]] {
        let hop = max(1, Int((hopS * 16000.0).rounded()))
        var ia = 0
        var ib = 0
        var records: [[String: Any]] = []
        let wall0 = Date()
        var idx = 0
        while ia < aSamples.count || ib < bSamples.count {
            let dueA = ia < aSamples.count ? Double(ia) / 16000.0 : Double.greatestFiniteMagnitude
            let dueB = ib < bSamples.count ? Double(ib) / 16000.0 : Double.greatestFiniteMagnitude
            let due = min(dueA, dueB)
            let target = wall0.addingTimeInterval(due)
            let now = Date()
            if target > now { Thread.sleep(until: target) }
            if ia < aSamples.count, dueA <= due + 1e-12 {
                let end = min(ia + hop, aSamples.count)
                let slice = Array(aSamples[ia..<end])
                let tGen = clock.nowHostNs()
                capture.appendFromCaptureCallback(into: aRing, samples: slice, relTimeS: clock.relSeconds(hostNs: tGen), hostTimeNs: tGen, tGenerateHostNs: tGen)
                records.append([
                    "idx": idx, "source": aRing.sourceTag, "n_samples": slice.count,
                    "content_rel_s": dueA, "t_generate_wall_unix": Date().timeIntervalSince1970,
                    "t_generate_host_ns": NSNumber(value: tGen)
                ])
                ia = end
                idx += 1
            }
            if ib < bSamples.count, dueB <= due + 1e-12 {
                let end = min(ib + hop, bSamples.count)
                let slice = Array(bSamples[ib..<end])
                let tGen = clock.nowHostNs()
                capture.appendFromCaptureCallback(into: bRing, samples: slice, relTimeS: clock.relSeconds(hostNs: tGen), hostTimeNs: tGen, tGenerateHostNs: tGen)
                records.append([
                    "idx": idx, "source": bRing.sourceTag, "n_samples": slice.count,
                    "content_rel_s": dueB, "t_generate_wall_unix": Date().timeIntervalSince1970,
                    "t_generate_host_ns": NSNumber(value: tGen)
                ])
                ib = end
                idx += 1
            }
        }
        return records
    }
}
