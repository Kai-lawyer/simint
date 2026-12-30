import Foundation
import AVFoundation
import AVFAudio

/// Load an existing synthetic wav into memory and inject it through the
/// production ring append → readout → sendLiveFrame path. No playback, no start().
enum SyntheticInject {
    static func loadMonoInt16(url: URL, targetRate: Double = 16000) throws -> (samples: [Int16], srcRate: Double, durationS: Double) {
        let file = try AVAudioFile(forReading: url)
        let srcRate = file.processingFormat.sampleRate
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0 else { throw CaptureRefused("empty wav \(url.lastPathComponent)") }
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw CaptureRefused("pcm buffer alloc failed")
        }
        try file.read(into: buf)
        let samples = PCMConvert.monoInt16(from: buf, sourceRate: srcRate, targetRate: targetRate)
        let dur = Double(samples.count) / targetRate
        return (samples, srcRate, dur)
    }

    /// Append loaded samples into the ring as clocked chunks (same as a capture tap would).
    static func appendToRing(_ samples: [Int16], ring: MemoryPCMRing, clock: UnifiedClock, hop: Int = 1600) {
        var i = 0
        while i < samples.count {
            let end = min(i + hop, samples.count)
            let slice = Array(samples[i..<end])
            let rel = Double(i) / Double(ring.sampleRate)
            let host = clock.t0HostNs &+ UInt64(rel * 1_000_000_000.0)
            ring.append(slice, relTimeS: rel, hostTimeNs: host)
            i = end
        }
    }
}
