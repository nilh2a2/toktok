import AppKit
import TokTokCore

/// Surge-style two-line, strictly right-aligned native menu bar view.
/// Draws directly with 100% pure white/black foreground so glyphs stay razor-sharp
/// and match neighboring macOS menu bar indicators pixel-for-pixel.
@MainActor
final class StatusBarView: NSView {
    private static let horizontalPadding: CGFloat = 4
    private static let minContentWidth: CGFloat = 46
    private static let maxContentWidth: CGFloat = 86
    private static let linePitch: CGFloat = 9.0

    private static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    private let topFont = NSFont.systemFont(ofSize: 9.0, weight: .medium)
    private let bottomFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)

    private var topText: String = "—"
    private var bottomText: String = TokSpeedFormatting.formatMenuBarRate(nil)

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Let NSStatusBarButton handle clicks and tooltips natively.
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private var foregroundColor: NSColor {
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        let isDark = match == .darkAqua || match == .vibrantDark
        return isDark ? .white : .black
    }

    func update(snapshot: TokSpeedSnapshot) -> (width: CGFloat, tooltip: String) {
        let tooltip: String
        if let row = snapshot.rows.first {
            topText = TokSpeedFormatting.shortModelName(row.model)
            bottomText = TokSpeedFormatting.formatMenuBarRate(row.rate1m)
            let r1 = TokSpeedFormatting.formatRate(row.rate1m)
            let r5 = TokSpeedFormatting.formatRate(row.rate5m)
            let r15 = TokSpeedFormatting.formatRate(row.rate15m)
            tooltip = "\(row.model)\n1m: \(r1)  ·  5m: \(r5)  ·  15m: \(r15) tok/s"
        } else {
            topText = "—"
            bottomText = TokSpeedFormatting.formatMenuBarRate(nil)
            tooltip = "TokTok — waiting for data"
        }

        let topWidth = attributed(topText, font: topFont).size().width
        let bottomWidth = attributed(bottomText, font: bottomFont).size().width
        let contentWidth = min(max(ceil(max(topWidth, bottomWidth)), Self.minContentWidth), Self.maxContentWidth)
        let totalWidth = contentWidth + Self.horizontalPadding * 2

        needsDisplay = true
        return (totalWidth, tooltip)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let drawWidth = max(0, bounds.width - Self.horizontalPadding * 2)
        let midY = bounds.height / 2.0

        // Center the two-line cap block (capHeight + linePitch) vertically to match Surge.
        let capHeight = topFont.capHeight
        let blockHeight = capHeight + Self.linePitch
        let firstCapTop = midY - blockHeight / 2.0
        let secondCapTop = firstCapTop + Self.linePitch

        attributed(topText, font: topFont).draw(in: lineRect(capTop: firstCapTop, font: topFont, width: drawWidth))
        attributed(bottomText, font: bottomFont).draw(in: lineRect(capTop: secondCapTop, font: bottomFont, width: drawWidth))
    }

    private func lineRect(capTop: CGFloat, font: NSFont, width: CGFloat) -> NSRect {
        let inset = font.ascender - font.capHeight
        return NSRect(
            x: Self.horizontalPadding,
            y: round((capTop - inset) * 2) / 2,
            width: width,
            height: ceil(font.ascender - font.descender + 2)
        )
    }

    private func attributed(_ text: String, font: NSFont) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: foregroundColor,
                .paragraphStyle: Self.paragraphStyle
            ]
        )
    }
}
