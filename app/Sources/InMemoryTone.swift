import Foundation

/// Pure in-memory Int16 generator. No files, no playback, no devices.
enum InMemoryTone {
    static func sine(sampleRate: Int = 16000, seconds: Double, hz: Double, amplitude: Float = 0.2) -> [Int16] {
        let n = max(0, Int((Double(sampleRate) * seconds).rounded()))
        if n == 0 { return [] }
        var out = [Int16](repeating: 0, count: n)
        let twoPi = 2.0 * Double.pi * hz / Double(sampleRate)
        for i in 0..<n {
            let s = sin(twoPi * Double(i)) * Double(amplitude)
            out[i] = Int16(max(-1.0, min(1.0, s)) * 32767.0)
        }
        return out
    }

    static func silence(sampleRate: Int = 16000, seconds: Double) -> [Int16] {
        let n = max(0, Int((Double(sampleRate) * seconds).rounded()))
        return [Int16](repeating: 0, count: n)
    }

    /// Short pattern used by the non-device transport self-test.
    static func selfTestPattern() -> [Int16] {
        sine(seconds: 0.25, hz: 440) + silence(seconds: 0.05) + sine(seconds: 0.25, hz: 660)
    }
}
