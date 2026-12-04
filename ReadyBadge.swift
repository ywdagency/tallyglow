import AppKit

enum ReadyBadge {
    static func image(over icon: NSImage, count: Int, appearance: NSAppearance) -> NSImage {
        guard count > 0 else { return icon }

        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let label = NSAttributedString(string: String(count), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: isDark ? NSColor.black : NSColor.white
        ])
        let labelSize = label.size()
        let badgeWidth = max(16, ceil(labelSize.width) + 8)
        let badgeHeight: CGFloat = 14
        let height = max(icon.size.height, badgeHeight)
        let badge = NSRect(x: icon.size.width + 4, y: (height - badgeHeight) / 2, width: badgeWidth, height: badgeHeight)
        let color = Signal.completed.tintColor(for: appearance)
        let image = NSImage(size: NSSize(width: badge.maxX, height: height), flipped: false) { _ in
            icon.draw(in: NSRect(x: 0, y: (height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
            color.setFill()
            NSBezierPath(roundedRect: badge, xRadius: badgeHeight / 2, yRadius: badgeHeight / 2).fill()
            label.draw(at: NSPoint(x: badge.midX - labelSize.width / 2, y: badge.midY - labelSize.height / 2))
            return true
        }
        image.accessibilityDescription = icon.accessibilityDescription
        return image
    }
}
