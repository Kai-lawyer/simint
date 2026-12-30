import Foundation

/// Cross-source caption order uses the capture content clock (energy onset),
/// not model-complete or UI-submit time. Empty / suppressed rows are not visible.
enum CaptionOrderPolicy {
    static func isVisibleText(asr: String, mt: String) -> Bool {
        let a = asr.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = mt.trimmingCharacters(in: .whitespacesAndNewlines)
        return !a.isEmpty || !m.isEmpty
    }

    static func normalize(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let punct = CharacterSet(charactersIn: ".,!?;:，。！？、；：“”\"'")
        t = t.components(separatedBy: punct).joined(separator: " ")
        return t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func isDuplicateCaption(newText: String, oldText: String) -> Bool {
        let a = normalize(newText), b = normalize(oldText)
        if a.isEmpty || b.isEmpty { return false }
        if a == b { return true }
        if a.count >= 8 && (b.contains(a) || a.contains(b)) { return true }
        let aw = a.split(separator: " "), bw = b.split(separator: " ")
        guard aw.count >= 3, bw.count >= 3 else { return false }
        let aset = Set(aw), bset = Set(bw)
        let inter = aset.intersection(bset).count
        return inter >= 3 && Double(inter) / Double(min(aset.count, bset.count)) >= 0.6
    }

    /// Missing start sorts after known clocks, preserving arrival among themselves.
    static func startKey(_ startRel: Double?, arrivalIndex: Int) -> Double {
        startRel ?? (1_000_000.0 + Double(arrivalIndex))
    }

    static func shouldDisplay(textVisible: Bool, flaggedVisible: Bool?) -> Bool {
        if let flaggedVisible, !flaggedVisible { return false }
        return textVisible
    }
}
