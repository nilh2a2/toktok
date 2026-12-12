import AppKit
import TokTokCore

/// Renders a Surge-style two-line right-aligned template NSImage for the macOS menu bar.
enum StatusBarRenderer {
    private static let barHeight: CGFloat = 22
    private static let horizontalPadding: CGFloat = 2
    private static let minContentWidth: CGFloat = 46
    private static let maxContentWidth: CGFloat = 82

    static func render(snapshot: TokSpeedSnapshot) -> (image: NSImage, tooltip: String) {
        let topRow = snapshot.rows.first
        let isActive1m = (topRow?.rate1m ?? 0) > 0

        let topText: String
        let bottomText: String
        let tooltip: String

        if let row = topRow {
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

        let topFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let bottomFont = NSFont.systemFont(ofSize: 8.5, weight: .medium)

        let topAlpha: CGFloat = isActive1m ? 1.0 : 0.58
        let bottomAlpha: CGFloat = isActive1m ? 0.78 : 0.45

        let rightAligned = NSMutableParagraphStyle()
        rightAligned.alignment = .right
        rightAligned.lineBreakMode = .byTruncatingTail

        let topAttrs: [NSAttributedString.Key: Any] = [
            .font: topFont,
            .foregroundColor: NSColor.black.withAlphaComponent(topAlpha),
            .paragraphStyle: rightAligned
        ]
        let bottomAttrs: [NSAttributedString.Key: Any] = [
            .font: bottomFont,
            .foregroundColor: NSColor.black.withAlphaComponent(bottomAlpha),
            .paragraphStyle: rightAligned
        ]

        let topString = NSAttributedString(string: topText, attributes: topAttrs)
        let bottomString = NSAttributedString(string: bottomText, attributes: bottomAttrs)

        let rawWidth = ceil(max(topString.size().width, bottomString.size().width))
        let contentWidth = min(max(rawWidth, minContentWidth), maxContentWidth)
        let totalWidth = contentWidth + horizontalPadding * 2

        let image = NSImage(size: NSSize(width: totalWidth, height: barHeight), flipped: true) { _ in
            let drawWidth = totalWidth - horizontalPadding * 2
            let topRect = NSRect(x: horizontalPadding, y: 1.0, width: drawWidth, height: 11.5)
            let bottomRect = NSRect(x: horizontalPadding, y: 10.5, width: drawWidth, height: 11.0)

            topString.draw(in: topRect)
            bottomString.draw(in: bottomRect)
            return true
        }
        image.isTemplate = true
        return (image, tooltip)
    }
}
