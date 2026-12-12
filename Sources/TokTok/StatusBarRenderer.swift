import AppKit
import TokTokCore

/// Surge-style two-line, strictly right-aligned native menu bar view.
/// Draws directly with `.labelColor` at 100% opacity so glyphs stay razor-sharp
/// and match neighboring macOS menu bar indicators pixel-for-pixel.
@MainActor
final class StatusBarView: NSView {
    private static let horizontalPadding: CGFloat = 4
    private static let minContentWidth: CGFloat = 46
    private static let maxContentWidth: CGFloat = 86
    private static let linePitch: CGFloat = 9.0

    private let topFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
    private let bottomFont = NSFont.systemFont(ofSize: 9.0, weight: .semibold)

    private var topText: String = "— t/s"
    private var bottomText: String = "tok/s"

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
            topText = TokSpeedFormatting.formatMenuBarRate(row.rate1m)
            bottomText = TokSpeedFormatting.shortModelName(row.model)
            let r1 = TokSpeedFormatting.formatRate(row.rate1m)
            let r5 = TokSpeedFormatting.formatRate(row.rate5m)
            let r15 = TokSpeedFormatting.formatRate(row.rate15m)
            tooltip = "\(row.model)\n1m: \(r1)  ·  5m: \(r5)  ·  15m: \(r15) tok/s"
        } else {
            topText = "— t/s"
            bottomText = "tok/s"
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

        let topInset = topFont.ascender - topFont.capHeight
        let bottomInset = bottomFont.ascender - bottomFont.capHeight

        let topRect = NSRect(
            x: Self.horizontalPadding,
            y: round((firstCapTop - topInset) * 2) / 2,
            width: drawWidth,
            height: ceil(topFont.ascender - topFont.descender + 2)
        )
        let bottomRect = NSRect(
            x: Self.horizontalPadding,
            y: round((secondCapTop - bottomInset) * 2) / 2,
            width: drawWidth,
            height: ceil(bottomFont.ascender - bottomFont.descender + 2)
        )

        attributed(topText, font: topFont).draw(in: topRect)
        attributed(bottomText, font: bottomFont).draw(in: bottomRect)
    }

    private func attributed(_ text: String, font: NSFont) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: foregroundColor,
                .paragraphStyle: style
            ]
        )
    }
}
