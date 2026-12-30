import AppKit
/// No optimistic switch animation: green only when the actual controller is running.
final class CaptureSwitchControl: NSControl {
    var showsRunning = false { didSet { needsDisplay = true; setAccessibilityValue(showsRunning ? 1 : 0) } }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true); setAccessibilityRole(.checkBox); setAccessibilityLabel("采集开关")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { if isEnabled { _ = sendAction(action, to: target) } }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " && isEnabled { _ = sendAction(action, to: target) } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }; return sendAction(action, to: target)
    }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 1, y: (bounds.height - 28) / 2, width: 50, height: 28)
        (showsRunning ? NSColor(calibratedRed: 0.28, green: 0.43, blue: 0.60, alpha: 1) : NSColor(calibratedWhite: 0.65, alpha: 1)).setFill()
        NSBezierPath(roundedRect: track, xRadius: 14, yRadius: 14).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: track.minX + (showsRunning ? 25 : 3), y: track.minY + 3, width: 22, height: 22)).fill()
    }
}
final class NoticeTextField: NSTextField {
    override var stringValue: String {
        get { super.stringValue }
        set {
            super.stringValue = newValue; isHidden = !NoticeVisibility.isImportant(newValue)
            textColor = ["失败", "拒绝", "无法", "缺少"].contains(where: { newValue.contains($0) }) ? .systemRed : .secondaryLabelColor
        }
    }
}
final class CaptionCardTextView: NSTextView {
    var cardRanges: [(NSRange, NSColor)] = [] { didSet { needsDisplay = true } }
    private var resizingDocument = false
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !resizingDocument, let lm = layoutManager, let tc = textContainer else { return }
        resizingDocument = true; lm.ensureLayout(for: tc)
        let target = max(enclosingScrollView?.contentSize.height ?? 0, lm.usedRect(for: tc).maxY + textContainerInset.height * 2)
        if abs(target - frame.height) > 0.5 { super.setFrameSize(NSSize(width: newSize.width, height: target)) }
        resizingDocument = false; needsDisplay = true
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer else { return }
        lm.ensureLayout(for: tc)
        for (range, color) in cardRanges where range.length > 0 {
            let glyph = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let textRect = lm.boundingRect(forGlyphRange: glyph, in: tc)
            let card = NSRect(x: 8, y: textContainerOrigin.y + textRect.minY - 8, width: max(0, bounds.width - 16), height: textRect.height + 16)
            guard card.intersects(rect) else { continue }
            color.setFill(); NSBezierPath(roundedRect: card, xRadius: 10, yRadius: 10).fill()
        }
    }
}
enum SubtitleGlyphStyle {
    // Historical v23 formal-caption outline. Kept only as a record; v24 formal floating
    // captions must not apply this stroke or invent a heavier one. Waiting captions never used it.
    static let strokePercent: Double = -2.5
    static let outlineWhite: Double = 0.0
    static let outlineAlpha: Double = 1.0
    static let shadowAlpha: Double = 0.0
    static let shadowOffsetX: Double = 0.0
    static let shadowOffsetY: Double = 0.0
    static let shadowBlur: Double = 0.0
}
enum FloatingWaitingCaptionStyle {
    // Exact attributes used by the pre-capture floating placeholder "（等待字幕）":
    // CaptionStyling.apply(rows: [], base: subtitleFontSize, floating: true) leaves only these
    // base attributes on the whole string. Formal floating captions (source label, original,
    // translation) reuse this same set. Regular system font, white fill, no stroke, no shadow.
    static let lineSpacing: CGFloat = 4
    static let paragraphSpacing: CGFloat = 7
    static func attributes(base: CGFloat) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        paragraph.paragraphSpacing = paragraphSpacing
        return [
            .font: NSFont.systemFont(ofSize: base),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
    }
}
enum CaptionStyling {
    static func apply(to view: NSTextView, rows: [CaptionUIRow], base: CGFloat, floating: Bool) {
        if floating {
            view.textStorage?.setAttributedString(NSAttributedString(string: view.string, attributes: FloatingWaitingCaptionStyle.attributes(base: base)))
            if let lm = view.layoutManager, let tc = view.textContainer {
                lm.ensureLayout(for: tc)
                let height = max(view.enclosingScrollView?.contentSize.height ?? 0, lm.usedRect(for: tc).maxY + view.textContainerInset.height * 2)
                view.setFrameSize(NSSize(width: view.frame.width, height: height))
            }
            return
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping; paragraph.lineSpacing = 4; paragraph.paragraphSpacing = 7
        let body = NSMutableAttributedString(string: view.string, attributes: [.font: NSFont.systemFont(ofSize: base), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph])
        var offset = 0; var cards: [(NSRange, NSColor)] = []
        for row in rows {
            let label = CaptionTextPolicy.shortLabel(row.source)
            let headerLength = (label + "\n").utf16.count
            let originalLength = row.original.utf16.count; let translationLength = row.translation.utf16.count
            let blockLength = CaptionTextPolicy.block(row).utf16.count
            guard offset + blockLength <= body.length else { break }
            let near = CaptionTextPolicy.sourceKind(row.source) == "near"; let system = CaptionTextPolicy.sourceKind(row.source) == "system"
            let labelColor = near ? NSColor(calibratedRed: 0.28, green: 0.43, blue: 0.60, alpha: 1) : (system ? NSColor(calibratedRed: 0.59, green: 0.37, blue: 0.47, alpha: 1) : NSColor.secondaryLabelColor)
            let tint = near ? NSColor(calibratedRed: 0.94, green: 0.965, blue: 0.99, alpha: 1) : (system ? NSColor(calibratedRed: 0.985, green: 0.945, blue: 0.96, alpha: 1) : NSColor(calibratedWhite: 0.96, alpha: 1))
            body.addAttributes([.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: labelColor], range: NSRange(location: offset, length: headerLength))
            body.addAttributes([.font: NSFont.systemFont(ofSize: max(11, base - 2)), .foregroundColor: NSColor.secondaryLabelColor], range: NSRange(location: offset + headerLength, length: originalLength))
            cards.append((NSRange(location: offset, length: headerLength + originalLength + 1 + translationLength), tint))
            offset += blockLength
        }
        view.textStorage?.setAttributedString(body)
        if let cardsView = view as? CaptionCardTextView { cardsView.cardRanges = cards }
        if let lm = view.layoutManager, let tc = view.textContainer {
            lm.ensureLayout(for: tc)
            let height = max(view.enclosingScrollView?.contentSize.height ?? 0, lm.usedRect(for: tc).maxY + view.textContainerInset.height * 2)
            view.setFrameSize(NSSize(width: view.frame.width, height: height))
        }
    }
}
